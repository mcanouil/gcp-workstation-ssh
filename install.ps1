# Copyright (c) 2026 Mickaël Canouil
# Author: Mickaël Canouil <pro@mickael.canouil.dev> (https://mickael.canouil.fr)
# Licensed under the MIT Licence. See the LICENSE file.

<#
.SYNOPSIS
Sets up SSH access to Google Cloud Workstations (GCP Workstation service) on Windows.

.DESCRIPTION
Reads a YAML file that lists your workstations.
Writes one block into ~\.ssh\config and copies ws-tunnel.ps1 to ~\.ssh\.
The block sits between the lines "# BEGIN ws-setup" and "# END ws-setup".
On the first run, the script puts the block at the top of the file, so it wins over a later "Host *".
Run it again each time you change the YAML file.

.PARAMETER ConfigFile
Path of the YAML file.
Default: workstations.yml, or workstations.yaml, in the folder of this script.

.PARAMETER FixCertificates
Exports the Windows certificates to ~\.gcloud-ca-bundle.pem and sets this file as the certificate file of gcloud.
Use it when you see CERTIFICATE_VERIFY_FAILED behind a company proxy.
This replaces the certificate list of gcloud for all gcloud commands.
To undo it, run: gcloud config unset core/custom_ca_certs_file

.PARAMETER Help
Shows this help and stops.

.EXAMPLE
powershell -ExecutionPolicy Bypass -File .\install.ps1
Installs the workstations from workstations.yml.

.EXAMPLE
powershell -ExecutionPolicy Bypass -File .\install.ps1 -ConfigFile C:\work\team.yml -FixCertificates
Installs the workstations from another file and fixes the certificate error.

.NOTES
Run it from Windows PowerShell, not from WSL.
The README.md file lists the YAML keys.

Example of workstations.yml:

    defaults:
      project: my-project
      region: europe-west1
      cluster: my-cluster
      user: user
      base_port: 2221

    workstations:
      - name: ws-one
        workstation: my-workstation-one
        config: my-config-one
      - name: ws-two
        workstation: my-workstation-two
        config: my-config-two
        project: other-project
        port: 3000

Each workstation needs name, workstation and config.
It can also set project, region, cluster, user and port.
Any value that it does not set comes from defaults.
Then you type: ssh ws-one
#>
param(
    [string]$ConfigFile,
    [switch]$FixCertificates,
    [switch]$Help
)
$ErrorActionPreference = 'Stop'

if ($Help) {
    Get-Help $PSCommandPath -Full
    exit 0
}

if (-not $ConfigFile) {
    $ConfigFile = 'workstations.yml', 'workstations.yaml' |
        ForEach-Object { Join-Path $PSScriptRoot $_ } |
        Where-Object { Test-Path $_ } |
        Select-Object -First 1
    if (-not $ConfigFile) {
        $example = Join-Path $PSScriptRoot 'workstations.example.yml'
        if (Test-Path $example) {
            throw "No workstations.yml found. Copy workstations.example.yml to workstations.yml, edit it, and run this script again."
        }
        throw "No workstations.yml or workstations.yaml next to install.ps1. Use -ConfigFile to give a path."
    }
}

$cloudName = '^[a-z0-9][a-z0-9-]*$'
$loginName = '^[A-Za-z0-9._][A-Za-z0-9._-]*$'
$hostName = '^[A-Za-z0-9][A-Za-z0-9._-]*$'
$defaultKeys = 'project', 'region', 'cluster', 'user', 'base_port'
$workstationKeys = 'name', 'workstation', 'config', 'project', 'region', 'cluster', 'user', 'port'

function ConvertFrom-YamlScalar([string]$Text) {
    $value = $Text.Trim()
    if ($value -match '^(["''])(.*?)\1\s*(#.*)?$') {
        return $Matches[2]
    }
    ($value -replace '\s+#.*$', '').Trim()
}

function ConvertFrom-SimpleYaml([string[]]$Lines) {
    $result = @{ defaults = @{}; workstations = New-Object System.Collections.ArrayList }
    $section = ''
    $current = $null
    $number = 0
    foreach ($raw in $Lines) {
        $number++
        if ($raw -match '^\s*(#.*)?$') {
            continue
        }
        if ($raw -match '^defaults:\s*(#.*)?$') {
            $section = 'defaults'
            continue
        }
        if ($raw -match '^workstations:\s*(#.*)?$') {
            $section = 'workstations'
            continue
        }
        $isItemStart = $section -eq 'workstations' -and $raw -match '^\s+-\s+(\w+):\s*(.+)$'
        $isEntry = -not $isItemStart -and $section -ne '' -and $raw -match '^\s+(\w+):\s*(.+)$'
        if (-not ($isItemStart -or $isEntry) -or ($section -eq 'workstations' -and $isEntry -and -not $current)) {
            throw "${ConfigFile} line ${number}: cannot read '$raw'. Use 'key: value' lines under 'defaults:' and '- key: value' items under 'workstations:'."
        }
        $key = $Matches[1]
        $value = ConvertFrom-YamlScalar $Matches[2]
        if ($section -eq 'defaults') {
            $target = $result.defaults
            $allowed = $defaultKeys
        } else {
            if ($isItemStart) {
                $current = @{}
                [void]$result.workstations.Add($current)
            }
            $target = $current
            $allowed = $workstationKeys
        }
        if ($allowed -notcontains $key) {
            throw "${ConfigFile} line ${number}: unknown key '$key'. Allowed keys: $($allowed -join ', ')."
        }
        if ($value -eq '') {
            throw "${ConfigFile} line ${number}: '$key' has no value."
        }
        if ($target.ContainsKey($key)) {
            throw "${ConfigFile} line ${number}: '$key' is set twice."
        }
        $target[$key] = $value
    }
    $result
}

function Get-Setting($Entry, $Defaults, [string]$Key, $Fallback) {
    if ($Entry.ContainsKey($Key)) {
        return $Entry[$Key]
    }
    if ($Defaults.ContainsKey($Key)) {
        return $Defaults[$Key]
    }
    $Fallback
}

function ConvertTo-WholeNumber([string]$Text, [string]$What) {
    if ($Text -notmatch '^\d{1,5}$') {
        throw "${ConfigFile}: $What must be a whole number, not '$Text'."
    }
    [int]$Text
}

if (-not (Test-Path $ConfigFile)) {
    throw "Configuration file not found: $ConfigFile"
}
$yaml = ConvertFrom-SimpleYaml (Get-Content $ConfigFile)
if ($yaml.workstations.Count -eq 0) {
    throw "${ConfigFile}: no workstations are listed under 'workstations:'."
}

$basePort = ConvertTo-WholeNumber (Get-Setting @{} $yaml.defaults 'base_port' '2221') 'base_port'
$resolved = New-Object System.Collections.ArrayList
$seenNames = @{}
$seenPorts = @{}
for ($index = 0; $index -lt $yaml.workstations.Count; $index++) {
    $entry = $yaml.workstations[$index]
    $label = "workstation #$($index + 1)"
    $item = [ordered]@{}
    foreach ($key in 'name', 'workstation', 'config', 'project', 'region', 'cluster') {
        $value = Get-Setting $entry $yaml.defaults $key $null
        if (-not $value) {
            throw "${ConfigFile}: $label has no '$key' (set it on the workstation or under 'defaults:')."
        }
        $item[$key] = $value
    }
    $item['user'] = Get-Setting $entry $yaml.defaults 'user' 'user'
    $item['port'] = ConvertTo-WholeNumber (Get-Setting $entry @{} 'port' ($basePort + $index)) 'port'
    if ($item.name -notmatch $hostName) {
        throw "${ConfigFile}: $label has an invalid name '$($item.name)'. Start with a letter or digit, then use letters, digits, dots, hyphens and underscores."
    }
    foreach ($key in 'workstation', 'config', 'project', 'region', 'cluster') {
        if ($item[$key] -notmatch $cloudName) {
            throw "${ConfigFile}: $label ($($item.name)) has an invalid $key '$($item[$key])'. Use lower-case letters, digits and hyphens."
        }
    }
    if ($item.user -notmatch $loginName) {
        throw "${ConfigFile}: $label ($($item.name)) has an invalid user '$($item.user)'. Use letters, digits, dots, hyphens and underscores."
    }
    if ($item.port -lt 1024 -or $item.port -gt 65535) {
        throw "${ConfigFile}: $label ($($item.name)) has port $($item.port). Use a port from 1024 to 65535."
    }
    if ($seenNames.ContainsKey($item.name)) {
        throw "${ConfigFile}: the name '$($item.name)' is used twice."
    }
    if ($seenPorts.ContainsKey($item.port)) {
        throw "${ConfigFile}: port $($item.port) is used by '$($seenPorts[$item.port])' and '$($item.name)'."
    }
    $seenNames[$item.name] = $true
    $seenPorts[$item.port] = $item.name
    [void]$resolved.Add($item)
}

$sshDir = Join-Path $env:USERPROFILE '.ssh'
$sshConfig = Join-Path $sshDir 'config'
if ($sshDir -match '[%"''&^|<>!]') {
    throw "The folder '$sshDir' contains one of these characters: % `" ' & ^ | < > !. SSH cannot pass them to the tunnel script. Use another user profile folder."
}
New-Item -ItemType Directory -Force $sshDir | Out-Null

$sshDirSlash = $sshDir.Replace('\', '/')
$lines = New-Object System.Collections.ArrayList
[void]$lines.Add('# BEGIN ws-setup (managed by install.ps1 from the workstations YAML file, edits between the markers are overwritten)')
foreach ($ws in $resolved) {
    $exec = 'powershell.exe -NoProfile -ExecutionPolicy Bypass -Command . ''{0}/ws-tunnel.ps1'' -Workstation {1} -Config {2} -Port {3} -Project {4} -Cluster {5} -Region {6}' -f `
        $sshDirSlash, $ws.workstation, $ws.config, $ws.port, $ws.project, $ws.cluster, $ws.region
    [void]$lines.Add("Match originalhost $($ws.name) exec `"$exec`"")
    [void]$lines.Add("Host $($ws.name)")
    [void]$lines.Add('    HostName 127.0.0.1')
    [void]$lines.Add("    Port $($ws.port)")
    [void]$lines.Add("    User $($ws.user)")
    [void]$lines.Add('    StrictHostKeyChecking no')
    [void]$lines.Add('    UserKnownHostsFile NUL')
    [void]$lines.Add('    ServerAliveInterval 60')
    [void]$lines.Add('')
}
[void]$lines.Add('# END ws-setup')
$block = $lines -join "`r`n"

$existing = ''
if (Test-Path $sshConfig) {
    $existing = [IO.File]::ReadAllText($sshConfig)
}
$begins = [regex]::Matches($existing, '(?m)^# BEGIN ws-setup')
$ends = [regex]::Matches($existing, '(?m)^# END ws-setup[^\r\n]*')
if ($begins.Count -ne $ends.Count -or $begins.Count -gt 1 -or ($begins.Count -eq 1 -and $ends[0].Index -lt $begins[0].Index)) {
    throw "$sshConfig has unbalanced '# BEGIN ws-setup' and '# END ws-setup' lines. Fix or remove them by hand, then run this script again. The file is unchanged."
}

$names = @{}
foreach ($ws in $resolved) {
    $names[$ws.name.ToLowerInvariant()] = $true
}
$stale = New-Object System.Collections.ArrayList
$inBlock = $false
$lineNumber = 0
foreach ($line in $existing -split "`r?`n") {
    $lineNumber++
    if ($line -match '^# BEGIN ws-setup') {
        $inBlock = $true
        continue
    }
    if ($line -match '^# END ws-setup') {
        $inBlock = $false
        continue
    }
    if ($inBlock) {
        continue
    }
    $patterns = @()
    if ($line -match '^\s*Host(\s*=\s*|\s+)(.+)$') {
        $patterns = $Matches[2].Trim() -split '\s+'
    } elseif ($line -match '^\s*Match\s+(.+)$') {
        # Walk the criteria as keyword and value pairs, so a quoted exec command that contains
        # the word 'host' is not read as a criterion. 'all', 'canonical' and 'final' take no value.
        # A negated criterion ('!host') does not select the name, so it is skipped.
        $tokens = @([regex]::Matches($Matches[1], '"[^"]*"|\S+') | ForEach-Object { $_.Value })
        $i = 0
        while ($i -lt $tokens.Count) {
            $keyword = $tokens[$i].ToLowerInvariant()
            if ('all', 'canonical', 'final' -contains $keyword) {
                $i++
                continue
            }
            if (('host', 'originalhost' -contains $keyword) -and $i + 1 -lt $tokens.Count) {
                $patterns += $tokens[$i + 1].Trim('"') -split ','
            }
            $i += 2
        }
    }
    $hits = $patterns | Where-Object { $names.ContainsKey($_.Trim('"').ToLowerInvariant()) }
    if ($hits) {
        [void]$stale.Add("line ${lineNumber}: $($line.Trim())")
    }
}
if ($stale.Count -gt 0) {
    throw "$sshConfig has entries outside the ws-setup block for host names in ${ConfigFile}:`r`n  $($stale -join "`r`n  ")`r`nSSH uses the first value that it finds, so these entries can replace the tunnel settings. Remove them, or rename the workstations in ${ConfigFile}, then run this script again. The file is unchanged."
}
if ($begins.Count -eq 1) {
    $endOfBlock = $ends[0].Index + $ends[0].Length
    $updated = $existing.Substring(0, $begins[0].Index) + $block + $existing.Substring($endOfBlock)
    $action = 'Updated the ws-setup block in'
} elseif ($existing.Trim() -eq '') {
    $updated = $block
    $action = 'Wrote the ws-setup block to'
} else {
    $updated = $block + "`r`n`r`n" + $existing.TrimStart()
    $action = 'Added the ws-setup block at the top of'
}
$updated = $updated.TrimEnd() + "`r`n"

if ($updated -ne $existing) {
    if ($existing -ne '') {
        Copy-Item $sshConfig ('{0}.bak-{1}' -f $sshConfig, (Get-Date -Format 'yyyyMMddHHmmss'))
        Get-ChildItem "$sshConfig.bak-*" | Sort-Object Name -Descending | Select-Object -Skip 5 | Remove-Item
    }
    [IO.File]::WriteAllText($sshConfig, $updated, [Text.UTF8Encoding]::new($false))
    Write-Output "$action $sshConfig."
} else {
    Write-Output "$sshConfig is already up to date."
}
Copy-Item (Join-Path $PSScriptRoot 'ws-tunnel.ps1') $sshDir -Force

$stopped = 0
$tunnelProcesses = Get-CimInstance Win32_Process | Where-Object { $_.CommandLine -like '*start-tcp-tunnel*' }
foreach ($ws in $resolved) {
    $expected = "--project=$($ws.project) --region=$($ws.region) --cluster=$($ws.cluster) --config=$($ws.config) --local-host-port=127.0.0.1:$($ws.port) $($ws.workstation) 22"
    $portPattern = "--local-host-port=[^ ]+:$($ws.port) "
    foreach ($process in $tunnelProcesses | Where-Object { $_.CommandLine -match $portPattern -and -not $_.CommandLine.Contains($expected) }) {
        Stop-Process -Id $process.ProcessId -Force -ErrorAction SilentlyContinue
        $stopped++
    }
}
if ($stopped -gt 0) {
    Write-Output "Stopped $stopped outdated tunnel process(es). The next connection starts a new tunnel."
}

$nameWidth = ($resolved | ForEach-Object { $_.name.Length } | Measure-Object -Maximum).Maximum
Write-Output ('{0} {1,-5} {2}' -f 'Host'.PadRight($nameWidth), 'Port', 'Workstation')
foreach ($ws in $resolved) {
    Write-Output ('{0} {1,-5} {2} ({3}/{4}/{5})' -f $ws.name.PadRight($nameWidth), $ws.port, $ws.workstation, $ws.project, $ws.region, $ws.cluster)
}

if ($FixCertificates) {
    $gcloud = Join-Path $env:LOCALAPPDATA 'Google\Cloud SDK\google-cloud-sdk\bin\gcloud.cmd'
    if (-not (Test-Path $gcloud)) {
        $gcloud = (Get-Command gcloud.cmd -ErrorAction Stop).Source
    }
    $bundle = Join-Path $env:USERPROFILE '.gcloud-ca-bundle.pem'
    $blocked = @(Get-ChildItem Cert:\CurrentUser\Disallowed, Cert:\LocalMachine\Disallowed -ErrorAction SilentlyContinue | ForEach-Object { $_.Thumbprint })
    $certs = @(Get-ChildItem Cert:\LocalMachine\Root, Cert:\CurrentUser\Root, Cert:\LocalMachine\CA |
        Where-Object { $blocked -notcontains $_.Thumbprint } |
        Sort-Object Thumbprint -Unique)
    $certs | ForEach-Object {
        '-----BEGIN CERTIFICATE-----'
        [Convert]::ToBase64String($_.RawData, 'InsertLineBreaks')
        '-----END CERTIFICATE-----'
    } | Set-Content $bundle -Encoding ASCII
    & $gcloud config set core/custom_ca_certs_file $bundle
    if ($LASTEXITCODE -ne 0) {
        throw "gcloud config set core/custom_ca_certs_file failed (exit $LASTEXITCODE)."
    }
    Write-Output "gcloud now trusts $($certs.Count) Windows certificates ($bundle)."
    Write-Output 'This list replaces the default list of gcloud. To undo it, run: gcloud config unset core/custom_ca_certs_file'
}

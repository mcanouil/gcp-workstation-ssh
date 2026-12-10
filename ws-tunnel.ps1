# Copyright (c) 2026 Mickaël Canouil
# Author: Mickaël Canouil <pro@mickael.canouil.dev> (https://mickael.canouil.fr)
# Licensed under the MIT Licence. See the LICENSE file.

<#
.SYNOPSIS
Starts a workstation and a tunnel to it. The SSH config runs this script, you do not.

.DESCRIPTION
If the workstation is stopped or suspended, it starts the workstation.
It then opens a local tunnel to port 22 of the workstation and waits until sshd answers.
Each step goes to the standard error output and to ~\.ssh\ws-tunnel.log.
The exit code is 0 when the workstation is ready, and 1 when it is not.
SSH then connects to the local port, and fails with "connection refused" when the exit code is 1.
Only one run at a time can work on a port. A second run waits for the first.
If the port belongs to another program, the script stops and does not touch that program.

.PARAMETER Workstation
Name of the workstation in Google Cloud Workstations.

.PARAMETER Config
Name of the workstation configuration.

.PARAMETER Port
Local port of the tunnel, from 1024 to 65535.

.PARAMETER Project
Google Cloud project.

.PARAMETER Cluster
Workstation cluster.

.PARAMETER Region
Region of the cluster.
#>
param(
    [Parameter(Mandatory)][ValidatePattern('^[a-z0-9][a-z0-9-]*$')][string]$Workstation,
    [Parameter(Mandatory)][ValidatePattern('^[a-z0-9][a-z0-9-]*$')][string]$Config,
    [Parameter(Mandatory)][ValidateRange(1024, 65535)][int]$Port,
    [Parameter(Mandatory)][ValidatePattern('^[a-z0-9][a-z0-9-]*$')][string]$Project,
    [Parameter(Mandatory)][ValidatePattern('^[a-z0-9][a-z0-9-]*$')][string]$Cluster,
    [Parameter(Mandatory)][ValidatePattern('^[a-z0-9][a-z0-9-]*$')][string]$Region
)
$ErrorActionPreference = 'Stop'

$LogDir = Join-Path $env:USERPROFILE '.ssh'
$LogFile = Join-Path $LogDir 'ws-tunnel.log'
$TunnelOut = Join-Path $LogDir "ws-tunnel-$Port.out"
$TunnelErr = Join-Path $LogDir "ws-tunnel-$Port.err"
$TunnelHost = '127.0.0.1'
$TunnelArguments = "--project=$Project --region=$Region --cluster=$Cluster --config=$Config --local-host-port=${TunnelHost}:$Port $Workstation 22"
$script:TunnelStarted = $false

if ((Test-Path $LogFile) -and ((Get-Item $LogFile).Length -gt 524288)) {
    Move-Item $LogFile "$LogFile.old" -Force -ErrorAction SilentlyContinue
}

function Write-Log([string]$Message) {
    $line = '{0} [{1}:{2}] {3}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Workstation, $Port, $Message
    [Console]::Error.WriteLine($line)
    try {
        Add-Content -Path $LogFile -Value $line -ErrorAction Stop
    } catch {
        [Console]::Error.WriteLine("(could not write to $LogFile)")
    }
}

function Stop-WithError([string]$Message) {
    Write-Log "ERROR: $Message"
    if ($script:TunnelStarted -and (Test-Path $TunnelErr)) {
        Get-Content $TunnelErr -Tail 10 | ForEach-Object { Write-Log "gcloud: $_" }
    }
    Write-Log "Full log: $LogFile"
    exit 1
}

$Gcloud = Join-Path $env:LOCALAPPDATA 'Google\Cloud SDK\google-cloud-sdk\bin\gcloud.cmd'
if (-not (Test-Path $Gcloud)) {
    $Gcloud = (Get-Command gcloud.cmd -ErrorAction Stop).Source
}

function Test-Tunnel {
    try {
        $probe = [Net.Sockets.TcpClient]::new($TunnelHost, $Port)
        $probe.Close()
        $true
    } catch {
        $false
    }
}

function Test-TunnelAlive {
    try {
        $client = [Net.Sockets.TcpClient]::new($TunnelHost, $Port)
        try {
            $stream = $client.GetStream()
            $stream.ReadTimeout = 8000
            $buffer = New-Object byte[] 4
            return ($stream.Read($buffer, 0, 4) -gt 0)
        } finally {
            $client.Close()
        }
    } catch {
        return $false
    }
}

function Test-TunnelAnswers {
    foreach ($attempt in 1..2) {
        if (Test-TunnelAlive) {
            return $true
        }
        Start-Sleep -Seconds 2
    }
    $false
}

function Get-ListenerProcess {
    $connection = Get-NetTCPConnection -State Listen -LocalPort $Port -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $connection) {
        return $null
    }
    Get-CimInstance Win32_Process -Filter "ProcessId = $($connection.OwningProcess)"
}

function Stop-Tunnel {
    $pattern = "start-tcp-tunnel.*--local-host-port=[^ ]+:$Port "
    Get-CimInstance Win32_Process |
        Where-Object { $_.CommandLine -match $pattern } |
        ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
    $deadline = (Get-Date).AddSeconds(10)
    while ((Test-Tunnel) -and ((Get-Date) -lt $deadline)) {
        Start-Sleep -Milliseconds 300
    }
    if (Test-Tunnel) {
        Stop-WithError "Could not stop the old tunnel on port $Port."
    }
}

function Resolve-ExistingTunnel {
    if (-not (Test-Tunnel)) {
        return $false
    }
    $listener = Get-ListenerProcess
    if (-not $listener) {
        Stop-WithError "Port $Port is in use by a process that this script cannot identify. Free the port or set another 'port' in the YAML file."
    }
    $commandLine = [string]$listener.CommandLine
    if (-not $commandLine.Contains('start-tcp-tunnel')) {
        Stop-WithError "Port $Port is used by $($listener.Name) (process $($listener.ProcessId)), not by a tunnel. Free the port or set another 'port' in the YAML file."
    }
    if (-not $commandLine.Contains($TunnelArguments)) {
        Write-Log "Port $Port is held by a tunnel for another workstation or an older setup. Stopping it..."
        Stop-Tunnel
        return $false
    }
    if (Test-TunnelAnswers) {
        return $true
    }
    Write-Log "Tunnel on port $Port listens but sshd does not answer (stale, workstation stopped or suspended?). Restarting it..."
    Stop-Tunnel
    $false
}

function Start-WorkstationIfStopped {
    $ErrorActionPreference = 'Continue'
    $target = @($Workstation, "--project=$Project", "--region=$Region", "--cluster=$Cluster", "--config=$Config")
    Write-Log 'Checking workstation state...'
    $state = (& $Gcloud workstations describe @target '--format=value(state)' 2>$null | Out-String).Trim()
    if ($state -eq 'STATE_RUNNING') {
        Write-Log 'Workstation is running.'
        return
    }
    Write-Log "Workstation state is '$state'. Starting it, this can take a few minutes..."
    & $Gcloud workstations start @target --quiet 2>&1 | ForEach-Object { Write-Log "gcloud: $_" }
    if ($LASTEXITCODE -ne 0) {
        Stop-WithError "Could not start $Workstation (gcloud exit $LASTEXITCODE). Are you logged in (gcloud auth login)?"
    }
    Write-Log 'Workstation started.'
}

function Start-Tunnel {
    Write-Log "Starting tunnel on port $Port (details: $TunnelErr)..."
    $commandLine = 'cmd.exe /c ""{0}" workstations start-tcp-tunnel {1} >"{2}" 2>"{3}""' -f $Gcloud, $TunnelArguments, $TunnelOut, $TunnelErr
    $hidden = New-CimInstance -ClassName Win32_ProcessStartup -ClientOnly -Property @{ ShowWindow = [uint16]0 }
    $created = Invoke-CimMethod -ClassName Win32_Process -MethodName Create -Arguments @{ CommandLine = $commandLine; ProcessStartupInformation = $hidden }
    if ($created.ReturnValue -ne 0) {
        Stop-WithError "Could not start gcloud (Win32_Process.Create returned $($created.ReturnValue))."
    }
    $script:TunnelStarted = $true
    $created.ProcessId
}

function Wait-ForTunnel([int]$TunnelPid) {
    $started = Get-Date
    $lastNote = $started
    while (-not (Test-Tunnel)) {
        if (-not (Get-Process -Id $TunnelPid -ErrorAction SilentlyContinue)) {
            Stop-WithError 'gcloud exited before the tunnel opened.'
        }
        $now = Get-Date
        if (($now - $started).TotalSeconds -gt 45) {
            Stop-WithError "Tunnel did not open on port $Port within 45 s."
        }
        if (($now - $lastNote).TotalSeconds -ge 5) {
            Write-Log "Waiting for the tunnel ($([int]($now - $started).TotalSeconds) s)..."
            $lastNote = $now
        }
        Start-Sleep -Milliseconds 500
    }
    Write-Log 'Tunnel is up. Waiting for sshd on the workstation...'
}

function Wait-ForSshd([int]$TunnelPid) {
    $deadline = (Get-Date).AddSeconds(120)
    while (-not (Test-TunnelAlive)) {
        if (-not (Get-Process -Id $TunnelPid -ErrorAction SilentlyContinue)) {
            Stop-WithError 'gcloud stopped while the script waited for sshd.'
        }
        if ((Get-Date) -gt $deadline) {
            Stop-WithError 'Tunnel is up but sshd on the workstation did not answer within 120 s.'
        }
        Write-Log 'sshd not answering yet, retrying...'
        Start-Sleep -Seconds 2
    }
}

function Invoke-Main {
    Write-Log 'Connection requested.'
    if (Resolve-ExistingTunnel) {
        Write-Log "Tunnel already listening and answering on port $Port."
        Write-Log 'Ready.'
        return
    }
    Start-WorkstationIfStopped
    $tunnelPid = Start-Tunnel
    Wait-ForTunnel $tunnelPid
    Wait-ForSshd $tunnelPid
    Write-Log 'Ready.'
}

$mutex = [Threading.Mutex]::new($false, "Local\ws-tunnel-$Port")
$locked = $false
try {
    try {
        $locked = $mutex.WaitOne([TimeSpan]::FromMinutes(5))
    } catch [Threading.AbandonedMutexException] {
        $locked = $true
    }
    if (-not $locked) {
        Stop-WithError "Another connection to $Workstation is still starting (waited 5 minutes)."
    }
    Invoke-Main
} finally {
    if ($locked) {
        $mutex.ReleaseMutex()
    }
    $mutex.Dispose()
}
exit 0

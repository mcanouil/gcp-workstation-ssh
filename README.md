# SSH access to GCP Workstations

This repository lets you connect to Google Cloud Workstations, the GCP Workstation service, with `ssh` and with VS Code Remote-SSH.
It works on Windows.
Run it from Windows PowerShell, not from WSL.

When you connect, a script does three things:

1. It starts the workstation if it is stopped or suspended.
2. It opens a tunnel.
   A tunnel is a local port that forwards traffic to the workstation.
3. It waits until the workstation accepts SSH connections.

Then `ssh` connects to the local port.
You do not need SSH keys.

## Security

Google Cloud IAM controls who can open the tunnel.
IAM does not control who uses the local port.
While a tunnel runs, any program on your PC can connect to `127.0.0.1:<port>`.
The workstation does not ask for a password or a key, so that program gets a shell as the workstation user.
Use this setup only on a PC that you trust.

The SSH config sets `StrictHostKeyChecking no` and `UserKnownHostsFile NUL`.
Workstation host keys change each time the workstation restarts, so SSH cannot remember them.
Because of this, SSH does not notice a wrong server on the port.
The tunnel script reduces this risk.
It connects only to a tunnel that it started for the same workstation, and it stops when another program uses the port.

## Requirements

- The [Google Cloud CLI](https://cloud.google.com/sdk/docs/install) (`gcloud`), signed in with [`gcloud auth login`](https://cloud.google.com/sdk/gcloud/reference/auth/login).
- The [Cloud Workstations User role](https://cloud.google.com/workstations/docs/access-control) (`roles/workstations.user`) on each workstation.
- The [OpenSSH client that comes with Windows](https://learn.microsoft.com/en-us/windows-server/administration/openssh/openssh_install_firstuse) (`ssh.exe`).
- For VS Code, the [Remote - SSH extension](https://code.visualstudio.com/docs/remote/ssh).
- A Windows user folder whose path has none of these characters: `% " ' & ^ | < > !`.

## Install

1. Copy `workstations.example.yml` to `workstations.yml`.
   Edit the copy and list your workstations (see "Configure").
2. Open PowerShell in this folder and run:

   ```powershell
   powershell -ExecutionPolicy Bypass -File .\install.ps1
   ```

   The script copies `ws-tunnel.ps1` to `~\.ssh\`.
   It writes one block into `~\.ssh\config`, between the lines `# BEGIN ws-setup` and `# END ws-setup`.
   On the first run, it puts the block at the top of the file.
   SSH uses the first value that it finds, so the block then wins over a later `Host *`.
   It does not change the rest of your config.
   If the rest of your config already has a `Host` or `Match host` entry with a workstation name, the script stops and lists those lines.
   Remove them or rename the workstation, then run the script again.
   It saves a copy of your old config as `config.bak-<date>` and keeps the last five copies.

3. If you see `CERTIFICATE_VERIFY_FAILED`, run the install again with `-FixCertificates`.
   A company proxy causes this error.
   The option exports the Windows certificates to `~\.gcloud-ca-bundle.pem`.
   It then sets this file as the certificate file of `gcloud`.
   This replaces the certificate list of `gcloud` for all `gcloud` commands.
   If a command fails away from the proxy, run `gcloud config unset core/custom_ca_certs_file`.

Run `install.ps1` again each time you change `workstations.yml`.
A host that you remove from the file disappears from your SSH config.
If a running tunnel no longer matches the file, the install stops it.

## Options

| Option               | Meaning                                                                                       |
| -------------------- | --------------------------------------------------------------------------------------------- |
| `-ConfigFile <path>` | Use another YAML file. Default: `workstations.yml` or `workstations.yaml` next to the script. |
| `-FixCertificates`   | Give `gcloud` the Windows certificates. Use it for `CERTIFICATE_VERIFY_FAILED`.               |
| `-Help`              | Show the help text and stop.                                                                  |

Run `powershell -ExecutionPolicy Bypass -File .\install.ps1 -Help` for the full help with examples.
`Get-Help .\ws-tunnel.ps1 -Full` describes the tunnel script.

## Configure

`workstations.yml` has two parts.
`defaults` holds the values that most workstations share.
`workstations` lists the workstations.

```yaml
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
```

| Key           | Required | Meaning                                                                             |
| ------------- | -------- | ----------------------------------------------------------------------------------- |
| `name`        | yes      | SSH host name. You type `ssh <name>`.                                               |
| `workstation` | yes      | Name of the workstation in Google Cloud Workstations.                               |
| `config`      | yes      | Name of its workstation configuration.                                              |
| `project`     | yes      | Google Cloud project. Can come from `defaults`.                                     |
| `region`      | yes      | Region of the cluster. Can come from `defaults`.                                    |
| `cluster`     | yes      | Workstation cluster. Can come from `defaults`.                                      |
| `user`        | no       | Login name on the workstation. Default: `user`.                                     |
| `port`        | no       | Local port, from 1024 to 65535. Default: `base_port` plus the position in the list. |

An item can override any value from `defaults`.
Only `base_port` and `port` are numbers, and they must be whole numbers.
The install rejects values that contain other characters than these:

- `name`: letters, digits, dots, hyphens and underscores, starting with a letter or digit.
- `workstation`, `config`, `project`, `region`, `cluster`: lower-case letters, digits and hyphens, starting with a letter or digit.
- `user`: letters, digits, dots, hyphens and underscores.

Each workstation needs its own local port, and the install stops if two workstations share one.
Give a workstation a fixed `port` if you want to change the order of the list and keep its port.
If Windows reserves a port, choose another one.
Run `netsh int ipv4 show excludedportrange protocol=tcp` to see the reserved ranges.

The file name can be `workstations.yml` or `workstations.yaml`.
To use a file in another place, run `install.ps1 -ConfigFile <path>`.

The install reads a small part of YAML.
It accepts `key: value` lines, list items that start with a hyphen, and `#` comments.
It rejects anything else, including unknown keys, and names the line.

## Connect

In a terminal, run `ssh <name>`.
In VS Code, press `F1`, run `Remote-SSH: Connect to Host...`, and pick the name.

A stopped workstation takes about three minutes to start.
A suspended workstation takes about one minute.
A running workstation connects in a few seconds.

VS Code stops waiting after 15 seconds by default.
Add this line to the VS Code `settings.json` to give it more time:

```json
"remote.SSH.connectTimeout": 300
```

VS Code asks for the operating system of each new host.
To skip the question, add the host names to `remote.SSH.remotePlatform` in `settings.json`:

```json
"remote.SSH.remotePlatform": { "ws-one": "linux", "ws-two": "linux" }
```

The first VS Code connection also downloads the VS Code server to the workstation.
This takes a few minutes.
If it is slow, add `"remote.SSH.localServerDownload": "always"` to `settings.json`.
VS Code then downloads the server on your PC and uploads it.

## If something goes wrong

Read `~\.ssh\ws-tunnel.log`.
It has a time-stamped line for each step.
When a step fails, the log shows the last lines of the `gcloud` output.
The script starts a new log file when the old one is larger than 512 KB, and keeps the old one as `ws-tunnel.log.old`.
In VS Code, the same lines appear in `View` > `Output` > `Remote - SSH`.

The output of the tunnel itself is in `~\.ssh\ws-tunnel-<port>.err`.

If the script fails, SSH still tries to connect and then reports `connection refused`.
The lines before that message give the reason.

The tunnel runs with your stored user environment.
It does not see a proxy variable that you set only in one terminal session.
Set the proxy with `gcloud config set proxy/...` or in the Windows user environment.

To stop all tunnels, run this in PowerShell:

```powershell
Get-CimInstance Win32_Process |
    Where-Object CommandLine -match 'start-tcp-tunnel' |
    ForEach-Object { Stop-Process -Id $_.ProcessId -Force }
```

The tunnel keeps running after you close `ssh`.
The next connection reuses it.
If the workstation stopped in the meantime, the script finds the dead tunnel and restarts it.
If two connections start at the same time, the second one waits for the first.

## Files

| File                       | Purpose                                                                            |
| -------------------------- | ---------------------------------------------------------------------------------- |
| `workstations.example.yml` | Example of the workstations file, with placeholder values.                         |
| `workstations.yml`         | Your workstations. You create it from the example. This is the only file you edit. |
| `install.ps1`              | Reads the YAML file, writes the SSH config, copies the tunnel script.              |
| `ws-tunnel.ps1`            | Runs when you connect. Starts the workstation and the tunnel.                      |

## Citation

If you use _gcp-workstation-ssh_ in your work, please cite it.
Citation metadata is in [`CITATION.cff`](CITATION.cff).
GitHub renders it via the "Cite this repository" widget on the repository sidebar.

## Licence

Released under the MIT Licence.
See the [LICENSE](LICENSE) file for details.

<p align="center">
  <img src="assets/banner.png" alt="PSRemoteDeploy: installs software on remote Windows machines" width="100%">
</p>

<p align="center">
  <img src="https://img.shields.io/badge/PowerShell-5.1%2B-174f96?labelColor=2b3034" alt="Requires PowerShell 5.1 or later">
  <img src="https://img.shields.io/badge/installers-.exe%20%7C%20.msi-174f96?labelColor=2b3034" alt="Works with .exe and .msi installers">
  <a href="https://github.com/Slade-Bennett/PSRemoteDeploy/actions/workflows/tests.yml"><img src="https://img.shields.io/github/actions/workflow/status/Slade-Bennett/PSRemoteDeploy/tests.yml?branch=main&label=tests&labelColor=2b3034" alt="Tests status"></a>
  <a href="LICENSE"><img src="https://img.shields.io/github/license/Slade-Bennett/PSRemoteDeploy?labelColor=2b3034&color=174f96" alt="License"></a>
</p>

PSRemoteDeploy installs an `.exe` or `.msi` on a remote Windows machine with one command. It checks that the machine is reachable, copies the installer over, runs it silently and confirms that the software is there. Each piece of software is described in a small JSON file, so adding another one doesn't mean changing the script.

## Quick start

1. [**Download the ZIP**](https://github.com/Slade-Bennett/PSRemoteDeploy/archive/refs/heads/main.zip) and extract it, or clone the repository.

2. Open PowerShell **as administrator** in that folder, then allow the script to run. The first line only affects the open window. The second is for files that came from the ZIP:

   ```powershell
   Set-ExecutionPolicy -Scope Process RemoteSigned
   Get-ChildItem *.ps1 | Unblock-File
   ```

3. Put the installer on a network share, then set `NetworkSharePath` and `InstallerFilename` in one of the files in `configs`.

4. Run it:

   ```powershell
   .\Install-RemoteSoftware.ps1 -ComputerName SERVER01 -Config .\configs\python-exe.json
   ```

A successful run ends like this:

```text
========================================
  Installation Result
========================================

  Status:    SUCCESS
  Verified:  Yes
```

## Requirements

| Where | What you need |
|---|---|
| **Your machine** | PowerShell 5.1 or later, run as administrator |
| **Your account** | Administrator rights on the target, and read access to the share |
| **Target machine** | WinRM turned on, and ping and administrative shares (such as `C$`) allowed through the firewall |

The script connects as the account you are signed in with. There is no option to enter different credentials.

> [!NOTE]
> Use the computer's name, not its IP address. By default, PowerShell remoting only accepts an IP address if it is in your TrustedHosts list.

## What it does

| Step | What happens |
|---|---|
| **Check** | Looks up the name, pings the target and tests WinRM |
| **Copy** | Copies the installer from the share to the target's temp folder and compares the file sizes |
| **Install** | Runs the installer silently in a remote session |
| **Verify** | Looks for a file that should exist after the install |
| **Clean up** | Deletes the installer from the target. If the connection was lost, it is left there because the install may still be running |

If a check or the copy fails, it stops there and nothing is installed. Your machine does the copying, so the target doesn't need access to the share.

## Usage

```powershell
.\Install-RemoteSoftware.ps1 -ComputerName <name> -Config <path>
```

| Option | What it does |
|---|---|
| `-ComputerName <name>` | The machine to install on |
| `-Config <path>` | The JSON file that describes the software |
| `-Help` | Shows the help |

The extension in `InstallerFilename` decides how the installer runs. An `.exe` is run directly, and an `.msi` is run with `msiexec /i`.

## Adding software

Copy a file in `configs`, change the values and save it under a new name. All fields are required except `SuccessCodes`.

| Field | What it sets |
|---|---|
| `DisplayName` | Name shown in the output |
| `NetworkSharePath` | Share that holds the installer |
| `InstallerFilename` | File name of the installer |
| `RemoteTempPath` | Folder on the target to copy the installer to. It is created if needed |
| `InstallPath` | Where the software gets installed |
| `SilentArgs` | Arguments for a silent install. `{{InstallPath}}` is replaced with the path above |
| `VerifyPath` | A file to look for afterwards, relative to `InstallPath` |
| `ExitCodes` | What the installer's exit codes mean, shown if it fails |
| `SuccessCodes` | Optional. Other exit codes that mean success, such as `[3010]` |

`0` always counts as success. For an `.msi`, so do `1641` and `3010`, which mean a reboot has started or is needed. Vendors choose their own codes for an `.exe`, so only list one in `SuccessCodes` if the vendor's documentation says it means success.

JSON needs every backslash doubled, so `C:\Temp` is written as `C:\\Temp`.

<details>
<summary><b>Example for an .exe</b></summary>

<br>

This is [`configs/python-exe.json`](configs/python-exe.json):

```json
{
    "DisplayName": "Python 3.14.3",
    "NetworkSharePath": "\\\\SMB\\Shared\\",
    "InstallerFilename": "python-3.14.3-amd64.exe",
    "RemoteTempPath": "C:\\Temp",
    "InstallPath": "C:\\Program Files\\Python314",
    "SilentArgs": "/quiet InstallAllUsers=1 PrependPath=1 TargetDir=\"{{InstallPath}}\"",
    "VerifyPath": "python.exe",
    "ExitCodes": {
        "0": "Success",
        "1": "General error",
        "1602": "User cancelled",
        "1603": "Fatal error during installation"
    }
}
```

Silent arguments differ between installers, so check the vendor's documentation. For NSIS installers such as Anaconda's, `/D=` has to come last and must not be in quotes.

</details>

<details>
<summary><b>Example for an .msi</b></summary>

<br>

The script runs `msiexec /i` with the installer's path for you, so `SilentArgs` only holds what comes after it. Save this as `configs/7zip-msi.json`:

```json
{
    "DisplayName": "7-Zip 26.02",
    "NetworkSharePath": "\\\\SMB\\Shared\\",
    "InstallerFilename": "7z2602-x64.msi",
    "RemoteTempPath": "C:\\Temp",
    "InstallPath": "C:\\Program Files\\7-Zip",
    "SilentArgs": "/qn /norestart INSTALLDIR=\"{{InstallPath}}\"",
    "VerifyPath": "7z.exe",
    "ExitCodes": {
        "0": "Success",
        "1602": "User cancelled installation",
        "1603": "Fatal error during installation",
        "3010": "Success, reboot required"
    }
}
```

The property that sets the folder varies. `INSTALLDIR` is common, but some packages use another name.

</details>

> [!WARNING]
> The script never restarts the target, but an installer can. For an `.msi`, include `/norestart` in `SilentArgs`, as in the example.

## Exit codes

| Code | Meaning |
|---|---|
| `0` | Installed. The output says if a reboot is needed |
| `1` | Not run as administrator |
| `2` | `-ComputerName` or `-Config` was left out |
| `10` | The target didn't answer a ping |
| `11` | The name could not be resolved |
| `12` | WinRM is not available on the target |
| `13` | The remote session could not be opened |
| `20` | The temp folder could not be created |
| `21` | The installer was not found on the share |
| `22` | The copy failed |
| `23` | The copied file is missing or has a different size |
| `30` | The config file was not found |
| `31` | The config file is not valid. The output says why |
| `40` | The installer could not be started on the target |
| `41` | The connection was lost during the install, so the result is unknown |
| `99` | Unexpected error |
| Above `100` | The installer's own exit code plus 100. For example, `1703` is installer code 1603 |
| Below `0` | The installer's own exit code, unchanged |

> [!IMPORTANT]
> A run also returns `0` when the installer succeeds but the `VerifyPath` file isn't found. The output then says **SUCCESS (unverified)**, so check for that if you automate this.

## Troubleshooting

<details>
<summary><b>WinRM is not available</b></summary>

<br>

Run this on the target as administrator:

```powershell
Enable-PSRemoting -Force
```

</details>

<details>
<summary><b>Access is denied, or the copy fails</b></summary>

<br>

- Make sure your account is an administrator on the target.
- Allow **File and Printer Sharing** through the target's firewall.
- Check that you can open `\\SERVER01\C$` in File Explorer.

</details>

<details>
<summary><b>The result is "SUCCESS (unverified)"</b></summary>

<br>

The installer reported success, but the file in `VerifyPath` wasn't there.

- Check that `InstallPath` is where the software really went. Some installers ignore a custom folder.
- Check that `VerifyPath` is relative to `InstallPath`.
- Restart the target if the installer needs it, then look again.

</details>

<details>
<summary><b>The result is "UNKNOWN"</b></summary>

<br>

The connection dropped while the installer was running, usually because the target restarted. The install may have finished or may still be running.

- Check for the software on the target before you try again.
- Delete the leftover installer. The output shows where it is.
- If an `.msi` caused the restart, add `/norestart` to `SilentArgs`.

</details>

<details>
<summary><b>An .exe install fails with 3110 or 1741</b></summary>

<br>

These are installer codes 3010 and 1641. They often mean that the install worked and a reboot is needed or has started. If the vendor's documentation confirms that, add them to the config:

```json
"SuccessCodes": [1641, 3010]
```

</details>

## Development

The tests use stand-ins for the network, the remote machine and the installers, so they change nothing on your machine. Run them on Windows, as administrator, with [Pester 5](https://pester.dev):

```powershell
Invoke-Pester .\tests
```

GitHub Actions runs them on every push, in Windows PowerShell 5.1 and PowerShell 7.

## License

[MIT](LICENSE)

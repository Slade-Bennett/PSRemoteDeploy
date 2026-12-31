<#
.SYNOPSIS
    Installs .exe and .msi software on a remote Windows machine.

.DESCRIPTION
    Copies an installer from a network share to a remote machine, runs it silently
    through PowerShell remoting and checks that the software is there afterwards.
    The software is described in a JSON config file. The installer's file extension
    decides whether it is run directly (.exe) or with msiexec (.msi).

.PARAMETER ComputerName
    The name of the machine to install on.

.PARAMETER Config
    Path to the JSON config file that describes the software.

.PARAMETER Help
    Shows the help. Add -Config to also show what that config installs.

.EXAMPLE
    .\Install-RemoteSoftware.ps1 -ComputerName SERVER01 -Config .\configs\python-exe.json

.NOTES
    Requires PowerShell 5.1, administrator rights on both machines and WinRM on the target.
#>

#Requires -Version 5.1

param(
    [string]$ComputerName,
    [string]$Config,
    [switch]$Help
)

# Codes below 100 are the script's own. Installer codes are reported as 100 + code.
$Script:ExitCodes = @{
    Success              = 0
    NotAdmin             = 1
    MissingParameter     = 2
    TargetUnreachable    = 10
    DnsResolutionFailed  = 11
    WinRMUnavailable     = 12
    RemoteSessionFailed  = 13
    TempDirectoryFailed  = 20
    SourceFileNotFound   = 21
    FileCopyFailed       = 22
    FileCopyVerifyFailed = 23
    ConfigNotFound       = 30
    ConfigInvalid        = 31
    InstallerNotStarted  = 40
    ResultUnknown        = 41
    UnexpectedError      = 99
    InstallerOffset      = 100
}

#region Functions

function Show-Help {
    param([object]$LoadedConfig)

    Write-Host ""
    Write-Host "  Install-RemoteSoftware.ps1" -ForegroundColor Cyan
    Write-Host "  Installs .exe and .msi software on a remote Windows machine" -ForegroundColor Gray
    Write-Host ""
    Write-Host "  USAGE:" -ForegroundColor Yellow
    Write-Host "    .\Install-RemoteSoftware.ps1 -ComputerName <name> -Config <path>"
    Write-Host ""
    Write-Host "  PARAMETERS:" -ForegroundColor Yellow
    Write-Host "    -ComputerName    Name of the machine to install on"
    Write-Host "    -Config          Path to the JSON config file"
    Write-Host "    -Help            Show this help"
    Write-Host ""
    Write-Host "  EXAMPLE:" -ForegroundColor Yellow
    Write-Host "    .\Install-RemoteSoftware.ps1 -ComputerName SERVER01 -Config .\configs\python-exe.json"
    Write-Host ""
    Write-Host "  EXIT CODES:" -ForegroundColor Yellow
    Write-Host "    0     Installed"
    Write-Host "    1     Not run as administrator"
    Write-Host "    2     -ComputerName or -Config is missing"
    Write-Host "    10    Target did not answer a ping"
    Write-Host "    11    Name could not be resolved"
    Write-Host "    12    WinRM is not available"
    Write-Host "    13    Remote session could not be opened"
    Write-Host "    20    Temp folder could not be created"
    Write-Host "    21    Installer not found on the share"
    Write-Host "    22    Copy failed"
    Write-Host "    23    Copied file is missing or has a different size"
    Write-Host "    30    Config file not found"
    Write-Host "    31    Config file is not valid"
    Write-Host "    40    Installer could not be started"
    Write-Host "    41    Connection lost during the install, result unknown"
    Write-Host "    99    Unexpected error"
    Write-Host "    100+  Installer exit code plus 100 (1703 is installer code 1603)"
    Write-Host "    < 0   Negative installer exit code, unchanged"

    if ($LoadedConfig) {
        Write-Host ""
        Write-Host "  LOADED CONFIG:" -ForegroundColor Yellow
        Write-Host "    Software:      $($LoadedConfig.DisplayName)"
        Write-Host "    Installer:     $($LoadedConfig.InstallerFilename)"
        Write-Host "    Share:         $($LoadedConfig.NetworkSharePath)"
        Write-Host "    Install path:  $($LoadedConfig.InstallPath)"
    }
    Write-Host ""
}

# Join-Path fails when the drive does not exist on this machine, and these paths
# belong to the target, so they are joined as text.
function Join-PathText {
    param([string]$Parent, [string]$Child)

    return $Parent.TrimEnd('\') + '\' + $Child.TrimStart('\')
}

# Returns the config, or $null after printing what is wrong with it.
function Import-InstallerConfig {
    param([string]$ConfigPath)

    try {
        $config = Get-Content -LiteralPath $ConfigPath -Raw -Encoding UTF8 -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
    }
    catch {
        Write-Host "ERROR: Config file could not be read: $($_.Exception.Message)" -ForegroundColor Red
        return $null
    }

    if ($config -isnot [System.Management.Automation.PSCustomObject]) {
        Write-Host "ERROR: Config file does not contain a JSON object" -ForegroundColor Red
        return $null
    }

    foreach ($field in 'DisplayName', 'NetworkSharePath', 'InstallerFilename', 'RemoteTempPath', 'InstallPath', 'SilentArgs', 'VerifyPath') {
        if ([string]::IsNullOrWhiteSpace($config.$field)) {
            Write-Host "ERROR: Config field is missing or empty: $field" -ForegroundColor Red
            return $null
        }
    }
    if ($config.ExitCodes -isnot [System.Management.Automation.PSCustomObject]) {
        Write-Host "ERROR: Config field is missing or not a list of codes: ExitCodes" -ForegroundColor Red
        return $null
    }

    $installerFilename = ([string]$config.InstallerFilename).Trim()
    if ($installerFilename -notmatch '\.(exe|msi)$') {
        Write-Host "ERROR: InstallerFilename must end in .exe or .msi: $installerFilename" -ForegroundColor Red
        return $null
    }

    # The temp folder is reached through the drive's admin share, so it needs a drive letter
    $remoteTempPath = ([string]$config.RemoteTempPath).Trim().Replace('/', '\')
    if ($remoteTempPath -notmatch '^[A-Za-z]:\\') {
        Write-Host "ERROR: RemoteTempPath must be a full path such as C:\Temp: $remoteTempPath" -ForegroundColor Red
        return $null
    }

    # Windows Installer defines 1641 and 3010 as success. For an .exe the vendor
    # decides, so only 0 counts unless the config lists more.
    $isMsi = $installerFilename -like '*.msi'
    $successCodes = @(0)
    if ($isMsi) {
        $successCodes += 1641, 3010
    }
    if ($config.PSObject.Properties['SuccessCodes']) {
        foreach ($value in @($config.SuccessCodes)) {
            $code = 0
            if (-not [int]::TryParse([string]$value, [ref]$code)) {
                Write-Host "ERROR: SuccessCodes must be whole numbers: $value" -ForegroundColor Red
                return $null
            }
            $successCodes += $code
        }
    }

    # A "$" in the path would otherwise be read as part of the replacement pattern
    $silentArgs = $config.SilentArgs -replace '\{\{InstallPath\}\}', ([string]$config.InstallPath).Replace('$', '$$')

    return [PSCustomObject]@{
        DisplayName       = $config.DisplayName
        NetworkSharePath  = $config.NetworkSharePath
        InstallerFilename = $installerFilename
        RemoteTempPath    = $remoteTempPath
        InstallPath       = $config.InstallPath
        SilentArgs        = $silentArgs
        VerifyPath        = $config.VerifyPath
        ExitCodes         = $config.ExitCodes
        SuccessCodes      = $successCodes
        IsMsi             = $isMsi
    }
}

function Test-TargetConnectivity {
    param([string]$Target)

    Write-Host "  Checking connectivity to $Target..." -ForegroundColor Gray

    Write-Host "    DNS resolution... " -NoNewline
    try {
        $addresses = @([System.Net.Dns]::GetHostAddresses($Target))
        if ($addresses.Count -eq 0) { throw "No address found" }
        Write-Host "OK ($($addresses[0].IPAddressToString))" -ForegroundColor Green
    }
    catch {
        Write-Host "FAILED" -ForegroundColor Red
        Write-Host "      Could not resolve hostname: $Target" -ForegroundColor Red
        return $Script:ExitCodes.DnsResolutionFailed
    }

    Write-Host "    Ping test... " -NoNewline
    try {
        if (-not (Test-Connection -ComputerName $Target -Count 1 -Quiet -ErrorAction Stop)) {
            throw "Target is not responding to ping"
        }
        Write-Host "OK" -ForegroundColor Green
    }
    catch {
        Write-Host "FAILED" -ForegroundColor Red
        Write-Host "      $($_.Exception.Message)" -ForegroundColor Red
        return $Script:ExitCodes.TargetUnreachable
    }

    Write-Host "    WinRM availability... " -NoNewline
    try {
        $null = Test-WSMan -ComputerName $Target -ErrorAction Stop
        Write-Host "OK" -ForegroundColor Green
    }
    catch {
        Write-Host "FAILED" -ForegroundColor Red
        Write-Host "      WinRM is not available on $Target" -ForegroundColor Red
        Write-Host "      Run this on the target: Enable-PSRemoting -Force" -ForegroundColor Yellow
        return $Script:ExitCodes.WinRMUnavailable
    }

    return $Script:ExitCodes.Success
}

function Copy-InstallerToRemote {
    param([string]$SourcePath, [string]$RemoteFolder, [string]$RemoteFile)

    Write-Host "  Verifying source file..." -ForegroundColor Gray
    Write-Host "    Source: $SourcePath" -ForegroundColor Gray
    if (-not (Test-Path -LiteralPath $SourcePath -PathType Leaf)) {
        Write-Host "    ERROR: Source file not found" -ForegroundColor Red
        return $Script:ExitCodes.SourceFileNotFound
    }
    Write-Host "    Source file exists" -ForegroundColor Green

    Write-Host "  Creating remote temp directory..." -ForegroundColor Gray
    Write-Host "    Path: $RemoteFolder" -ForegroundColor Gray
    try {
        if (-not (Test-Path -LiteralPath $RemoteFolder -PathType Container)) {
            $null = New-Item -Path $RemoteFolder -ItemType Directory -Force -ErrorAction Stop
        }
        Write-Host "    Directory ready" -ForegroundColor Green
    }
    catch {
        Write-Host "    ERROR: Failed to create directory" -ForegroundColor Red
        Write-Host "    $($_.Exception.Message)" -ForegroundColor Red
        return $Script:ExitCodes.TempDirectoryFailed
    }

    Write-Host "  Copying installer to remote machine..." -ForegroundColor Gray
    Write-Host "    Destination: $RemoteFile" -ForegroundColor Gray
    try {
        Copy-Item -LiteralPath $SourcePath -Destination $RemoteFile -Force -ErrorAction Stop
        Write-Host "    Copy completed" -ForegroundColor Green
    }
    catch {
        Write-Host "    ERROR: Copy failed" -ForegroundColor Red
        Write-Host "    $($_.Exception.Message)" -ForegroundColor Red
        return $Script:ExitCodes.FileCopyFailed
    }

    Write-Host "  Verifying copy..." -ForegroundColor Gray
    try {
        $sourceSize = (Get-Item -LiteralPath $SourcePath -ErrorAction Stop).Length
        $remoteSize = (Get-Item -LiteralPath $RemoteFile -ErrorAction Stop).Length
        if ($sourceSize -ne $remoteSize) { throw "File size mismatch (source: $sourceSize, remote: $remoteSize)" }
        Write-Host "    Verification passed" -ForegroundColor Green
    }
    catch {
        Write-Host "    ERROR: $($_.Exception.Message)" -ForegroundColor Red
        return $Script:ExitCodes.FileCopyVerifyFailed
    }

    return $Script:ExitCodes.Success
}

# Returns ScriptError (0 if the installer ran), ExitCode (the installer's own) and Verified.
function Invoke-RemoteInstall {
    param([string]$Target, [object]$Config, [string]$InstallerPath)

    $filePath = $InstallerPath
    $arguments = $Config.SilentArgs
    if ($Config.IsMsi) {
        $filePath = 'msiexec.exe'
        $arguments = "/i `"$InstallerPath`" $arguments"
    }
    $outcome = @{ ScriptError = 0; ExitCode = $null; Verified = $false }

    # Runs on the target. Errors are returned instead of thrown, so that an exception
    # from Invoke-Command always means the connection was lost.
    $remoteScript = {
        param($FilePath, $Arguments, $VerifyPath)

        $result = @{ Started = $false; ExitCode = $null; Verified = $false; Message = '' }
        try {
            $process = Start-Process -FilePath $FilePath -ArgumentList $Arguments -Wait -PassThru -WindowStyle Hidden -ErrorAction Stop
            $result.Started = $true
            $result.ExitCode = $process.ExitCode
            $result.Verified = [bool](Test-Path -Path $VerifyPath -ErrorAction SilentlyContinue)
        }
        catch {
            $result.Message = $_.Exception.Message
        }
        return $result
    }

    Write-Host "  Executing remote installation..." -ForegroundColor Gray
    Write-Host "    Command:   $filePath" -ForegroundColor Gray
    Write-Host "    Arguments: $arguments" -ForegroundColor Gray

    try {
        $session = New-PSSession -ComputerName $Target -ErrorAction Stop
    }
    catch {
        Write-Host "    ERROR: Failed to create remote session" -ForegroundColor Red
        Write-Host "    $($_.Exception.Message)" -ForegroundColor Red
        $outcome.ScriptError = $Script:ExitCodes.RemoteSessionFailed
        return $outcome
    }

    try {
        $verifyFullPath = Join-PathText $Config.InstallPath $Config.VerifyPath
        $result = Invoke-Command -Session $session -ScriptBlock $remoteScript -ArgumentList $filePath, $arguments, $verifyFullPath -ErrorAction Stop

        if ($result.Started -and $null -ne $result.ExitCode) {
            $outcome.ExitCode = [int]$result.ExitCode
            $outcome.Verified = $result.Verified
        }
        elseif ($result -and -not $result.Started) {
            Write-Host "    ERROR: The installer could not be started" -ForegroundColor Red
            Write-Host "    $($result.Message)" -ForegroundColor Red
            $outcome.ScriptError = $Script:ExitCodes.InstallerNotStarted
        }
        else {
            Write-Host "    ERROR: The target did not return a result" -ForegroundColor Red
            $outcome.ScriptError = $Script:ExitCodes.ResultUnknown
        }
    }
    catch {
        Write-Host "    ERROR: Lost the connection during the install" -ForegroundColor Red
        Write-Host "    $($_.Exception.Message)" -ForegroundColor Red
        $outcome.ScriptError = $Script:ExitCodes.ResultUnknown
    }
    finally {
        Remove-PSSession -Session $session -ErrorAction SilentlyContinue
    }

    return $outcome
}

function Remove-RemoteInstaller {
    param([string]$RemoteFolder, [string]$RemoteFile)

    Write-Host "Cleanup:" -ForegroundColor Yellow
    Write-Host "  Removing installer from remote temp..." -ForegroundColor Gray
    try {
        if (Test-Path -LiteralPath $RemoteFile -ErrorAction Stop) {
            Remove-Item -LiteralPath $RemoteFile -Force -ErrorAction Stop
            Write-Host "    Installer removed" -ForegroundColor Green
        }
        elseif (Test-Path -LiteralPath $RemoteFolder -ErrorAction Stop) {
            Write-Host "    Installer not found (already removed)" -ForegroundColor Gray
        }
        else {
            throw "The target can't be reached. It may be restarting"
        }
    }
    catch {
        Write-Host "    WARNING: Failed to remove $RemoteFile" -ForegroundColor Yellow
        Write-Host "    $($_.Exception.Message)" -ForegroundColor Yellow
    }
    Write-Host ""
}

function Get-ExitCodeMessage {
    param([int]$ExitCode, [object]$Config)

    $entry = $Config.ExitCodes.PSObject.Properties["$ExitCode"]
    if ($entry) { return $entry.Value }
    return "Unknown exit code"
}

# An installer code must never look like success or like one of the script's own codes
function ConvertTo-ScriptExitCode {
    param([int]$InstallerCode)

    if ($InstallerCode -lt 0 -or $InstallerCode -gt [int]::MaxValue - $Script:ExitCodes.InstallerOffset) {
        return $InstallerCode
    }
    return $InstallerCode + $Script:ExitCodes.InstallerOffset
}

function Write-Banner {
    param([string]$Text)

    Write-Host "========================================" -ForegroundColor Cyan
    Write-Host "  $Text" -ForegroundColor Cyan
    Write-Host "========================================" -ForegroundColor Cyan
    Write-Host ""
}

# Runs the whole deployment and returns the exit code
function Start-Deployment {
    param([string]$Target, [object]$Config)

    Write-Host "Installation Details:" -ForegroundColor Yellow
    Write-Host "  Target:          $Target" -ForegroundColor Gray
    Write-Host "  Software:        $($Config.DisplayName)" -ForegroundColor Gray
    Write-Host "  Installer:       $($Config.InstallerFilename)" -ForegroundColor Gray
    Write-Host "  Install Path:    $($Config.InstallPath)" -ForegroundColor Gray
    Write-Host ""

    Write-Host "Pre-flight Checks:" -ForegroundColor Yellow
    $code = Test-TargetConnectivity -Target $Target
    Write-Host ""
    if ($code -ne $Script:ExitCodes.Success) {
        Write-Host "Pre-flight checks failed. Aborting." -ForegroundColor Red
        return $code
    }

    # InstallerFilename may include a subfolder of the share. Only the file itself is copied.
    $fileName = ($Config.InstallerFilename -split '[\\/]')[-1]
    $sourcePath = Join-PathText $Config.NetworkSharePath $Config.InstallerFilename
    $installerPath = Join-PathText $Config.RemoteTempPath $fileName
    $remoteFolder = "\\$Target\" + $Config.RemoteTempPath.Replace(':', '$')
    $remoteFile = Join-PathText $remoteFolder $fileName

    Write-Host "File Transfer:" -ForegroundColor Yellow
    $code = Copy-InstallerToRemote -SourcePath $sourcePath -RemoteFolder $remoteFolder -RemoteFile $remoteFile
    Write-Host ""
    if ($code -ne $Script:ExitCodes.Success) {
        if ($code -eq $Script:ExitCodes.FileCopyVerifyFailed) {
            Remove-RemoteInstaller -RemoteFolder $remoteFolder -RemoteFile $remoteFile
        }
        Write-Host "File transfer failed. Aborting." -ForegroundColor Red
        return $code
    }

    Write-Host "Installation:" -ForegroundColor Yellow
    $outcome = Invoke-RemoteInstall -Target $Target -Config $Config -InstallerPath $installerPath
    Write-Host ""

    # After a lost connection the installer may still be running, so its file stays
    $isUnknown = $outcome.ScriptError -eq $Script:ExitCodes.ResultUnknown
    if (-not $isUnknown) {
        Remove-RemoteInstaller -RemoteFolder $remoteFolder -RemoteFile $remoteFile
    }

    Write-Banner "Installation Result"

    if ($isUnknown) {
        Write-Host "  Status:    UNKNOWN" -ForegroundColor Yellow
        Write-Host "  Message:   The install may still be running, or the target may be restarting" -ForegroundColor Yellow
        Write-Host "  Check:     Look for the software on $Target before trying again" -ForegroundColor Yellow
        Write-Host "  Left over: $remoteFile" -ForegroundColor Yellow
        return $outcome.ScriptError
    }

    if ($outcome.ScriptError -ne 0) {
        Write-Host "  Status:    FAILED" -ForegroundColor Red
        Write-Host "  Message:   The installer did not run" -ForegroundColor Red
        return $outcome.ScriptError
    }

    if ($Config.SuccessCodes -notcontains $outcome.ExitCode) {
        Write-Host "  Status:    FAILED" -ForegroundColor Red
        Write-Host "  Exit Code: $($outcome.ExitCode)" -ForegroundColor Red
        Write-Host "  Message:   $(Get-ExitCodeMessage -ExitCode $outcome.ExitCode -Config $Config)" -ForegroundColor Red
        return ConvertTo-ScriptExitCode -InstallerCode $outcome.ExitCode
    }

    if ($outcome.Verified) {
        Write-Host "  Status:    SUCCESS" -ForegroundColor Green
        Write-Host "  Verified:  Yes" -ForegroundColor Green
    }
    else {
        Write-Host "  Status:    SUCCESS (unverified)" -ForegroundColor Yellow
        Write-Host "  Verified:  No" -ForegroundColor Yellow
        Write-Host "  Message:   $($Config.VerifyPath) was not found in $($Config.InstallPath)" -ForegroundColor Yellow
    }
    if ($outcome.ExitCode -eq 1641) {
        Write-Host "  Note:      Reboot has been initiated" -ForegroundColor Yellow
    }
    elseif ($outcome.ExitCode -eq 3010) {
        Write-Host "  Note:      Reboot required to complete installation" -ForegroundColor Yellow
    }
    return $Script:ExitCodes.Success
}

#endregion

#region Main

if ($Help) {
    $loadedConfig = $null
    if ($Config) { $loadedConfig = Import-InstallerConfig -ConfigPath $Config }
    Show-Help -LoadedConfig $loadedConfig
    exit $Script:ExitCodes.Success
}

if (-not $ComputerName -or -not $Config) {
    Write-Host ""
    Write-Host "ERROR: -ComputerName and -Config are both required" -ForegroundColor Red
    Write-Host "Usage: .\Install-RemoteSoftware.ps1 -ComputerName <name> -Config <path>" -ForegroundColor Yellow
    Write-Host "Run with -Help for more information" -ForegroundColor Yellow
    Write-Host ""
    exit $Script:ExitCodes.MissingParameter
}

$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) {
    Write-Host ""
    Write-Host "ERROR: This script requires Administrator privileges" -ForegroundColor Red
    Write-Host "Please run PowerShell as Administrator and try again" -ForegroundColor Yellow
    Write-Host ""
    exit $Script:ExitCodes.NotAdmin
}

Write-Host ""
Write-Banner "Remote Software Installer"

Write-Host "Loading configuration..." -ForegroundColor Gray
if (-not (Test-Path -LiteralPath $Config -PathType Leaf)) {
    Write-Host "ERROR: Config file not found: $Config" -ForegroundColor Red
    exit $Script:ExitCodes.ConfigNotFound
}
$loadedConfig = Import-InstallerConfig -ConfigPath $Config
if (-not $loadedConfig) {
    exit $Script:ExitCodes.ConfigInvalid
}
Write-Host "  Loaded: $($loadedConfig.DisplayName)" -ForegroundColor Green
Write-Host ""

# Network paths only work while the current location is a file system one, which it is
# not in, for example, a registry or Configuration Manager drive
Push-Location -LiteralPath $PSScriptRoot
try {
    $exitCode = Start-Deployment -Target $ComputerName -Config $loadedConfig
}
catch {
    Write-Host "ERROR: Unexpected error: $($_.Exception.Message)" -ForegroundColor Red
    $exitCode = $Script:ExitCodes.UnexpectedError
}
finally {
    Pop-Location
}
Write-Host ""
exit $exitCode

#endregion

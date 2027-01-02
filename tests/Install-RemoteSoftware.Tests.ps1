# Tests for Install-RemoteSoftware.ps1. Stand-ins replace the remoting commands and a list of
# paths replaces the share and the target, so nothing is copied or installed. Needs Windows,
# administrator rights and Pester 5:
#   Invoke-Pester tests

BeforeAll {
    $script:Root = Split-Path $PSScriptRoot
    $script:Path = Join-Path $script:Root 'Install-RemoteSoftware.ps1'

    # $T.Files holds the paths that exist, with their sizes
    function global:Test-Path {
        [CmdletBinding()] param([Parameter(Position = 0)]$Path, $LiteralPath, $PathType)
        $item = "$Path$LiteralPath"
        if ($item -like '*.json') { return [IO.File]::Exists($item) }
        if ($Path) { return [bool]($global:T.Files.Keys | Where-Object { $_ -like $Path }) }
        $global:T.Files.ContainsKey($item)
    }
    function global:New-Item {
        [CmdletBinding()] param($Path, $ItemType, [switch]$Force)
        if ($global:T.NoFolder) { Write-Error 'Access denied'; return }
        $global:T.Files[$Path] = 0
    }
    function global:Copy-Item {
        [CmdletBinding()] param($LiteralPath, $Destination, [switch]$Force)
        if ($global:T.NoCopy) { Write-Error 'Disk full'; return }
        $global:T.Files[$Destination] = $global:T.Files[$LiteralPath] - [int]$global:T.Missing
    }
    function global:Get-Item { [CmdletBinding()] param($LiteralPath) @{ Length = $global:T.Files[$LiteralPath] } }
    function global:Remove-Item {
        [CmdletBinding()] param($LiteralPath, [switch]$Force)
        $global:T.Files.Remove($LiteralPath)
        $global:T.Removed += $LiteralPath
    }
    function global:Test-Connection { [CmdletBinding()] param($ComputerName, $Count, [switch]$Quiet) -not $global:T.NoPing }
    function global:Test-WSMan { [CmdletBinding()] param($ComputerName) if ($global:T.NoWinRM) { throw 'Connection refused' } }
    function global:New-PSSession { [CmdletBinding()] param($ComputerName) if ($global:T.NoSession) { throw 'Access is denied' }; 'session' }
    function global:Remove-PSSession { [CmdletBinding()] param($Session) }
    function global:Invoke-Command {
        [CmdletBinding()] param($Session, $ScriptBlock, $ArgumentList)
        if ($global:T.Dropped) { Write-Error 'The connection was lost'; return }
        & $ScriptBlock @ArgumentList
    }
    function global:Start-Process {
        [CmdletBinding()] param($FilePath, $ArgumentList, [switch]$Wait, [switch]$PassThru, $WindowStyle)
        if ($global:T.NoStart) { throw 'Not a valid application' }
        $global:T.Ran = "$FilePath $ArgumentList"
        if (-not $global:T.NoVerify) { $global:T.Files[$global:T.Creates] = 1 }
        [PSCustomObject]@{ ExitCode = $global:T.Code }
    }

    # Runs the script with a config that has the given fields changed, or removed when $null
    function Invoke-Script([hashtable]$Change = @{}) {
        $config = @{
            DisplayName = 'App'; NetworkSharePath = '\\SMB\Shared\'; InstallerFilename = 'app.exe'
            RemoteTempPath = 'C:\Temp'; InstallPath = 'C:\App'; SilentArgs = '/S /D={{InstallPath}}'
            VerifyPath = 'app.txt'; ExitCodes = @{ '5' = 'Disk is full' }
        }
        foreach ($field in $Change.Keys) {
            if ($null -eq $Change[$field]) { $config.Remove($field) } else { $config[$field] = $Change[$field] }
        }
        $file = Join-Path $TestDrive 'config.json'
        [IO.File]::WriteAllText($file, ($config | ConvertTo-Json))
        Invoke-WithFile $file
    }
    function Invoke-WithFile($File, $Computer = 'localhost') {
        $output = & $script:Path -ComputerName $Computer -Config $File *>&1 | Out-String
        [PSCustomObject]@{ ExitCode = $LASTEXITCODE; Output = $output }
    }
    $script:Msi = @{ InstallerFilename = 'app.msi'; SilentArgs = '/qn /norestart' }
}

AfterAll {
    'Test-Path', 'New-Item', 'Copy-Item', 'Get-Item', 'Remove-Item', 'Test-Connection', 'Test-WSMan', 'New-PSSession',
    'Remove-PSSession', 'Invoke-Command', 'Start-Process' | ForEach-Object {
        Microsoft.PowerShell.Management\Remove-Item "function:global:$_" -ErrorAction SilentlyContinue
    }
    Remove-Variable T -Scope Global -ErrorAction SilentlyContinue
}

Describe 'Install-RemoteSoftware' {
    BeforeEach {
        $global:T = @{
            Files = @{ '\\SMB\Shared\app.exe' = 5; '\\SMB\Shared\app.msi' = 5 }
            Creates = 'C:\App\app.txt'; Code = 0; Removed = @(); Ran = ''
        }
    }

    Context 'installing' {
        It 'runs an .exe directly, checks it and cleans up' {
            $r = Invoke-Script
            $r.ExitCode | Should -Be 0
            $r.Output | Should -Match 'Verified:  Yes'
            $global:T.Ran | Should -Be 'C:\Temp\app.exe /S /D=C:\App'
            $global:T.Removed | Should -Contain '\\localhost\C$\Temp\app.exe'
        }
        It 'runs an .msi with msiexec' {
            (Invoke-Script $script:Msi).ExitCode | Should -Be 0
            $global:T.Ran | Should -Be 'msiexec.exe /i "C:\Temp\app.msi" /qn /norestart'
        }
        It 'says so when the verify file is missing' {
            $global:T.NoVerify = $true
            $r = Invoke-Script
            $r.ExitCode | Should -Be 0
            $r.Output | Should -Match 'SUCCESS \(unverified\)'
        }
        It 'handles <Name>' -TestCases @(
            @{ Name = 'a temp folder on another drive'; Change = @{ RemoteTempPath = 'D:\Temp\' }; Ran = 'D:\Temp\app.exe*' }
            @{ Name = 'a $ in the install path'; Change = @{ InstallPath = 'C:\A$1' }; Ran = '*/D=C:\A$1' }
        ) {
            (Invoke-Script $Change).ExitCode | Should -Be 0
            $global:T.Ran | Should -BeLike $Ran
        }
    }

    Context 'installer exit codes' {
        It 'turns <Code> from an .<Type> into <Expected>' -TestCases @(
            @{ Type = 'msi'; Code = 3010; Expected = 0 }
            @{ Type = 'msi'; Code = 1641; Expected = 0 }
            @{ Type = 'msi'; Code = 1603; Expected = 1703 }
            @{ Type = 'exe'; Code = 3010; Expected = 3110 }
            @{ Type = 'exe'; Code = 13; Expected = 113 }
            @{ Type = 'exe'; Code = -100; Expected = -100 }
            @{ Type = 'exe'; Code = [int]::MaxValue; Expected = [int]::MaxValue }
        ) {
            $global:T.Code = $Code
            $change = @{}
            if ($Type -eq 'msi') { $change = $script:Msi }
            (Invoke-Script $change).ExitCode | Should -Be $Expected
        }
        It 'accepts extra codes from SuccessCodes' {
            $global:T.Code = 3010
            (Invoke-Script @{ SuccessCodes = @(3010) }).ExitCode | Should -Be 0
        }
        It 'shows the message from the config' {
            $global:T.Code = 5
            (Invoke-Script).Output | Should -Match 'Disk is full'
        }
    }

    Context 'problems before or during the install' {
        It 'returns <Expected> when <Setting> is set' -TestCases @(
            @{ Setting = 'NoPing'; Expected = 10 }
            @{ Setting = 'NoWinRM'; Expected = 12 }
            @{ Setting = 'NoSession'; Expected = 13 }
            @{ Setting = 'NoFolder'; Expected = 20 }
            @{ Setting = 'NoCopy'; Expected = 22 }
            @{ Setting = 'Missing'; Expected = 23 }
            @{ Setting = 'NoStart'; Expected = 40 }
        ) {
            $global:T[$Setting] = $true
            (Invoke-Script).ExitCode | Should -Be $Expected
            $global:T.Ran | Should -BeNullOrEmpty
        }
        It 'returns 11 when the name is unknown' {
            (Invoke-WithFile (Join-Path $script:Root 'configs/python-exe.json') 'no-such-host.invalid').ExitCode | Should -Be 11
        }
        It 'returns 21 when the installer is not on the share' {
            $global:T.Files = @{}
            (Invoke-Script).ExitCode | Should -Be 21
        }
        It 'returns 41 and keeps the installer when the connection drops' {
            $global:T.Dropped = $true
            $r = Invoke-Script
            $r.ExitCode | Should -Be 41
            $r.Output | Should -Match 'UNKNOWN'
            $global:T.Removed | Should -BeNullOrEmpty
        }
    }

    Context 'configs' {
        It 'returns 30 when the file does not exist' {
            (Invoke-WithFile (Join-Path $TestDrive 'missing.json')).ExitCode | Should -Be 30
        }
        It 'returns 31 for <Name>' -TestCases @(
            @{ Name = 'broken JSON'; Text = '{bad' }
            @{ Name = 'an empty file'; Text = '' }
            @{ Name = 'a list'; Text = '[1,2]' }
        ) {
            $file = Join-Path $TestDrive 'bad.json'
            [IO.File]::WriteAllText($file, $Text)
            (Invoke-WithFile $file).ExitCode | Should -Be 31
        }
        It 'returns 31 and names the field when <_> is missing' -ForEach @(
            'DisplayName', 'NetworkSharePath', 'InstallerFilename', 'RemoteTempPath', 'InstallPath', 'SilentArgs', 'VerifyPath', 'ExitCodes'
        ) {
            $r = Invoke-Script @{ $_ = $null }
            $r.ExitCode | Should -Be 31
            $r.Output | Should -Match $_
        }
        It 'returns 31 for <Field> = <Value>' -TestCases @(
            @{ Field = 'InstallerFilename'; Value = 'app.zip' }
            @{ Field = 'RemoteTempPath'; Value = 'Temp' }
            @{ Field = 'SuccessCodes'; Value = 'reboot' }
        ) {
            (Invoke-Script @{ $Field = $Value }).ExitCode | Should -Be 31
        }
        It 'installs with the included <_>' -ForEach @('python-exe.json', 'anaconda-exe.json') {
            $file = Join-Path $script:Root "configs/$_"
            $config = [IO.File]::ReadAllText($file) | ConvertFrom-Json
            $global:T.Files["\\SMB\Shared\$($config.InstallerFilename)"] = 5
            $global:T.Creates = "$($config.InstallPath)\$($config.VerifyPath)"
            $r = Invoke-WithFile $file
            $r.ExitCode | Should -Be 0
            $r.Output | Should -Match 'Verified:  Yes'
        }
    }
}

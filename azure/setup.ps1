<#
.SYNOPSIS
    Configures a new Windows Server VM for development work.

.DESCRIPTION
    This script installs Git and VS Code with winget. Then it installs VS Code
    extensions. It does not install other programs. It also sets machine and
    user settings.

    With -FoundryEnv, the script also reads the file that "foundry.sh export"
    makes. It sets each value in that file as a user environment variable.

    Run the script after the first RDP sign-in. Use the account that will
    work on the VM. Open PowerShell as administrator.

    Each step checks the current state first. Thus you can run the script
    again without problems.

    vm.sh copies this file to C:\setup\setup.ps1. The file contains ASCII
    characters only. Thus Windows PowerShell 5.1 reads it correctly without a
    byte-order mark.

.EXAMPLE
    C:\setup\setup.ps1 -GitName 'Jane Doe' -GitEmail 'jane@example.com'

.EXAMPLE
    C:\setup\setup.ps1 -Extensions GitHub.copilot-chat

.EXAMPLE
    C:\setup\setup.ps1 -FoundryEnv C:\setup\foundry.env
#>
[CmdletBinding()]
param(
    [string[]] $Packages = @(
        'Git.Git',
        'Microsoft.VisualStudioCode'
    ),
    # GitHub.copilot-chat contains all of Copilot. The older GitHub.copilot
    # extension is deprecated; do not add it.
    [string[]] $Extensions = @(
        'GitHub.copilot-chat',
        'ms-vscode.powershell'
    ),
    [string] $FoundryEnv,
    [string] $GitName,
    [string] $GitEmail,
    [string] $TimeZone = 'India Standard Time',
    [string] $LogPath = 'C:\setup\setup.log'
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# winget exit code: no installer in the manifest matches the requested scope.
$NoApplicableInstaller = -1978335216  # 0x8A150010

function Assert-Elevated {
    $principal = [Security.Principal.WindowsPrincipal] [Security.Principal.WindowsIdentity]::GetCurrent()
    if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        throw 'Run this script from an elevated PowerShell session.'
    }
}

function Update-SessionPath {
    $machine = [Environment]::GetEnvironmentVariable('Path', 'Machine')
    $user = [Environment]::GetEnvironmentVariable('Path', 'User')
    $env:Path = "$machine;$user"
}

function Install-WingetPackage {
    param([Parameter(Mandatory)] [string] $Id)

    winget list --id $Id --exact --source winget --accept-source-agreements --disable-interactivity | Out-Null
    if ($LASTEXITCODE -eq 0) {
        Write-Host "present  $Id"
        return
    }

    $common = @('--id', $Id, '--exact', '--source', 'winget', '--silent',
        '--accept-package-agreements', '--accept-source-agreements', '--disable-interactivity')

    winget install @common --scope machine
    if ($LASTEXITCODE -eq $NoApplicableInstaller) {
        Write-Host "         $Id has no machine-scope installer; installing for the current user"
        winget install @common
    }
    if ($LASTEXITCODE -ne 0) {
        throw "winget install $Id failed with exit code $LASTEXITCODE"
    }
    Write-Host "install  $Id"
}

function Get-CodeCli {
    $code = Get-Command code.cmd -ErrorAction SilentlyContinue
    if ($code) { return $code.Source }
    foreach ($dir in @("$env:ProgramFiles\Microsoft VS Code\bin", "$env:LOCALAPPDATA\Programs\Microsoft VS Code\bin")) {
        $candidate = Join-Path $dir 'code.cmd'
        if (Test-Path $candidate) { return $candidate }
    }
    return $null
}

function Install-VSCodeExtensions {
    $code = Get-CodeCli
    if (-not $code) {
        Write-Host 'skip     VS Code extensions: VS Code is not installed'
        return
    }
    $installed = @(& $code --list-extensions) | ForEach-Object { $_.ToLowerInvariant() }
    foreach ($id in $Extensions) {
        if ($installed -contains $id.ToLowerInvariant()) {
            Write-Host "present  extension $id"
            continue
        }
        & $code --install-extension $id
        if ($LASTEXITCODE -ne 0) {
            throw "code --install-extension $id failed with exit code $LASTEXITCODE"
        }
        Write-Host "install  extension $id"
    }
}

# Reads NAME='value' lines and sets each as a user environment variable.
# Prints the names only, never the values.
function Import-FoundryEnv {
    param([Parameter(Mandatory)] [string] $Path)
    if (-not (Test-Path -LiteralPath $Path)) {
        throw "file not found: $Path"
    }
    foreach ($line in Get-Content -LiteralPath $Path) {
        if ($line -match "^([A-Z][A-Z0-9_]*)='(.*)'$") {
            [Environment]::SetEnvironmentVariable($Matches[1], $Matches[2], 'User')
            Write-Host "set      user variable $($Matches[1])"
        }
    }
    $models = Join-Path (Split-Path -Parent $Path) 'copilot-models.json'
    if (Test-Path -LiteralPath $models) {
        Write-Host "next     In VS Code, run 'Chat: Manage Language Models', select Add Models, then Azure."
        Write-Host "         Paste the contents of $models into chatLanguageModels.json."
        Write-Host '         Paste the value of FOUNDRY_API_KEY when VS Code asks for the key.'
    }
}

function Set-MachineSettings {
    if ((Get-TimeZone).Id -ne $TimeZone) {
        Set-TimeZone -Id $TimeZone
        Write-Host "set      time zone: $TimeZone"
    }

    # Paths longer than 260 characters (deep node_modules, long repo paths).
    New-ItemProperty -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\FileSystem' `
        -Name LongPathsEnabled -Value 1 -PropertyType DWord -Force | Out-Null

    # Server Manager opens at every logon on Windows Server.
    $task = Get-ScheduledTask -TaskName ServerManager -ErrorAction SilentlyContinue
    if ($task -and $task.State -ne 'Disabled') {
        $task | Disable-ScheduledTask | Out-Null
        Write-Host 'set      Server Manager no longer opens at logon'
    }

    # Show file extensions in Explorer for the current user.
    Set-ItemProperty -Path 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced' `
        -Name HideFileExt -Value 0
}

function Set-GitConfig {
    if (-not (Get-Command git -ErrorAction SilentlyContinue)) {
        Write-Host 'skip     git settings: git is not installed'
        return
    }
    git config --global init.defaultBranch main
    # Git Credential Manager keeps one credential per Azure DevOps organisation.
    git config --global credential.https://dev.azure.com.useHttpPath true
    if ($GitName) { git config --global user.name $GitName }
    if ($GitEmail) { git config --global user.email $GitEmail }
    Write-Host 'set      git global settings'
}

Assert-Elevated
New-Item -ItemType Directory -Force -Path (Split-Path -Parent $LogPath) | Out-Null
Start-Transcript -Path $LogPath -Append | Out-Null
try {
    if (-not (Get-Command winget -ErrorAction SilentlyContinue)) {
        throw 'winget not found. Windows Server 2022 needs App Installer installed first.'
    }
    foreach ($id in $Packages) {
        Install-WingetPackage -Id $id
    }
    Update-SessionPath
    Install-VSCodeExtensions
    Set-MachineSettings
    Set-GitConfig
    if ($FoundryEnv) {
        Import-FoundryEnv -Path $FoundryEnv
    }
    Write-Host 'done. Sign out and sign in again. Then the PATH, variable and Explorer changes apply everywhere.'
}
finally {
    Stop-Transcript | Out-Null
}

<#
.SYNOPSIS
    Sets up a new Windows Server VM for development work.

.DESCRIPTION
    sandbox.sh copies this script and C:\setup\setup-config.json to the VM. It
    also registers the task "sandbox-setup", which runs this script when
    ADMIN_USER signs in. The task runs as that user, with administrator rights.

    The script does these steps:
    1. It installs the winget packages in the configuration.
    2. It installs the VS Code extensions in the configuration.
    3. It sets the time zone, long paths, Server Manager and Explorer. It
       installs the Nerd Font, sets it as the VS Code terminal font, and adds
       Starship to the PowerShell profile.
    4. It sets the git identity and stores the git token.
    5. It clones the repositories to Desktop\Projects.
    6. It runs the setup hook, if the configuration has one.

    Each step checks the current state first. Thus you can run the script
    again without problems. After a successful run, the script removes the git
    token from the configuration file and removes the task.

    With -FoundryEnv, the script does only one thing: it reads the file that
    "foundry.sh push-to-sandbox" copies, and sets each value as a user
    environment variable.

    The file contains ASCII characters only. Thus Windows PowerShell 5.1 reads
    it correctly without a byte-order mark.

.EXAMPLE
    C:\setup\setup-windows.ps1

.EXAMPLE
    C:\setup\setup-windows.ps1 -FoundryEnv C:\setup\foundry-connection.env
#>
[CmdletBinding()]
param(
    [string] $ConfigPath = 'C:\setup\setup-config.json',
    [string] $FoundryEnv,
    [switch] $FromTask,
    [string] $LogPath = 'C:\setup\setup.log'
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# winget exit code: no installer in the manifest matches the requested scope.
$NoApplicableInstaller = -1978335216  # 0x8A150010
$TaskName = 'sandbox-setup'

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

function Get-ConfigValue {
    param($Config, [string] $Name, $Default)
    if ($Config -and ($Config.PSObject.Properties.Name -contains $Name) -and $null -ne $Config.$Name) {
        return $Config.$Name
    }
    return $Default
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
    param([string[]] $Extensions)
    if (-not $Extensions) { return }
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

function Set-MachineSettings {
    param([string] $TimeZone)
    if ($TimeZone -and (Get-TimeZone).Id -ne $TimeZone) {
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

# Sets the git identity. If a token is set, stores it for each host in the
# repository list, through the configured credential helper (Git Credential
# Manager on Git for Windows).
# Installs Nerd Font $Name (for example FiraCode) for all users, from the
# latest Nerd Fonts release.
function Install-NerdFont {
    param([string] $Name)
    if (-not $Name) { return }
    $fonts = Join-Path $env:windir 'Fonts'
    if (Get-ChildItem -Path $fonts -Filter "$($Name)NerdFont-*.ttf" -ErrorAction SilentlyContinue) {
        Write-Host "present  $Name Nerd Font"
        return
    }
    $work = Join-Path $env:TEMP "nerd-font-$Name"
    $zip = "$work.zip"
    Invoke-WebRequest -UseBasicParsing -OutFile $zip `
        -Uri "https://github.com/ryanoasis/nerd-fonts/releases/latest/download/$Name.zip"
    Expand-Archive -Path $zip -DestinationPath $work -Force
    $key = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Fonts'
    foreach ($file in Get-ChildItem -Path $work -Filter '*.ttf') {
        $dest = Join-Path $fonts $file.Name
        if (-not (Test-Path -LiteralPath $dest)) {
            Copy-Item -LiteralPath $file.FullName -Destination $dest
        }
        New-ItemProperty -Path $key -Name "$($file.BaseName) (TrueType)" -Value $file.Name `
            -PropertyType String -Force | Out-Null
    }
    Remove-Item -LiteralPath $zip, $work -Recurse -Force -ErrorAction SilentlyContinue
    Write-Host "install  $Name Nerd Font"
}

# Sets the VS Code terminal font to the Nerd Font, so that Starship symbols
# show. Changes nothing if settings.json exists and cannot be read as JSON.
function Set-VSCodeTerminalFont {
    param([string] $Name)
    if (-not $Name) { return }
    $family = "$Name Nerd Font"
    $dir = Join-Path $env:APPDATA 'Code\User'
    $path = Join-Path $dir 'settings.json'
    New-Item -ItemType Directory -Force -Path $dir | Out-Null
    $settings = [pscustomobject] @{}
    if (Test-Path -LiteralPath $path) {
        try {
            $settings = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json
        }
        catch {
            Write-Host "skip     VS Code terminal font: $path is not plain JSON"
            return
        }
    }
    $settings | Add-Member -NotePropertyName 'terminal.integrated.fontFamily' -NotePropertyValue $family -Force
    $settings | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $path -Encoding UTF8
    Write-Host "set      VS Code terminal font: $family"
}

# Adds the Starship line to the Windows PowerShell profile of the current user.
# With $Preset, writes that Starship preset to ~\.config\starship.toml, unless
# the file exists.
function Add-StarshipToProfile {
    param([string] $Preset)
    if (-not (Get-Command starship -ErrorAction SilentlyContinue)) {
        Write-Host 'skip     Starship: starship is not installed'
        return
    }
    $config = Join-Path $HOME '.config\starship.toml'
    if ($Preset -and -not (Test-Path -LiteralPath $config)) {
        New-Item -ItemType Directory -Force -Path (Split-Path -Parent $config) | Out-Null
        starship preset $Preset -o $config
        if ($LASTEXITCODE -eq 0) {
            Write-Host "set      Starship preset $Preset"
        }
        else {
            Write-Host "FAILED   starship preset $Preset (exit code $LASTEXITCODE); default symbols stay"
        }
    }
    $line = 'Invoke-Expression (&starship init powershell)'
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $PROFILE) | Out-Null
    if ((Test-Path -LiteralPath $PROFILE) -and (Select-String -LiteralPath $PROFILE -SimpleMatch $line -Quiet)) {
        Write-Host 'present  Starship in the PowerShell profile'
        return
    }
    Add-Content -LiteralPath $PROFILE -Value $line
    Write-Host 'set      Starship in the PowerShell profile'
}

function Set-GitConfig {
    param($Config, [string[]] $Repos)
    if (-not (Get-Command git -ErrorAction SilentlyContinue)) {
        Write-Host 'skip     git settings: git is not installed'
        return
    }
    git config --global init.defaultBranch main
    $name = Get-ConfigValue $Config 'gitName' ''
    $email = Get-ConfigValue $Config 'gitEmail' ''
    if ($name) { git config --global user.name $name }
    if ($email) { git config --global user.email $email }
    Write-Host 'set      git identity'

    $token = Get-ConfigValue $Config 'gitToken' ''
    if (-not $token) { return }
    $user = Get-ConfigValue $Config 'gitUsername' ''
    if (-not $user) { $user = 'git' }
    if (-not (git config --get credential.helper)) {
        git config --global credential.helper manager
    }
    $hosts = @($Repos | ForEach-Object { ([Uri] $_).Host } | Sort-Object -Unique)
    foreach ($h in $hosts) {
        "protocol=https`nhost=$h`nusername=$user`npassword=$token`n" | git credential approve
        Write-Host "set      git credential for $h"
    }
}

# Clones each repository to Desktop\Projects. Returns the number of failures.
function Copy-Repositories {
    param([string[]] $Repos, [string] $Root)
    New-Item -ItemType Directory -Force -Path $Root | Out-Null
    $failed = 0
    foreach ($url in $Repos) {
        $name = [IO.Path]::GetFileNameWithoutExtension(([Uri] $url).AbsolutePath.TrimEnd('/'))
        $dest = Join-Path $Root $name
        if (Test-Path -LiteralPath $dest) {
            Write-Host "present  $dest"
            continue
        }
        # Out-Host keeps git output out of the return value. Do not add 2>&1:
        # Windows PowerShell 5.1 turns redirected stderr into terminating errors.
        git clone $url $dest | Out-Host
        if ($LASTEXITCODE -ne 0) {
            Write-Host "FAILED   git clone $url"
            $failed++
        }
        else {
            Write-Host "clone    $url"
        }
    }
    return $failed
}

# Reads NAME='value' lines and sets each as a user environment variable.
# Shows the names only, never the values.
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

# Removes the git token from the configuration file after it is stored.
function Remove-TokenFromConfig {
    param($Config)
    if (-not (Test-Path -LiteralPath $ConfigPath)) { return }
    if (-not (Get-ConfigValue $Config 'gitToken' '')) { return }
    $Config.gitToken = ''
    $Config | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $ConfigPath -Encoding ASCII
    Write-Host 'set      git token removed from the configuration file'
}

Assert-Elevated
New-Item -ItemType Directory -Force -Path (Split-Path -Parent $LogPath) | Out-Null
Start-Transcript -Path $LogPath -Append | Out-Null
$ok = $false
try {
    if ($FoundryEnv) {
        Import-FoundryEnv -Path $FoundryEnv
        $ok = $true
        return
    }

    $config = $null
    if (Test-Path -LiteralPath $ConfigPath) {
        $config = Get-Content -LiteralPath $ConfigPath -Raw | ConvertFrom-Json
    }
    $packages = @(Get-ConfigValue $config 'packages' @('Git.Git', 'Microsoft.VisualStudioCode'))
    # GitHub.copilot-chat contains all of Copilot. The older GitHub.copilot
    # extension is deprecated; do not add it.
    $extensions = @(Get-ConfigValue $config 'extensions' @('GitHub.copilot-chat'))
    $repos = @(Get-ConfigValue $config 'repos' @())
    $hook = Get-ConfigValue $config 'hook' ''
    $projects = Join-Path ([Environment]::GetFolderPath('Desktop')) 'Projects'

    if (-not (Get-Command winget -ErrorAction SilentlyContinue)) {
        throw 'winget not found. Windows Server 2022 needs App Installer installed first.'
    }
    foreach ($id in $packages) {
        Install-WingetPackage -Id $id
    }
    Update-SessionPath
    Install-VSCodeExtensions -Extensions $extensions
    Set-MachineSettings -TimeZone (Get-ConfigValue $config 'timeZone' '')
    $nerdFont = Get-ConfigValue $config 'nerdFont' 'FiraCode'
    Install-NerdFont -Name $nerdFont
    Set-VSCodeTerminalFont -Name $nerdFont
    if (Get-ConfigValue $config 'starship' $true) {
        Add-StarshipToProfile -Preset (Get-ConfigValue $config 'starshipPreset' '')
    }
    Set-GitConfig -Config $config -Repos $repos

    $failed = 0
    if ($repos.Count -gt 0) {
        $failed = Copy-Repositories -Repos $repos -Root $projects
    }
    if ($hook) {
        $hookPath = Join-Path $projects $hook
        if (Test-Path -LiteralPath $hookPath) {
            Write-Host "run      setup hook $hookPath"
            & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $hookPath
            if ($LASTEXITCODE -ne 0) {
                Write-Host "FAILED   setup hook exit code $LASTEXITCODE"
                $failed++
            }
        }
        else {
            Write-Host "FAILED   setup hook not found: $hookPath"
            $failed++
        }
    }
    if ($failed -gt 0) {
        throw "$failed step(s) failed; see the lines marked FAILED"
    }

    Remove-TokenFromConfig -Config $config
    if (Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue) {
        Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false
        Write-Host "set      task $TaskName removed"
    }
    $ok = $true
    Write-Host 'done. Sign out and sign in again. Then the PATH and Explorer changes apply everywhere.'
}
catch {
    Write-Host "ERROR    $_"
    Write-Host "         The task $TaskName stays registered and runs again at the next sign-in."
}
finally {
    Stop-Transcript | Out-Null
    if ($FromTask) {
        Read-Host 'Press Enter to close this window' | Out-Null
    }
}
if (-not $ok) { exit 1 }

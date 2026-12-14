<#
.SYNOPSIS
  Sets up a Windows machine to match the Linux/macOS Ansible setup.

.DESCRIPTION
  Installs apps with winget, removes preinstalled apps, turns on dark mode,
  installs Claude Code and mise (+ uv), and sets up git and an SSH key. Safe
  to re-run: anything already installed or already removed is skipped.

  With -WithWsl, your terminal setup lives in Fedora on WSL instead: the
  script installs the distro and runs this repo's bootstrap.sh inside it (the
  same per-user setup as on Linux and macOS). Windows then keeps only Git and
  gh of the command-line tools, and skips mise and Claude Code.

  Run from a normal (non-admin) PowerShell window:
    powershell -ExecutionPolicy Bypass -File windows\bootstrap.ps1
  winget asks for elevation per app when it needs it.

.PARAMETER WithWsl
  Install WSL with Fedora and set it up with bootstrap.sh (zsh, vim, mise,
  Claude Code, git, gh and the CLI tools), leaving those off Windows. The
  first time, WSL may need a reboot and asks you to create a Linux user; re-run
  the script afterwards to finish.

.PARAMETER GitUserName
  Optional git user.name.

.PARAMETER GitUserEmail
  Optional git user.email.

.PARAMETER CheckOnly
  Only check that every winget package ID exists; installs nothing.
#>
[CmdletBinding()]
param(
    [switch]$WithWsl,
    [string]$GitUserName = '',
    [string]$GitUserEmail = '',
    [switch]$CheckOnly
)

$ErrorActionPreference = 'Stop'

# Keep these in step with vars/apps.yml.
$WingetPackages = @(
    # Apps
    'Google.Chrome'
    'Spotify.Spotify'
    'VideoLAN.VLC'
    'Valve.Steam'
    'Discord.Discord'
    'Microsoft.VisualStudioCode'
    'JetBrains.Toolbox'            # install IntelliJ from Toolbox with one click
    'RedHat.Podman'
    'Tailscale.Tailscale'
    'TigerVNC.TigerVNC'            # VNC client for wayvnc on a Sway machine
    'Anthropic.Claude'
    'Google.GoogleDrive'
    'Microsoft.WindowsTerminal'    # Ghostty has no Windows build yet
    # CLI tools (all but Git and gh are left to WSL with -WithWsl; see $WslHandles)
    'Git.Git'
    'GitHub.cli'
    'vim.vim'
    'junegunn.fzf'
    'sharkdp.bat'
    'aristocratos.btop4win'
    'eza-community.eza'
    'dandavison.delta'
    'jdx.mise'
    'DEVCOM.JetBrainsMonoNerdFont'
)

# Preinstalled Store apps to remove, matching what's removed on Fedora/macOS.
$AppxRemove = @(
    'Clipchamp.Clipchamp'
    'Microsoft.BingNews'
    'Microsoft.BingWeather'               # GNOME Weather
    'Microsoft.WindowsMaps'               # GNOME Maps
    'Microsoft.People'                    # GNOME Contacts
    'Microsoft.GetHelp'                   # Help
    'Microsoft.Getstarted'                # Tips, like GNOME Tour
    'Microsoft.ZuneMusic'                 # Media Player (VLC instead)
    'Microsoft.ZuneVideo'                 # Movies & TV
    'Microsoft.MicrosoftOfficeHub'        # Office/Microsoft 365 launcher
    'Microsoft.MicrosoftSolitaireCollection'
    'Microsoft.WindowsFeedbackHub'
    'Microsoft.PowerAutomateDesktop'
    'Microsoft.Todos'
)

# With -WithWsl these are set up inside Fedora instead of on Windows.
$WslHandles = @(
    'vim.vim'
    'junegunn.fzf'
    'sharkdp.bat'
    'aristocratos.btop4win'
    'eza-community.eza'
    'dandavison.delta'
    'jdx.mise'
)

$MiseGlobalTools = @('uv')
$WslDistro = 'FedoraLinux-42'   # keep in step with the image in tests/wsl-test.sh
$RepoRoot = Split-Path -Parent $PSScriptRoot

function Write-Step([string]$Message) { Write-Host "==> $Message" -ForegroundColor Cyan }
function Write-Skip([string]$Message) { Write-Host "    $Message" -ForegroundColor DarkGray }
function Write-Warn([string]$Message) { Write-Host "    $Message" -ForegroundColor Yellow }

function Test-WingetInstalled([string]$Id) {
    winget list --id $Id --exact --accept-source-agreements --disable-interactivity *> $null
    return $LASTEXITCODE -eq 0
}

# PATH as freshly installed apps left it, so this session can use them.
function Get-FreshPath {
    $machine = [Environment]::GetEnvironmentVariable('Path', 'Machine')
    $user = [Environment]::GetEnvironmentVariable('Path', 'User')
    return "$machine;$user;$env:USERPROFILE\.local\bin"
}

if (-not (Get-Command winget -ErrorAction SilentlyContinue)) {
    throw 'winget not found. Install "App Installer" from the Microsoft Store and re-run.'
}

if ($CheckOnly) {
    Write-Step 'Checking winget package IDs'
    $missing = @()
    foreach ($id in $WingetPackages) {
        $out = winget show --id $id --exact --accept-source-agreements --disable-interactivity 2>&1
        if ($LASTEXITCODE -eq 0) { Write-Skip "ok      $id" } else {
            Write-Warn "missing $id (winget exit code $LASTEXITCODE)"
            $out | Select-Object -Last 5 | ForEach-Object { Write-Warn "        $_" }
            # Show close matches so the right ID is easy to find.
            winget search ($id -split '\.')[-1] --accept-source-agreements --disable-interactivity 2>&1 |
                Select-Object -Last 8 | ForEach-Object { Write-Warn "        $_" }
            $missing += $id
        }
    }
    if ($missing.Count -gt 0) { throw "Unknown winget IDs: $($missing -join ', ')" }
    return
}

if ($WithWsl) {
    # Left to WSL. Copies installed by an earlier run stay; remove them with
    # winget uninstall if you like.
    $WingetPackages = $WingetPackages | Where-Object { $WslHandles -notcontains $_ }
}

# --- Apps -------------------------------------------------------------------
Write-Step 'Installing apps with winget'
$failed = @()
foreach ($id in $WingetPackages) {
    if (Test-WingetInstalled $id) { Write-Skip "already installed: $id"; continue }
    Write-Host "    installing $id"
    winget install --id $id --exact --silent --accept-package-agreements --accept-source-agreements --disable-interactivity
    if ($LASTEXITCODE -ne 0) { Write-Warn "failed: $id (exit $LASTEXITCODE)"; $failed += $id }
}
$env:Path = Get-FreshPath

# --- Removals ----------------------------------------------------------------
Write-Step 'Removing preinstalled apps'
foreach ($name in $AppxRemove) {
    $pkgs = Get-AppxPackage -Name $name
    if (-not $pkgs) { Write-Skip "not installed: $name"; continue }
    foreach ($pkg in $pkgs) {
        Write-Host "    removing $($pkg.Name)"
        try { $pkg | Remove-AppxPackage } catch { Write-Warn "couldn't remove $name`: $_" }
    }
}

# --- Dark mode ---------------------------------------------------------------
Write-Step 'Turning on dark mode'
$personalize = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize'
foreach ($value in 'AppsUseLightTheme', 'SystemUsesLightTheme') {
    if ((Get-ItemProperty -Path $personalize -Name $value -ErrorAction SilentlyContinue).$value -ne 0) {
        Set-ItemProperty -Path $personalize -Name $value -Value 0 -Type DWord
        Write-Host "    set $value = 0"
    } else { Write-Skip "$value already 0" }
}

# --- Claude Code -------------------------------------------------------------
Write-Step 'Installing Claude Code'
if ($WithWsl) {
    Write-Skip 'left to WSL'
} elseif (Test-Path "$env:USERPROFILE\.local\bin\claude.exe") {
    Write-Skip 'already installed'
} else {
    $installer = Join-Path $env:TEMP 'claude-install.ps1'
    Invoke-WebRequest -Uri https://claude.ai/install.ps1 -OutFile $installer -UseBasicParsing
    & powershell -NoProfile -ExecutionPolicy Bypass -File $installer
    Remove-Item $installer -ErrorAction SilentlyContinue
    $env:Path = Get-FreshPath
}

# --- mise + uv -----------------------------------------------------------------
Write-Step 'Installing global tools with mise'
if ($WithWsl) {
    Write-Skip 'left to WSL'
} elseif (Get-Command mise -ErrorAction SilentlyContinue) {
    foreach ($tool in $MiseGlobalTools) {
        mise which $tool *> $null
        if ($LASTEXITCODE -eq 0) { Write-Skip "already installed: $tool"; continue }
        mise use -g "$tool@latest"
    }
    $uvVenvAuto = mise settings get python.uv_venv_auto 2>$null
    if ($uvVenvAuto -ne 'true') {
        mise settings set python.uv_venv_auto true
    }
} else {
    Write-Warn 'mise not on PATH yet; open a new terminal and re-run to install uv.'
}

# --- Git and SSH ---------------------------------------------------------------
Write-Step 'Configuring git'
# First run: ask for name/email unless given or already set.
$interactive = [Environment]::UserInteractive -and -not [Console]::IsInputRedirected -and -not $env:CI
if ($interactive -and (Get-Command git -ErrorAction SilentlyContinue)) {
    if (-not $GitUserName -and -not (git config --global user.name)) {
        $GitUserName = Read-Host '    Name for git commits (Enter to skip)'
    }
    if (-not $GitUserEmail -and -not (git config --global user.email)) {
        $GitUserEmail = Read-Host '    Email for git commits (Enter to skip)'
    }
}
if (Get-Command git -ErrorAction SilentlyContinue) {
    $gitConfig = [ordered]@{
        'init.defaultBranch'                        = 'main'
        'pull.rebase'                               = 'true'
        'push.autoSetupRemote'                      = 'true'
        'fetch.prune'                               = 'true'
        'merge.conflictstyle'                       = 'zdiff3'
        'core.autocrlf'                             = 'input'
        'credential.https://github.com.helper'      = '!gh auth git-credential'
        'credential.https://gist.github.com.helper' = '!gh auth git-credential'
    }
    if (Get-Command delta -ErrorAction SilentlyContinue) {
        $gitConfig['core.pager'] = 'delta'
        $gitConfig['interactive.diffFilter'] = 'delta --color-only'
        $gitConfig['delta.navigate'] = 'true'
        $gitConfig['delta.line-numbers'] = 'true'
        $gitConfig['delta.dark'] = 'true'
    } elseif ((git config --global --get core.pager) -eq 'delta') {
        # delta isn't installed (left to WSL), so plain git diffs.
        git config --global --unset core.pager
        git config --global --unset interactive.diffFilter
        Write-Host '    unset core.pager (delta not installed)'
    }
    if ($GitUserName) { $gitConfig['user.name'] = $GitUserName }
    if ($GitUserEmail) { $gitConfig['user.email'] = $GitUserEmail }
    foreach ($key in $gitConfig.Keys) {
        if ((git config --global --get $key) -ne $gitConfig[$key]) {
            git config --global --replace-all $key $gitConfig[$key]
            Write-Host "    set $key"
        }
    }
}

$sshKey = "$env:USERPROFILE\.ssh\id_ed25519"
if (Test-Path $sshKey) {
    Write-Skip 'SSH key already exists'
} else {
    New-Item -ItemType Directory -Force -Path "$env:USERPROFILE\.ssh" | Out-Null
    # A string ArgumentList is passed as-is, so -N "" (no passphrase) survives
    # both Windows PowerShell and PowerShell 7 argument quoting.
    Start-Process ssh-keygen -NoNewWindow -Wait -ArgumentList "-q -t ed25519 -N `"`" -C $env:USERNAME@$env:COMPUTERNAME -f `"$sshKey`""
    Write-Host "    created $sshKey.pub (add it to GitHub with: gh ssh-key add $sshKey.pub)"
}

# --- WSL ---------------------------------------------------------------------
function Get-WslDistro {
    return ((wsl --list --quiet 2>$null) -replace "`0", '') -contains $WslDistro
}

$wslReady = $false
if ($WithWsl) {
    Write-Step "Installing WSL with $WslDistro"
    if (Get-WslDistro) {
        Write-Skip 'already installed'
    } else {
        # Creates your Linux user in this window once the distro is installed.
        wsl --install -d $WslDistro
    }
    if (-not (Get-WslDistro)) {
        Write-Warn 'WSL needs a reboot to finish installing. Reboot, then re-run this script.'
    } elseif ("$(wsl -d $WslDistro -e id -u)".Trim() -eq '0') {
        Write-Warn 'Fedora has no user of its own yet. Open Fedora from the Start menu to create one, then re-run.'
    } else {
        $wslReady = $true
    }
}

# Run bootstrap.sh inside Fedora, from a clone of this checkout in ~/machine-setup
# (cloned from here the first time, then pulled from here on each run). It asks
# for your Linux password for sudo, then signs you in to GitHub with gh there too.
if ($wslReady) {
    Write-Step "Setting up $WslDistro with bootstrap.sh"
    $env:MACHINE_SETUP_SRC = $RepoRoot
    $env:MACHINE_SETUP_ORIGIN = git -C $RepoRoot remote get-url origin 2>$null
    $env:MACHINE_SETUP_GIT_NAME = if ($GitUserName) { $GitUserName } else { git config --global --get user.name }
    $env:MACHINE_SETUP_GIT_EMAIL = if ($GitUserEmail) { $GitUserEmail } else { git config --global --get user.email }
    # Pass these into WSL (/p turns the Windows path into a Linux one).
    $env:WSLENV = 'MACHINE_SETUP_SRC/p:MACHINE_SETUP_ORIGIN:MACHINE_SETUP_GIT_NAME:MACHINE_SETUP_GIT_EMAIL'
    $wslScript = @'
set -e
command -v git >/dev/null 2>&1 || sudo dnf install -y git
dest="$HOME/machine-setup"
if [ ! -d "$dest/.git" ]; then
  git -c safe.directory='*' clone "$MACHINE_SETUP_SRC" "$dest"
  if [ -n "$MACHINE_SETUP_ORIGIN" ]; then git -C "$dest" remote set-url origin "$MACHINE_SETUP_ORIGIN"; fi
else
  if ! git -c safe.directory='*' -C "$dest" pull --ff-only "$MACHINE_SETUP_SRC" HEAD; then
    echo "    Couldn't update $dest from the Windows checkout; using it as it is."
  fi
fi
exec "$dest/bootstrap.sh" --profile wsl
'@
    # Sent as base64 so no quotes need to survive Windows argument quoting.
    $b64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes(($wslScript -replace "`r", '')))
    wsl -d $WslDistro --cd '~' -e sh -c "echo $b64 | base64 -d > /tmp/machine-setup-wsl.sh && exec bash /tmp/machine-setup-wsl.sh"
    if ($LASTEXITCODE -ne 0) { Write-Warn "bootstrap.sh in WSL failed (exit $LASTEXITCODE); re-run to retry." }
}

# --- GitHub sign-in ------------------------------------------------------------
# gh offers to upload ~/.ssh/id_ed25519.pub during login.
if ($interactive -and (Get-Command gh -ErrorAction SilentlyContinue)) {
    gh auth status *> $null
    if ($LASTEXITCODE -ne 0) {
        Write-Step 'Signing in to GitHub (choose SSH, and say yes to uploading your key)'
        gh auth login --hostname github.com --git-protocol ssh --web
    }
}

# --- Summary -----------------------------------------------------------------
Write-Step 'Done'
if ($failed.Count -gt 0) {
    Write-Warn "These apps failed to install; re-run to retry: $($failed -join ', ')"
}
Write-Host @'
What's left to do by hand:
  - Open a new terminal so PATH changes take effect.
  - Sign in to Chrome, Spotify, Google Drive and the Claude app.
  - Open JetBrains Toolbox and click Install next to IntelliJ IDEA.
  - Open Tailscale from the Start menu and sign in.
'@
if ($WithWsl) {
    Write-Host @'
  - Your shell and CLI tools are in Fedora: pick Fedora in Windows Terminal
    (or run `wsl`), and run `claude` there once to sign in to Claude Code.
  - In VS Code, install the WSL extension and run `code .` from Fedora to
    work on files there.
'@
} else {
    Write-Host '  - Run `claude` once in a terminal to sign in to Claude Code.'
}
if ($failed.Count -gt 0) { exit 1 }

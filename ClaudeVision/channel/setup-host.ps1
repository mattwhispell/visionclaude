# Sets up this Windows computer as a VisionClaude host (a computer the iPhone app can talk to).
#
#   powershell -ExecutionPolicy Bypass -File ClaudeVision\channel\setup-host.ps1
#
# It:
#   1. checks for Bun and Claude Code (offers to install them with their official installers);
#   2. runs `bun install` for the channel server;
#   3. creates a session folder with .mcp.json, a start script and (optionally) a desktop shortcut;
#   4. prints this computer's Tailscale name/IP, the port and where the channel token lives;
#   5. optionally installs the activity hook (lets the app route questions to the right computer);
#   6. optionally shows an add-host link / QR code to add this computer in the app.
#
# The token never leaves this computer: the link and QR code are only shown on this screen.
# Safe to run again; it only fills in what's missing.

param(
    [string]$Name,                 # what you'll call this computer by voice ("Laptop", "PC")
    [string]$SessionDir,           # default: <folder containing the repo>\visionclaude-session
    [int]$Port = 18790,
    [switch]$Yes,                  # answer yes to every question
    [switch]$InstallHook,          # install the activity hook without asking
    [switch]$NoShortcut            # don't offer the desktop shortcut
)

$ErrorActionPreference = 'Stop'
$channelDir = $PSScriptRoot
$repoDir    = (Resolve-Path (Join-Path $channelDir '..\..')).Path
if (-not $SessionDir) { $SessionDir = Join-Path (Split-Path $repoDir -Parent) 'visionclaude-session' }
$stateDir   = Join-Path $env:USERPROFILE '.claude\channels\visionclaude'
$tokenFile  = Join-Path $stateDir '.channel-token'

function Write-Step([string]$text) { Write-Host ''; Write-Host "== $text" -ForegroundColor Cyan }
function Write-Ok([string]$text)   { Write-Host "   $text" -ForegroundColor Green }
function Write-Warn([string]$text) { Write-Host "   $text" -ForegroundColor Yellow }
function Confirm-Step([string]$question, [bool]$default = $true) {
    if ($Yes) { return $true }
    $hint = '[y/N]'
    if ($default) { $hint = '[Y/n]' }
    $answer = Read-Host "   $question $hint"
    if ([string]::IsNullOrWhiteSpace($answer)) { return $default }
    return $answer.Trim().ToLower().StartsWith('y')
}

Write-Host 'VisionClaude host setup' -ForegroundColor Cyan
Write-Host "Repo:    $repoDir"
Write-Host "Session: $SessionDir"

# ── 1. Bun ────────────────────────────────────────────────────────────────
Write-Step 'Bun (runs the channel server)'
$bun = Join-Path $env:USERPROFILE '.bun\bin\bun.exe'
if (-not (Test-Path $bun)) {
    $found = Get-Command bun -ErrorAction SilentlyContinue
    if ($found) { $bun = $found.Source }
}
if (-not (Test-Path $bun)) {
    if (Confirm-Step 'Bun is not installed. Install it now with the official installer (bun.sh)?') {
        powershell -NoProfile -ExecutionPolicy Bypass -Command 'irm bun.sh/install.ps1 | iex'
        $bun = Join-Path $env:USERPROFILE '.bun\bin\bun.exe'
    }
}
if (-not (Test-Path $bun)) { Write-Warn 'Bun is required. Install it from https://bun.sh and run this again.'; exit 1 }
Write-Ok "Bun $(& $bun --version) at $bun"

# ── 2. Server dependencies ────────────────────────────────────────────────
Write-Step 'Channel server dependencies'
Push-Location $channelDir
try { & $bun install | Select-Object -Last 1 | ForEach-Object { Write-Ok $_ } } finally { Pop-Location }

# ── 3. Claude Code ────────────────────────────────────────────────────────
Write-Step 'Claude Code (the command-line tool; the desktop app alone is not enough)'
$claude = Join-Path $env:USERPROFILE '.local\bin\claude.exe'
if (-not (Test-Path $claude)) {
    $found = Get-Command claude -ErrorAction SilentlyContinue
    if ($found) { $claude = $found.Source }
}
if (-not (Test-Path $claude)) {
    if (Confirm-Step 'Claude Code is not installed. Install it now with the official installer (claude.ai/install.ps1)?') {
        powershell -NoProfile -ExecutionPolicy Bypass -Command 'irm https://claude.ai/install.ps1 | iex'
        $claude = Join-Path $env:USERPROFILE '.local\bin\claude.exe'
        $userPath = [Environment]::GetEnvironmentVariable('Path', 'User')
        $binDir = Split-Path $claude
        if ($userPath -notlike "*$binDir*") {
            [Environment]::SetEnvironmentVariable('Path', ($userPath.TrimEnd(';') + ';' + $binDir), 'User')
            Write-Ok "Added $binDir to your PATH (new windows only)"
        }
    }
}
if (Test-Path $claude) { Write-Ok "Claude Code at $claude" } else { Write-Warn 'Claude Code is required to run the channel. See https://claude.com/claude-code' }
if ($env:ANTHROPIC_API_KEY -or [Environment]::GetEnvironmentVariable('ANTHROPIC_API_KEY', 'User')) {
    Write-Warn 'ANTHROPIC_API_KEY is set: Claude Code will bill API credits instead of your claude.ai plan.'
}

# ── 4. Session folder ─────────────────────────────────────────────────────
Write-Step 'Session folder'
New-Item -ItemType Directory -Force $SessionDir | Out-Null
$serverPath = (Join-Path $channelDir 'server.ts').Replace('\', '/')
$mcp = [ordered]@{ mcpServers = [ordered]@{ visionclaude = [ordered]@{ command = $bun.Replace('\', '/'); args = @($serverPath) } } }
if ($Port -ne 18790) { $mcp.mcpServers.visionclaude.env = @{ VISIONCLAUDE_PORT = "$Port" } }
$mcpJson = $mcp | ConvertTo-Json -Depth 6
$mcpFile = Join-Path $SessionDir '.mcp.json'
if ((Test-Path $mcpFile) -and ((Get-Content $mcpFile -Raw).Trim() -ne $mcpJson.Trim())) {
    Copy-Item $mcpFile "$mcpFile.bak" -Force
    Write-Warn "Replaced an existing .mcp.json (old copy: .mcp.json.bak)"
}
[IO.File]::WriteAllText($mcpFile, $mcpJson + "`n")
Write-Ok "Wrote $mcpFile"

# Start script: Tailscale check, frees the port from a leftover server, starts Claude.
$startScript = Join-Path $SessionDir 'start-visionclaude.ps1'
$start = @"
# Starts the VisionClaude channel (made by setup-host.ps1). Keep this window open while you use the app.
`$ErrorActionPreference = 'Continue'
`$Host.UI.RawUI.WindowTitle = 'VisionClaude channel'
`$claude = '$claude'
`$tailscale = 'C:\Program Files\Tailscale\tailscale.exe'
`$port = $Port
Write-Host '== VisionClaude ==' -ForegroundColor Cyan
if (Test-Path `$tailscale) {
    `$svc = Get-Service -Name Tailscale -ErrorAction SilentlyContinue
    if (`$svc -and `$svc.Status -ne 'Running') { try { Start-Service Tailscale -ErrorAction Stop; Start-Sleep 3 } catch { Write-Host "Couldn't start Tailscale: `$_" -ForegroundColor Yellow } }
    `$ip = (& `$tailscale ip -4 2>`$null | Select-Object -First 1)
    if (`$ip) { Write-Host "Tailscale IP: `$ip   Port: `$port" -ForegroundColor Green } else { Write-Host 'Tailscale is not connected; the phone only works on the same Wi-Fi.' -ForegroundColor Yellow }
}
foreach (`$l in (Get-NetTCPConnection -LocalPort `$port -State Listen -ErrorAction SilentlyContinue)) {
    `$p = Get-Process -Id `$l.OwningProcess -ErrorAction SilentlyContinue
    if (`$p -and `$p.ProcessName -eq 'bun') { Write-Host "Stopping leftover channel server (PID `$(`$p.Id))"; Stop-Process -Id `$p.Id -Force; Start-Sleep 1 }
    elseif (`$p) { Write-Host "Port `$port is used by `$(`$p.ProcessName); the channel may fail to start." -ForegroundColor Yellow }
}
if (-not (Test-Path `$claude)) { Write-Host "Claude Code not found at `$claude" -ForegroundColor Red; Read-Host 'Press Enter to close'; exit 1 }
Write-Host 'Starting Claude... approve the visionclaude channel if asked. Keep this window open.' -ForegroundColor Cyan
Set-Location '$SessionDir'
& `$claude --dangerously-load-development-channels 'server:visionclaude'
Write-Host 'Claude session ended. The phone can no longer connect until you start this again.' -ForegroundColor Yellow
Read-Host 'Press Enter to close'
"@
[IO.File]::WriteAllText($startScript, $start)
Write-Ok "Wrote $startScript"

if (-not $NoShortcut) {
    $desktop = [Environment]::GetFolderPath('Desktop')
    $lnkPath = Join-Path $desktop 'VisionClaude.lnk'
    if ((Test-Path $lnkPath) -or (Confirm-Step 'Create a VisionClaude shortcut on the desktop?')) {
        $shell = New-Object -ComObject WScript.Shell
        $lnk = $shell.CreateShortcut($lnkPath)
        $lnk.TargetPath = 'powershell.exe'
        $lnk.Arguments = "-NoProfile -ExecutionPolicy Bypass -File `"$startScript`""
        $lnk.WorkingDirectory = $SessionDir
        if (Test-Path $claude) { $lnk.IconLocation = "$claude,0" }
        $lnk.Save()
        Write-Ok "Shortcut: $lnkPath"
    }
}

# ── 5. Token ──────────────────────────────────────────────────────────────
Write-Step 'Channel token'
if (-not (Test-Path $tokenFile) -or ((Get-Content $tokenFile -Raw).Trim().Length -lt 16)) {
    # Same format the server creates on first run: 32 hex characters.
    New-Item -ItemType Directory -Force $stateDir | Out-Null
    $bytes = New-Object byte[] 16
    [Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($bytes)
    [IO.File]::WriteAllText($tokenFile, (($bytes | ForEach-Object { $_.ToString('x2') }) -join ''))
    Write-Ok 'Created a new token.'
}
Write-Ok "Token file: $tokenFile (paste its contents into the app; never share it)"

# ── 6. Address ────────────────────────────────────────────────────────────
Write-Step 'Address for the iPhone app'
$tailscale = 'C:\Program Files\Tailscale\tailscale.exe'
$address = $null
if (Test-Path $tailscale) {
    $address = (& $tailscale ip -4 2>$null | Select-Object -First 1)
    try {
        $status = (& $tailscale status --json 2>$null | Out-String) | ConvertFrom-Json
        $dns = $status.Self.DNSName.TrimEnd('.')
        if ($dns) { Write-Ok "Tailscale name: $dns" }
    } catch { }
    if ($address) { Write-Ok "Tailscale IP:   $address" } else { Write-Warn 'Tailscale is installed but not signed in. Open it from the tray and sign in with the same account as your iPhone.' }
} else {
    Write-Warn 'Tailscale is not installed: the phone can only reach this computer on the same Wi-Fi. Get it from https://tailscale.com/download'
    $address = (Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue | Where-Object { $_.IPAddress -notlike '127.*' -and $_.IPAddress -notlike '169.254.*' } | Select-Object -First 1).IPAddress
    if ($address) { Write-Ok "Wi-Fi/LAN IP: $address" }
}
Write-Ok "Port: $Port"
Write-Warn 'The first time the server starts, Windows Firewall may ask about Bun: allow Private networks.'

# ── 7. Activity hook ──────────────────────────────────────────────────────
Write-Step 'Activity hook (optional)'
Write-Host '   Lets every Claude Code session on this computer note which project it works on, so'
Write-Host '   "how are the tests going?" goes to the computer running those tests. Adds hooks to'
Write-Host '   ~/.claude/settings.json (backed up first). Remove later with: bun hooks\install-context-hook.ts --remove'
if ($InstallHook -or (Confirm-Step 'Install the activity hook?' $false)) {
    & $bun (Join-Path $channelDir 'hooks\install-context-hook.ts') | ForEach-Object { Write-Ok $_ }
}

# ── 8. Add to the app ─────────────────────────────────────────────────────
Write-Step 'Add this computer in the iPhone app'
if (-not $Name) {
    $Name = 'PC'
    if (Get-CimInstance -ClassName Win32_Battery -ErrorAction SilentlyContinue) { $Name = 'Laptop' }
}
Write-Host "   In the app: Settings > Hosts > Add Computer. Name: $Name, address: $address, port: $Port, token: from the file above."
if ($address -and (Confirm-Step 'Show an add-host link and QR code here instead? (They contain the token: only on this screen.)' $false)) {
    $token = (Get-Content $tokenFile -Raw).Trim()
    $link = "claudevision://add-host?name=$([Uri]::EscapeDataString($Name))&host=$([Uri]::EscapeDataString($address))&port=$Port&token=$([Uri]::EscapeDataString($token))"
    $qrScript = Join-Path $channelDir 'show-qr.ts'
    if (Test-Path $qrScript) {
        $previousEncoding = [Console]::OutputEncoding
        try {
            [Console]::OutputEncoding = [Text.Encoding]::UTF8 # the QR code uses block characters
            & $bun $qrScript $link
        } finally {
            [Console]::OutputEncoding = $previousEncoding
        }
    }
    Write-Host ''
    Write-Host "   $link"
    Write-Host '   Scan the QR code with the iPhone camera, or type the values in by hand. Clear this window afterwards.' -ForegroundColor Yellow
}

Write-Step 'Done'
Write-Ok 'Start the channel with the VisionClaude desktop shortcut (or run start-visionclaude.ps1 in the session folder).'
Write-Ok 'Keep that window open while you use the app.'

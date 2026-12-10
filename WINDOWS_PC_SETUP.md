# Set up a Windows computer as a VisionClaude host

A **host** is a computer running the VisionClaude channel: a Claude Code session the iPhone app and
Meta Ray-Ban glasses talk to. The app connects to every host at once (Settings → Hosts), so you can
have the always-on PC and a laptop and pick by voice ("switch to the laptop", "on the PC, …").

How it works: iPhone app → WebSocket on port `18790` → `ClaudeVision/channel/server.ts` (an MCP
channel run by Bun) → the Claude Code session that loaded it, using your **Claude subscription**,
not API credits.

## Quick setup (one command)

1. Install Git if needed (`winget install Git.Git`), then clone the repo somewhere permanent:
   ```powershell
   git clone https://github.com/mattwhispell/visionclaude "$HOME\Desktop\VisionClaude\visionclaude"
   ```
2. Run the setup script and answer its questions:
   ```powershell
   powershell -ExecutionPolicy Bypass -File "$HOME\Desktop\VisionClaude\visionclaude\ClaudeVision\channel\setup-host.ps1" -Name Laptop
   ```
   It:
   - checks for **Bun** and **Claude Code** (the command-line tool; the desktop app alone can't load
     channels) and offers to install them with their official installers;
   - runs `bun install` for the server;
   - creates the session folder `…\VisionClaude\visionclaude-session` with `.mcp.json` and
     `start-visionclaude.ps1`, plus a **VisionClaude** desktop shortcut;
   - prints the Tailscale name/IP, the port and where the channel token lives;
   - optionally installs the **activity hook** (see below);
   - optionally shows a `claudevision://add-host?…` link and QR code for the app. Scan the QR code
     with the iPhone camera and confirm. It contains the token, so it's only shown on screen.

   Options: `-Name` (what you'll call it by voice), `-SessionDir`, `-Port`, `-InstallHook`,
   `-NoShortcut`, `-Yes`.
3. Install **Tailscale** (`winget install Tailscale.Tailscale`) and sign in with the same account as
   your iPhone, so the phone reaches this computer away from home Wi-Fi.
4. Double-click the **VisionClaude** shortcut and leave the window open. The first time, Claude Code
   asks you to sign in (your claude.ai account), trust the folder and approve the `visionclaude`
   server. If Windows Firewall asks about Bun, allow **Private networks**.
5. In the app: Settings → Hosts → Add Computer (or scan the QR code). Name, address, port `18790`,
   and the token from `%USERPROFILE%\.claude\channels\visionclaude\.channel-token`.

## Activity hook (optional, for routing between hosts)

`ClaudeVision/channel/hooks/context-hook.ts` runs from **every** Claude Code session on the
computer and keeps `~/.claude/channels/visionclaude/context.json`: recent project folders, edited
files and the first 200 characters of your last 5 prompts. The server serves it at `GET /context`
(token required). When a question names no host, the app sends it to the computer whose recent
work matches it.

```powershell
bun ClaudeVision\channel\hooks\install-context-hook.ts            # install (backs up settings.json)
bun ClaudeVision\channel\hooks\install-context-hook.ts --remove   # uninstall
```

It adds `SessionStart`, `UserPromptSubmit` and `PostToolUse` hooks to `~/.claude/settings.json`
and keeps your other settings. Already-open Claude Code sessions pick it up after a restart.

## Voice approvals (optional)

Normally Claude waits for a click on the computer before it uses a tool, which stalls hands-free
use. With voice approvals on, the channel relays those Allow / Deny prompts to the phone: the app
says "PC wants to run a command: List files. Allow or deny?", you answer by voice (or tap Allow /
Deny on the phone), and the computer's own dialog stays open too, so whichever answers first wins.
Each answer covers only that one call.

It's **off by default**, because anyone holding the channel token can then approve tool use on the
computer. To turn it on, add this line to `%USERPROFILE%\.claude\channels\visionclaude\.env`
(create the file if it isn't there) and restart the channel:

```
VISIONCLAUDE_PERMISSION_RELAY=1
```

The server's startup log shows `Approvals: ✅` when it's on, and `/health` reports
`permission_relay: true`. It needs Claude Code 2.1.234 or newer (check with `claude --version`).
The project-trust and MCP-server prompts at startup are not relayed; answer those on the computer.
Anything other than a clear "yes"/"allow" (or "no"/"deny") makes the app ask again, and any "no"
word wins, so "no, don't allow that" is a deny.

## Cautions

- **Subscription, not API billing:** `ANTHROPIC_API_KEY` must not be set (the setup script warns).
- **Permission prompts stall hands-free use.** Turn on voice approvals (above), or allow specific
  safe tools in the session folder's `.claude\settings.json`. Do **not** turn on
  `bypassPermissions`: anyone holding the channel token could then run commands on the computer.
- **The token is a secret.** Don't paste it into anything other than the iPhone app.
- **Sleep:** a host that sleeps is offline. The app falls back to another host and says so.
- The iMessage feature uses macOS `osascript`, so it doesn't work on Windows.
- The repo's own `ClaudeVision/channel/.mcp.json` relies on `${CLAUDE_PLUGIN_ROOT}` and is only
  for plugin installs; the session folder's `.mcp.json` from the script is the one to use.

## Manual setup (what the script does)

1. Install Bun (`powershell -c "irm bun.sh/install.ps1 | iex"`) and Claude Code
   (`powershell -c "irm https://claude.ai/install.ps1 | iex"`, then add `%USERPROFILE%\.local\bin`
   to PATH).
2. `cd ClaudeVision\channel; bun install`
3. Make a session folder with `.mcp.json` (full paths, forward slashes):
   ```json
   {"mcpServers":{"visionclaude":{"command":"C:/Users/<you>/.bun/bin/bun.exe","args":["C:/path/to/visionclaude/ClaudeVision/channel/server.ts"]}}}
   ```
4. Start it from that folder and keep the window open:
   ```powershell
   claude --dangerously-load-development-channels "server:visionclaude"
   ```
   The token is created on first start at `%USERPROFILE%\.claude\channels\visionclaude\.channel-token`.

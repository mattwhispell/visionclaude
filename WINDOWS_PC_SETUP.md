# Handoff: set up the VisionClaude channel server on this Windows PC

For a Claude Code agent running on the home PC. The user will open Claude Code here and say "follow WINDOWS_PC_SETUP.md".

## Goal

Run the VisionClaude **channel server** on this always-on Windows PC so the user's iPhone app and Meta Ray-Ban glasses can reach Claude Code from anywhere, using the user's **Claude subscription**, not API credits.

How it works: iPhone app → WebSocket on port `18790` → `ClaudeVision/channel/server.ts` (an MCP channel run by Bun) → the Claude Code session that loaded it.

## Already done (on the laptop)

- The user's fork `https://github.com/mattwhispell/visionclaude` builds the iOS app with `.github/workflows/build-ipa.yml`. The Meta glasses toolkit was first pinned to 0.5.0, but current glasses (firmware 130+, Meta AI 302+) never showed up as a device with it, so `RayBanManager.swift` was ported to toolkit 1.1.1 (session → camera → stream over Wi-Fi). That needs the Hotspot Configuration and Wi-Fi Info entitlements, which the workflow embeds with an ad-hoc signature before Sideloadly re-signs. The app is sideloaded with Sideloadly. **Nothing iOS-related needs doing here.**
- On branch `windows-pc-setup`, `ClaudeVision/channel/server.ts` was patched: the last line called the macOS-only `open` command to open the dashboard, which would crash on Windows. It now skips that call on Windows.
- The user has a Meta developer account and Developer Mode on in the Meta AI app.

## Steps

Ask the user before installing anything or changing system settings. Use PowerShell.

1. **Prerequisites.** Check `git --version` and `bun --version`. If either is missing, offer to install it:
   - Git: `winget install Git.Git`
   - Bun: `powershell -c "irm bun.sh/install.ps1 | iex"` (reopen the shell afterwards)
2. **Subscription, not API billing.** `$env:ANTHROPIC_API_KEY` must be empty, both in this session and in the user/system environment variables. If it is set, tell the user: Claude Code would use that key and bill API credits. Offer to remove it. Claude Code must be logged in with the user's claude.ai account; `/status` inside Claude Code shows which.
3. **Clone the fork.**
   ```powershell
   git clone -b windows-pc-setup https://github.com/mattwhispell/visionclaude C:\visionclaude
   cd C:\visionclaude\ClaudeVision\channel; bun install
   ```
   Confirm that the last line of `server.ts` starts with `if (process.platform !== 'win32')`.
4. **Smoke test the server alone.** Run `bun C:\visionclaude\ClaudeVision\channel\server.ts` in the background. It waits on stdin for MCP, which is fine. Then check:
   - `Invoke-RestMethod http://localhost:18790/health` answers.
   - `%USERPROFILE%\.claude\channels\visionclaude\.channel-token` exists.

   Stop the process afterwards. If Windows Firewall prompts for Bun, the user should allow **Private networks**.
5. **Session folder.** Create `C:\visionclaude-session\.mcp.json`:
   ```json
   {"mcpServers":{"visionclaude":{"command":"bun","args":["C:/visionclaude/ClaudeVision/channel/server.ts"]}}}
   ```
   Do not use the repo's own `ClaudeVision/channel/.mcp.json`. It relies on `${CLAUDE_PLUGIN_ROOT}` and is only meant for plugin installs.
6. **Tailscale.** This lets the phone reach the PC away from home Wi-Fi. If Tailscale isn't installed, offer `winget install Tailscale.Tailscale`. The user signs in themselves, with the same account as on their iPhone. Get the PC's `100.x.y.z` address with `tailscale ip -4`.
7. **Stay awake.** The PC must not sleep while in use. Offer to set sleep on AC power to Never with `powercfg /change standby-timeout-ac 0`, and ask first.
8. **Start the channel.** You can't do this step from inside your own session; the user runs it in a new PowerShell window and leaves it open:
   ```powershell
   cd C:\visionclaude-session; claude --dangerously-load-development-channels "server:visionclaude"
   ```
   The user approves the folder trust and the `visionclaude` MCP server when asked. The dashboard is at http://localhost:18790.
9. **Hand back to the user.** Give them the three values to enter in the iPhone app's Settings:
   - the Tailscale IP
   - port `18790`
   - the channel token (from the file in step 4)

   Tell them to tap Connect, then "Connect Glasses via Meta AI" and switch the camera source to Meta Ray-Ban.

## Cautions

- **Permission prompts stall hands-free use.** Claude waits for a click on the PC before using a tool. Suggest allowing specific safe tools in `C:\visionclaude-session\.claude\settings.json`. Do **not** turn on `bypassPermissions` unless the user explicitly asks: then anyone holding the channel token could run commands on this PC.
- The token is a secret. Don't paste it into anything other than the iPhone app.
- The app's iMessage feature uses macOS `osascript`, so it won't work on Windows. Ignore it.
- The project only documents macOS. If something else fails on Windows, fix it in `server.ts` on this branch and tell the user what changed.

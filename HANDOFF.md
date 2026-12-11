# Handoff: VisionClaude state as of 2026-12-09

> **Newer (2026-12-10): read `OVERNIGHT_HANDOFF.md` first.** It covers today's changes (battery
> redesign, settings backup) and the overnight task list (multiple hosts, polish). This file is
> background.

For a Claude Code agent picking this up on the user's laptop. The user will say something like "read HANDOFF.md, I want to fix some small things."

## Where things stand

- **Glasses video: partially working.** The user confirmed the Meta Ray-Ban camera stream now partly works with the Bluetooth Classic build below. They didn't say yet what's still wrong. **Ask them first which parts don't work** before changing anything.
- **Voice works.** The glasses' mic and speakers act as an ordinary Bluetooth headset for the iPhone app, which needs no Meta toolkit (`Services/AudioSessionManager.swift`).
- **Channel server works on the Windows PC** (always-on home PC, Tailscale host `beast`). See `WINDOWS_PC_SETUP.md` for how it was set up. The iPhone app reaches it over Tailscale on port `18790`.
- All of this is on `main` (merged from `windows-pc-setup`, a fast-forward).

## What changed and why (glasses)

1. **Toolkit 0.5.0 → 1.1.1** (`991f2fd`). With 0.5.0, current glasses (firmware 130.2, on-glasses toolkit 1.1.0.6.0, Meta AI app 302) registered fine but never showed up as a device: Settings showed "No Device" and the status stayed on "Stream: Connecting...". `ClaudeVision/ios/ClaudeVision/Services/RayBanManager.swift` was rewritten for the 1.x API, following Meta's `CameraAccess` sample:
   - wait for `AutoDeviceSelector.activeDevice`
   - `Wearables.shared.createSession(deviceSelector:)` → `session.start()`
   - once `.started`: `checkPermissionStatus(.camera)` / `requestPermission(.camera)`
   - `session.addCamera(config:)` → `camera.stream.start()`
   
   Device monitoring now runs from launch, so Settings shows "Ray-Ban Meta / Paired" whenever the toolkit can see the glasses. Errors map to readable messages in `describe(_:)`.
2. **Info.plist `MWDAT`:** `MetaAppID` and `ClientToken` now come from the build settings `META_APP_ID` (default `"0"`) and `CLIENT_TOKEN` (default empty). `"0"` means Developer Mode with no app ID, so attestation is skipped. The original author's hard-coded app ID is gone. The user also registered their own app in the Wearables Developer Center, but that's unused for now.
3. **Bluetooth Classic instead of Wi-Fi** (`ed3dcbd`). In toolkit 1.x the camera normally streams over a Wi-Fi network the glasses host. That needs the **Hotspot Configuration** entitlement, which Apple only grants to **paid** developer accounts. Apple's capability table lists Hotspot and Access WiFi Information for ADP and ADEP only. The user signs with a **free** Apple ID in Sideloadly, so the stream failed with `StreamError.deviceNotConnected` and iOS never asked to join the glasses' Wi-Fi. The fix:
   - `com.meta.ar.wearable` in `UISupportedExternalAccessoryProtocols` and `external-accessory` in `UIBackgroundModes` (the Bluetooth Classic path) are back.
   - `_bonjour._tcp` is left out of `NSBonjourServices` so the toolkit doesn't pick the Wi-Fi path. `_http._tcp` stays for the gateway.
   - The stream asks for `.medium` resolution at 24 fps because Bluetooth has little bandwidth.
   - The codec is `.hvc1`, not `.raw`: the toolkit pauses a raw stream when the phone locks and ends it with "critical error, the stream should end". `Services/HEVCFrameDecoder.swift` software-decodes the frames, because iOS drops hardware decoders in the background.
   
   Meta's docs call Bluetooth Classic "optional" and never confirm that camera streaming works over it, so treat it as empirical.
4. **To switch to Wi-Fi later** (if the user gets a paid Apple account): add `_bonjour._tcp` back. Probably also drop the Bluetooth Classic entries, which Meta recommends. `ClaudeVision/ClaudeVision.entitlements` already has Hotspot and Wi-Fi Info, and the workflow embeds them.

## Build and install

- **No local Xcode build is needed.** GitHub Actions → **Build unsigned IPA** (`.github/workflows/build-ipa.yml`) runs on every push to `main` (the only branch) and builds an installable IPA plus the unit tests.
  - A manual run takes inputs: `team_id` (defaults to the user's Apple Team ID, `R5F9H85DL2`); `meta_app_id` (default `0`) and `client_token` (default empty); leave both at their defaults for Developer Mode.
  - `codemagic.yaml` is a manual-only backup for when GitHub has no macOS runners free.
  - The workflow picks the newest Xcode 26 (the toolkit needs 26.4 or newer) and runs `xcodegen generate`.
  - It builds unsigned, then ad-hoc signs with the entitlements file and zips the IPA.
- **Install:** download the `ClaudeVision-ipa` artifact and sideload it with Sideloadly. On a free account the app expires after 7 days and must be re-sideloaded.
- **Toolkit version:** pinned with `exactVersion: "1.1.1"` in `ClaudeVision/ios/project.yml`. iOS deployment target is 17.2.
- **`ClaudeVision.xcodeproj` is stale.** The committed project still references 0.5.0. CI regenerates it from `project.yml`, so edit `project.yml`, not the `.pbxproj`. Run `xcodegen generate` locally if you build in Xcode.
- **Toolkit API reference:** Meta's repo is `github.com/facebook/meta-wearables-dat-ios`. Tag `1.1.1` has the `.xcframework`s. The exact Swift API is in `MWDATCore.xcframework/ios-arm64/MWDATCore.framework/Modules/MWDATCore.swiftmodule/arm64-apple-ios.swiftinterface`, and likewise for `MWDATCamera`. `CHANGELOG.md` covers every breaking change since 0.5.0. Docs and sample apps live on its main branch under `samples/` and `.cursor/rules/`.

## Debugging tips

- `RayBanManager` logs every step with a `[RayBan]` prefix: device, session state, permission, stream state, errors. View them with the iPhone plugged into a Mac, in Console.app, filtered on `RayBan`.
- In the app's Settings, the glasses row shows the device name ("Ray-Ban Meta" or "No Device"), "Paired", "Stream: …" and Registration status. That's enough to tell which step is stuck.
- After any change to the Meta App ID, the app may need to re-register: tap **Connect Glasses** in Settings.
- From 2026-12-09, Meta requires a verified developer account with a designated test account for Developer Mode. The Meta AI app must be signed in with that account.

## Windows PC (channel server), for reference

- Repo: `C:\Users\river\Desktop\VisionClaude\visionclaude`.
- Session folder: `C:\Users\river\Desktop\VisionClaude\visionclaude-session`. Its `.mcp.json` runs `bun.exe` on `ClaudeVision/channel/server.ts`.
- Start the channel with:
  ```
  cd C:\Users\river\Desktop\VisionClaude\visionclaude-session
  claude --dangerously-load-development-channels "server:visionclaude"
  ```
- The token is in `%USERPROFILE%\.claude\channels\visionclaude\.channel-token` on the PC. Never paste it anywhere except the iPhone app.
- Sleep settings were left alone at the user's request.
- Permission prompts on the PC still stall hands-free use. Allowing specific safe tools in the session folder's `.claude/settings.json` was suggested but not done. Don't enable `bypassPermissions` unless the user explicitly asks.
- The PC's clone is on `main`. Run `git pull` there to update the server code. The channel server lives in `ClaudeVision/channel/`; restart the `claude` window afterwards.

## Not done / ideas

- Find out what's still broken in "partially working" and fix it.
- Optional: build with the user's own registered Meta app by filling in the workflow's `meta_app_id` and `client_token` inputs. That's needed only outside Developer Mode.
- iMessage features use macOS `osascript` and don't work when the channel runs on Windows.

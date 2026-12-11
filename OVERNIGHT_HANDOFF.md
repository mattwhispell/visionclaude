# Overnight handoff (2026-12-10): multi-host + polish, working alone

> **Out of date (2026-12-11):** the overnight branches were merged into `main` and deleted, and CI
> now builds pushes to `main` only. Agree on a branch and CI setup with the user before another
> overnight run.

For a Claude Code agent on the user's always-on Windows PC (Tailscale host `beast`). The user said
something like "pull and go" and went to bed. **Nobody will answer questions until morning.** Work
through this file in order until your usage limit stops you, which will happen mid-task, so keep
what's pushed always in a good state.

Read `HANDOFF.md` too for background: build pipeline, toolkit, PC paths.

## Ground rules

1. **Don't disturb the live setup.** The channel session in `C:\Users\river\Desktop\VisionClaude\visionclaude-session`
   runs `ClaudeVision/channel/server.ts` from the main clone (`C:\Users\river\Desktop\VisionClaude\visionclaude`).
   Leave that clone on `main` and leave the running `claude`/`bun` processes alone. Work in a worktree:
   ```
   cd C:\Users\river\Desktop\VisionClaude\visionclaude
   git pull
   git worktree add ..\visionclaude-overnight -b overnight/2026-12-10
   ```
   To test server changes, run a second copy on another port:
   `VISIONCLAUDE_PORT=18791 bun ClaudeVision/channel/server.ts`. Stop it when you're done.
2. **Branch `overnight/2026-12-10` only.** Never push to `main`, never merge, never force-push.
   The user reviews and merges in the morning.
3. **Every push is compiled by CI.** The "Build unsigned IPA" workflow runs on each push to
   `overnight/**`. There's no Mac here, so CI is the only compiler. After each push, wait for the run
   and read the result (see "Checking CI" below). If it fails, fix it before starting anything new.
   Never leave the branch red when you stop for long.
4. **Small steps.** One feature or fix per commit, pushed as soon as it compiles. End commit messages
   with the `Co-Authored-By` line your instructions give you.
5. **Log as you go.** Keep `OVERNIGHT_LOG.md` (repo root) current with every push, covering:
   - what you did;
   - decisions you made in place of asking;
   - a **morning test checklist**: what the user must try on the phone and glasses, since nothing here
     can be tested on a device.
6. **Secrets.** Never print, commit or paste the channel token (`%USERPROFILE%\.claude\channels\visionclaude\.channel-token`).
   Don't send the user's personal details to outside services.
7. **No new paid services, no new dependencies** unless trivially justified. Don't enable
   `bypassPermissions` or change the user's Claude settings.
8. **Settings compatibility:** `ClaudeConfig` is one Codable JSON blob. Any new field must be
   **Optional** with a computed accessor (see `wakeWordSetting`), or old configs reset to defaults.

### Checking CI (no `gh` needed; the fork is public)
Runs for the branch:
```
curl -s "https://api.github.com/repos/mattwhispell/visionclaude/actions/runs?branch=overnight/2026-12-10&per_page=1"
```
That gives `status`, `conclusion` and `id`. Then get the job:
```
curl -s "https://api.github.com/repos/mattwhispell/visionclaude/actions/runs/<id>/jobs"
```
Read compile errors from the job's annotations (the workflow turns `error:` lines into annotations;
GitHub keeps about 10 per step):
```
curl -s "https://api.github.com/repos/mattwhispell/visionclaude/check-runs/<job id>/annotations"
```
Unauthenticated calls are limited to 60 an hour. A build takes about 10–15 minutes, so poll every 3–4
minutes and work on the next item's code in the meantime. If `gh` is installed and logged in,
`gh run watch` and `gh run view --log-failed` are easier.

## State of the app (what changed today, all on `main`, none of it compiled yet)

1. **Battery redesign** (`d14d6ab`):
   - `Services/RayBanManager.swift` was rewritten.
     - **The camera is idle between questions.** `warmUpCamera()` starts the stream at
       `.high`/7 fps when a question begins; `takeSnapshot()` waits for exposure to settle (0.5 s)
       and returns one JPEG, then `coolDownCamera()` stops it. A 20 s safety timer turns it off if
       no snapshot follows.
     - **Inputs (beta):** `.captouch` `.select` = touchpad double-tap → `onDoubleTap`. Inputs are
       re-added when the glasses are put back on and after a session pause (known toolkit issues).
     - **Speech (beta):** recognition runs on the glasses → `onTranscription(text, isFinal)`.
       `checkTranscriptionHealth()` falls back to phone recognition after two failed starts.
     - **Voice invocations:** "Hey Meta, start <app name>" → `onVoiceInvocation`.
     - **Device state:** battery, worn/taken off.
   - `ViewModels/SessionViewModel.swift`, the listening section, was rewritten.
     - A 1 s watchdog listens only when it's wanted: hands-free mode on, a 10 s window open
       (after a double-tap, the mic button, a bare "Hey Claude", or a reply), or an utterance in
       progress.
     - It picks the glasses or the phone for speech recognition and restarts the glasses' recognizer
       every 50 s (it silently stops after about 1 minute).
     - `pushToTalk()` is the entry point for every trigger.
     - `handleUserSpeech` calls `await rayBanManager.takeSnapshot()`.
   - `Models/ClaudeConfig.swift`: `wakeWordEnabled` (default **off**), `glassesSpeechEnabled` (default on).
   - `Services/SpeechManager.swift`: `preferHighQualityOutput` makes local TTS use `.playback`
     (A2DP) when the phone mic isn't needed.
   - `Views/SettingsView.swift`: the toggles, plus a battery, double-tap and speech status line.
   - `project.yml`: added the `MWDATInputs` and `MWDATSpeech` products (they exist in toolkit 1.1.1).
2. **Settings backup** (`f99f8da`):
   - `Models/SettingsBackup.swift` covers `ClaudeConfig` and the custom-mode keys.
   - The Keychain copy is written when the app goes to the background and restored in
     `ClaudeVisionApp.init` when there are no settings yet.
   - Settings → Backup has Save/Load buttons for a `.plist` file (`fileExporter`/`fileImporter`).
   - `ModeManager.loadModes()` is now internal so an import can reload modes.
3. **Workflow:** builds on push to `overnight/**` with a placeholder Team ID, and annotates compile errors.

Toolkit Swift API reference: the `.swiftinterface` files in the `1.1.1` tag of
`github.com/facebook/meta-wearables-dat-ios` (`MWDATCore`, `MWDATCamera`, `MWDATInputs`,
`MWDATSpeech` `.xcframework`s). Fetch them rather than guessing signatures. The facebook repo API
redirects; `https://api.github.com/repositories/1101323759/...` with `curl -L` works.

**Known risks to keep in mind** (untested on hardware):
- Starting the camera stream while the phone is locked may fail. A snapshot then times out and the
  question is sent without a picture.
- Inputs and Speech may be refused until the user enables them in the Wearables Developer Center
  (Configuration → Inputs, Speech, Voice Invocation; new version; Beta channel).

## Task 0: get `main`'s changes compiling
Your first push to the branch compiles everything above for the first time. Expect a few errors
(toolkit signatures, Swift 6 concurrency/Sendable, `Data` as `Transferable` in `fileExporter`).
Fix them all first.

## Task 1: multiple hosts (the user approved this design)

The user wants to run the channel on the PC (`beast`) **and** the laptop, and pick on the fly.

**1a. Hosts list + default (iPhone app)**
- Add `hosts: [HostConfig]?` to `ClaudeConfig` (Optional!). `HostConfig` holds `id` (UUID),
  `name` ("PC", "Laptop"), `host`, `port` (default 18790) and `token`. Add `defaultHostId`.
- Migration: if `hosts` is nil, build one host from the existing `gatewayHost`/`gatewayPort`/
  `channelToken`, named "PC".
- Settings → Hosts: list, add, edit, delete, star the default. Each row has a live online dot from
  `/health`. Keep the existing per-host "Test" button behaviour.
- The backup picks hosts up automatically, because they live in `ClaudeConfig`.

**1b. Connect to all hosts at once**
- One `ClaudeBridge` per host, managed by a small `HostManager`. `ClaudeBridge` already handles one
  socket with reconnect, so reuse it rather than rewriting it.
- Replies from any host are spoken, so a long job on one machine can report back while you talk to
  another.
- Track `currentHostId`. If the default is offline at connect time, fall back to the first online
  host and say so ("PC is offline, using Laptop").
- Transcript entries record which host they came from.

**1c. Switching on the fly** (handled on the phone, never sent to Claude):
- "on the laptop, …" or "ask the PC …" sends just that question to the named host.
- "switch to laptop" makes it the current host (spoken confirmation).
- Match host names case-insensitively and allow common mis-hearings (as the wake-word regex does).
- Main screen: a host chip showing the current host with a status dot; tapping it opens a menu of
  hosts.
- When the answering host differs from the one that answered last, prefix the spoken reply with
  its name ("Laptop:"), or play a short distinct tone per host.

**1d. Context-aware routing** (after 1a–1c work):
- **Server:** a Claude Code hook on each host keeps a small activity note at
  `%USERPROFILE%\.claude\channels\visionclaude\context.json`. It holds the last ~10 project folders
  (`cwd`), files edited (from `PostToolUse` Edit/Write `tool_input.file_path`), the last ~5 user
  prompts (from `UserPromptSubmit`, first 200 chars each) and timestamps.
  - Install it at **user level** (`~/.claude/settings.json` hooks) so *every* session on that machine
    contributes, not just the channel one. Write the hook script as a small Bun/TS file in
    `ClaudeVision/channel/hooks/`.
  - **Don't install it into the user's real settings tonight.** Write the script and an install
    step; the user runs it in the morning.
  - `server.ts` serves the note at `GET /context`, with the same token check as the other endpoints.
- **App:** for an unlabelled question, routing goes in this order:
  1. explicit host name;
  2. a follow-up (within ~10 min, or pronouns like "that", "it", "keep going") → last host;
  3. keyword overlap between the question and each host's context note, where a clear winner wins;
  4. otherwise the current host, then the default.

  Announce the route only when it changes. "No, the PC" re-sends the last question to the PC.
  Keep the matcher a pure function and test it (see Task 3).
- The channel session on each host runs in its session folder. For "continue that" to work on another
  project, its prompt context should include the matched project path. Prepend it to the message
  the app sends, e.g. `[Context: working in D:\Code\…]`.

**1e. Easy host setup**
- Make the setup for a new host one command: `ClaudeVision/channel/setup-host.ps1`. It should:
  - check for bun and run `bun install`;
  - create a session folder with `.mcp.json`;
  - print the Tailscale name, port and token location;
  - optionally install the context hook.
- Update `WINDOWS_PC_SETUP.md` to use it.
- The user will run it on the laptop.
- Nice extra: the script prints a QR code or a `visionclaude://add-host?...` link that the app
  handles with `onOpenURL` to add the host. The token travels in that link, so the script should
  only *display* it locally, never send it anywhere.

## Task 2: polish backlog (pick by value; log what you did and skipped)

The user's words: "polish the voice and app interface, increase efficiency, or generally just make
things better".

**Voice**
- Earcons: distinct short sounds for listening started, sent, a reply arriving and an error.
  - The glasses play phone audio, so keep them subtle.
  - If a reply takes over ~3 s, play a soft "thinking" cue.
- Follow-up window length as a Settings slider (default 10 s).
- **Spoken replies should be short.** Have the mode prompt ask for 1–3 spoken sentences. Ideally the
  channel's reply tool supports a short `speak` text alongside the full `text` for the transcript;
  check `server.ts`'s reply tool and the channel skill.
- **Lower reply latency:** speak the first sentence as soon as it's available, if the reply path
  allows it.
- **Voice approvals:** permission prompts on a host stall hands-free use. Check whether Claude Code
  channels support relaying permission prompts; if so, the user could answer by voice ("allow" or
  "deny"). Investigate and document first, and implement only if it's clearly supported.

**Efficiency / battery**
- Attach a snapshot only when it's useful. Settings: Always / Auto / Never. Auto means visual
  phrasing ("what's this", "look", "read", "see", "in front of me") or a Vision-type mode. Skipping
  the camera saves battery and tokens.
- Downscale snapshots (e.g. longest side 1280) before JPEG. Check that the 100 KB WebSocket vs
  `/upload` threshold still makes sense.
- Remove now-dead streaming code and config:
  - `videoFrameInterval` is unused for glasses;
  - check whether the live preview and `RayBanVideoUIView` still make sense now that only
    snapshots exist (the preview could show the last snapshot).
- Pause everything when the glasses are taken off or folded (partly done: listening stops when
  they're taken off). Consider `session.pause()` there and `resume()` when worn.

**Interface**
- Main screen:
  - clear state (idle, listening, thinking, speaking) for whichever engine is in use;
  - glasses battery;
  - the host chip;
  - a hint "Double-tap glasses to ask" when hands-free is off.
- Transcript: show which host answered, and the snapshot thumbnail sent with each question.
- Settings: group the glasses, voice, hosts and backup sections sensibly; trim stale text that
  mentions streaming.

**Robustness**
- Reconnect promptly when the network changes (Wi-Fi ↔ cellular over Tailscale).
- Make sure the app never ends up listening with nobody wanting it (battery), and never deaf when
  the user expects it to listen.

## Task 3: tests where cheap
There's no test target. If the toolkit `.xcframework`s include simulator slices, add a unit-test
target to `project.yml` and a CI step (`xcodebuild test` on an iOS Simulator). Cover the pure
logic:
- wake-word parsing (`commandAfterWakeWord`);
- host-name commands;
- the routing matcher;
- `SettingsBackup` round trip.

If simulator builds don't work, move that logic into plain functions and note in the log that tests
are blocked.

## When you stop
Your limit will cut you off. That's expected. Make sure that:
- the branch is pushed and green, or the log says what's broken;
- `OVERNIGHT_LOG.md` lists, for the user's morning:
  - what changed;
  - how to install it: run "Build unsigned IPA" manually on `overnight/2026-12-10` with their Team
    ID, then sideload it over the existing app (same Apple ID, don't delete first);
  - the device test checklist;
  - anything they must do (Developer Center capabilities, running `setup-host.ps1` on the laptop,
    installing the hook).

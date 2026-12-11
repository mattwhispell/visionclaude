# Overnight log: 2026-12-11 night (branch `overnight/2026-12-11-night`)

Started on the laptop, handed to the PC for the night: the agent there follows
`OVERNIGHT_HANDOFF.md` (rules, CI checks, task list) and keeps this section current.

## Plan (check off as done)

1. [x] Barge-in: "stop" / "wait" / "Hey Claude" cuts off a reply; other talk is ignored.
2. [x] End the conversation by voice ("okay, that's good", "thanks", "stop"): no follow-up window.
3. [x] Get the branch green on CI (`22232e6` was green when the PC took over).
3b. [x] "Switch to the PC" didn't stick (user-reported, top priority).
4. [~] Bug hunt: SessionViewModel, RayBanManager, SpeechManager, HostManager, server.ts: races,
       stuck states (deaf when wanted, listening when not), leaks. (ongoing)
5. [x] Make the app more useful:
       - [x] "repeat that" / "say that again" replays the last reply locally
       - [x] "shorter" / "more detail" follow-ups
       - [x] blur check: send the sharpest frame of a short window
6. [x] Tests for each new pure function.

## Done

- `c13c81d`, `f9e5a03`: barge-in + end by voice (rebased onto the laptop's `a190d71`).
- `60a53be`: barge-in keeps listening after a non-interrupting final result; `overnight/**` builds on push.
- Barge-in restarts the glasses recognizer every ~50 s during long replies; handoff to the PC.

On the PC (overnight agent):
- `582ee5f` **"Switch to the PC" sticks.** Cause confirmed: after "switch to …", routing step 2
  (activity match) ran before the current host, so the laptop's recent work matching the question
  won; the follow-up rule then kept everything on the laptop. Now a host picked by voice or by
  tapping the chip beats activity matching (`currentChosen` in `HostRouting.route`) until the next
  reconnect. The chip tap also clears the follow-up host now, as the voice command did.
  Test: `testChosenHostBeatsActivityMatch`. A late reply from the laptop doesn't change the routing
  (it only sets who's announced).
- `f9ac336` Tap-to-interrupt no longer starts listening twice; `observeSpeechCompletion` keeps one
  subscription (it added one per reply that was never removed); ElevenLabs reply audio that fails
  to download is spoken with the phone voice instead of silently dropped (fetch times out at 15 s).
- `3b693a8` **"Repeat that"** (also "say that again", "what did you say", "I didn't catch that")
  replays the last reply locally. **"Shorter"** / "too long" / "TL;DR" and **"tell me more"** /
  "more detail" ask the host that answered to answer again. Whole utterances only.
- `d4aa6e7` **Sharper snapshots:** the glasses snapshot scores frames (Laplacian variance) for up
  to 0.7 s and sends the sharpest, stopping early on a sharp one. Logged as "sharpness N (best of M)".
- `42bcfa1` **No more lost questions:** if a send fails the bridge reconnects and resends; after
  12 s without success the phone says "That didn't reach PC" instead of ticking for 90 s. A failed
  ping now reconnects immediately (dead sockets used to look open).
- Server: `/token` checked the Host header (spoofable from the network); now the real address.
  Upload file names sanitized; `phone.log` rotates at 5 MB; inbox/outbox files older than 7 days
  are pruned at start and every 6 h.
- `c90cb3a` "Yeah?" race: restarting the prompt let the old prompt's cancel (or its 1.5 s safety
  timer) end the new one at once, so the mic opened while "Yeah?" played.
- `e437cfc` **Low battery warning:** "Glasses battery is at 20 percent" (and at 10 %), spoken only
  when idle; re-arms after charging above 30 %.
- `c4955b0` **Transcript survives restarts:** last 100 messages (with thumbnails) saved on the phone.
- `264cf58` **Replies aren't lost while the phone is away:** the server queues replies when no phone
  is connected and delivers them on reconnect (15 min). `edit_message` no longer makes the phone
  read a whole answer again (shown as "(corrected) …"). A bad attachment path no longer loses the
  reply. Tested end to end against a second server.
- `0264159` Routing ignores activity older than 48 h (old laptop work no longer steals questions).
- `128fc22` iPhone camera: a quick start→stop (switching to the glasses) could leave it running;
  start/stop are now ordered on one queue. One CIContext reused instead of one per frame.
- `fbd1779`, `84181e8` Coming back to the foreground pings every host and reopens dropped ones.
- `6f740bd` Replies the server held are read as "While you were disconnected, PC said: …".
- `42c9e52` **Phone speech race:** the cancelled recognition task's error arrived after the new task
  started and stopped it (mic flapped off right after starting; first words lost).
- `48c1498` **Deaf after a phone call / Siri:** iOS often ends an interruption without
  `.shouldResume`; the app never cleared its "interrupted" flag, and the watchdog even turned off
  a double-tap's listening. Fixed; interruption handling also moved to the main thread.
- `d693ae3` **Glasses session comes back by itself:** after the glasses were folded / in the case /
  out of range (or the 20 s start wait gave up), nothing restarted the session, so double-tap and
  glasses speech were dead until you switched sources. Now restarts when the glasses reappear.
- `0a918fe` Offline host: the failed question is kept, so "no, the laptop" sends it (it used to
  resend an older one); the notice offers the online computer. `27c9413`: same for "didn't reach".
- `56541af` **Settings → Voice → Keep Screen On (Glasses)**, on by default (old behaviour). The app
  never let the phone lock; with the glasses it's built to run locked. Try turning it off and
  check double-tap still works with the phone locked in a pocket: if so, leave it off (battery).
- `4108c34` **"Which computer am I on?"** / "who am I talking to" / "what's online": local answer.
- `1c14909` Voice approvals: "stop"/"cancel" now deny (they used to end the conversation and leave
  the approval open); 30 s to answer instead of 10.
- `d39a6fe` The channel reports a version on /health; when a computer's channel is older than the
  app expects, the transcript says to restart it there.
- `db2b214` A reply arriving **while you're talking** is held until you finish (≤ 15 s) instead of
  cutting you off. After any reply, if a question is still pending, the app goes back to
  "thinking" instead of listening.
- `cb92df1` Restored transcript opens at the latest message.
- `957736d` Server: the ElevenLabs request times out after 15 s (a stalled one held the reply
  back forever; now it goes out without audio).
- `76d5122` **"Talk faster" / "slow down" / "normal speed"** change the phone voice's speed
  (0.7×–1.6×, saved). Doesn't affect ElevenLabs audio.
- `b4705eb` **Modes by voice:** "switch to mechanic mode", "plumber mode", "normal mode" (must end
  in "mode").

## Branches

- Everything is on `overnight/2026-12-11-night`. The `barge-in` branch is fully contained in it
  (same changes, rebased onto newer `main`), so `barge-in` can be deleted after merging. I didn't
  delete any branch.

## Decisions made without asking

- "Stop" ends the conversation (no follow-up). "Wait" / "hold on" only pause and keep listening.
- "That's good" / "thanks" interrupt a reply only as a whole utterance, so talking to a friend
  ("thanks for the coffee") doesn't cut Claude off.
- A picked host stays picked until the app reconnects (then the default/first-online rule applies
  again). Naming a host inside a question still sends just that question there.
- "Keep going" / "go on" are *not* "more detail": they usually mean "continue the task".
- "What" on its own counts as "repeat that"; "what was that sign" is a normal question.
- Blur check picks the sharpest frame instead of "retake once": the stream is already running,
  so looking at a few more frames costs at most 0.7 s and no second camera start.
- Old inbox/outbox files are deleted after 7 days. Memory photos are separate copies, unaffected.

## Morning test checklist

- [ ] While Claude talks, say "stop": it stops, falling notes, mic off.
- [ ] While Claude talks, say "wait": it stops and listens; ask without "Hey Claude".
- [ ] While Claude talks, say "Hey Claude, what about …": it stops and that question is sent.
- [ ] While Claude talks, chat with someone: the reply keeps going.
- [ ] After a reply, say "okay, that's good": no more listening until the next double-tap.
- [ ] With PC and laptop both on: "switch to the PC", then ask about something the laptop was
      working on: the **PC** answers. Same after tapping the PC chip.
- [ ] After a reply: "repeat that" → same answer again, instantly. "Shorter" → a 1–2 sentence
      version. "Tell me more" → a longer one.
- [ ] Tap the stop button while Claude talks: it stops and listens once (no double "Yeah?"/beep).
- [ ] "What's this?" while moving your head a bit: the transcript photo should be sharp. The
      PC's `phone.log` shows "sharpness N (best of M)": tell me typical numbers.
- [ ] Kill the PC's channel mid-question: within ~12 s you hear "That didn't reach PC".
- [ ] Force-quit the app and reopen it: the transcript is still there.
- [ ] Ask something long, turn on airplane mode before it answers, turn it off after: the answer
      is read out when the app reconnects (needs the PC channel restarted on this branch).
- [ ] Switch iPhone camera → glasses quickly: the iPhone's green camera dot goes away.
- [ ] Take a phone call (or use Siri), hang up, double-tap the glasses: it listens.
- [ ] "Which computer am I on?" → "You're talking to PC. Laptop is …".
- [ ] With voice approvals on: answer "cancel" → denied.
- [ ] "Switch to mechanic mode" → "Mechanic mode." and the pill moves; "normal mode" goes back.
- [ ] "Talk faster" → "Okay, faster." and the next answer is quicker; "normal speed" resets.
- [ ] Put the glasses in the case for a minute, take them out and put them on: double-tap works
      without touching the phone (allow ~5–10 s).

---

# Overnight log: 2026-12-10 (branch `overnight/2026-12-10`)

Work done on the Windows PC while you slept, following `OVERNIGHT_HANDOFF.md`. Nothing here was
tested on a phone or glasses; CI (the "Build unsigned IPA" workflow) only proves it compiles and the unit tests pass. Last run on `8991e80`: build and tests both green.
The server-side scripts (hook, installer, setup script, QR code, `/context`) were tested on the PC
against a throwaway home folder and a second server on port 18791; your real `~/.claude` settings
and the running channel were not touched.

## How to install it

1. GitHub → Actions → **Build unsigned IPA** → Run workflow → branch **`overnight/2026-12-10`**, your
   Team ID. (Push builds use a placeholder Team ID; don't install those.)
2. Download the `ClaudeVision-ipa` artifact and sideload it with Sideloadly **over** the existing app
   (same Apple ID, don't delete it first, so settings and the glasses registration stay).
3. **Restart the PC's channel** (close the VisionClaude window, double-click the shortcut) after
   merging, so the server picks up `/context` and the `speak` field. The app still works with the
   old server; it just can't route by activity or get short spoken summaries.
4. If you like it, merge `overnight/2026-12-10` into `main` yourself. Nothing was pushed to `main`.

## What changed

| Commit | What | CI |
|---|---|---|
| `67fc73a` (main) | Task 0: main's battery redesign + settings backup compiled first try, no fixes needed | green |
| `13d6ccb` | Multiple hosts: hosts list, one connection per host, voice switching, routing, host chip | green |
| `fa46184` | Host setup script, activity hook, add-host link + QR, short spoken replies | green |
| `51ca958` | Snapshot policy, sound cues, follow-up window setting, main screen polish | green |
| `55d3871` | Voice approvals (answer Claude Code's Allow/Deny prompts from the phone) | green |
| `923baf2` | Unit tests + simulator test job in CI | green |
| `b4c8b3c` | Security: `/files/` (TTS audio, attachments) now needs the token | green |
| `fd13b0e` | Pause when the glasses come off; read the missed reply when they're back on | green |
| `ebbabb6` | Settings sections grouped in setup order | green |
| `a0fd0bd` | Mode instructions sent once per host session (fewer tokens) | green |

### Multiple hosts (Task 1)
- **Settings → Hosts** replaces the old Host/Port/Token fields. Your current server becomes a host
  called **"PC"** automatically (old settings are migrated, nothing to re-enter). Add the laptop with
  **Add Computer**. Swipe right on a host to make it the default (star), left to delete. Each row has
  a live green/red dot from the computer's `/health`.
- The app **connects to every host at once**. Replies from any host are spoken; when a reply comes
  from a different computer than the last one, it's prefixed with its name ("Laptop: …"), or a short
  per-host tone if the host sends ElevenLabs audio.
- **At connect**, the default host is used; if it's offline the app uses the first online one and
  says "PC is offline, using Laptop."
- **Voice commands** (handled on the phone, never sent to Claude):
  - "switch to the laptop" / "use the PC" → changes the current host;
  - "on the laptop, run the tests" / "ask the PC what changed" / "laptop: …" → just that question;
  - "no, the PC" → sends the last question again, to the PC.
  - Common mis-hearings are accepted ("lap top", "peace"/"p c" for PC, "mack" for Mac…).
- **Routing** of questions that name no host (in this order): a follow-up (within 10 min, or words
  like "that", "it", "keep going") goes to the same host as the last question; otherwise a clear
  keyword match with a host's recent activity (needs the activity hook); otherwise the current host,
  then the default.
- **Main screen**: a host chip next to the state pill (only with 2+ hosts) shows the current host
  with a status dot; tap it to pick another.
- **Transcript**: shows which host got/answered each message, and a thumbnail of the snapshot sent.
- **Robustness**: reconnects all hosts when the network changes (Wi-Fi ↔ cellular), retries offline
  hosts every 30 s, and stops blocking new questions after 90 s if a host is slow (its answer is
  still read out when it comes).
- **Add-host link**: `claudevision://add-host?name=…&host=…&port=…&token=…` (from `setup-host.ps1`,
  as a QR code) adds or updates a host, **after a confirmation alert**.

### Host setup (Task 1e)
- `ClaudeVision/channel/setup-host.ps1`: one command to set up a computer (Bun, Claude Code, session
  folder + `.mcp.json` + start script + desktop shortcut, token, Tailscale address, optional hook,
  optional QR code). `WINDOWS_PC_SETUP.md` now uses it.
- `ClaudeVision/channel/show-qr.ts`: dependency-free QR encoder (verified by decoding its output with
  jsQR in a scratch folder: 5/5 test strings, versions 1–10).

### Activity hook + routing (Task 1d)
- `ClaudeVision/channel/hooks/context-hook.ts` keeps `~/.claude/channels/visionclaude/context.json`
  (last 10 project folders, 20 edited files, first 200 chars of the last 5 prompts). The channel
  session's own folder (`visionclaude-session`) is ignored.
- `hooks/install-context-hook.ts` adds it to `~/.claude/settings.json` at user level (backs up the
  file, keeps your other hooks, `--remove` undoes it). **Not installed tonight**, as the handoff said.
- Server: `GET /context` (token required) serves the note. When routing picks a host by activity, the
  message starts with `[Context: working in <folder>]`, and the server's instructions tell Claude
  what that means.

### Voice polish (Task 2, so far)
- **Short spoken replies**: the reply tool has an optional `speak` field (a 1–3 sentence spoken
  version). The app reads `speak` aloud and shows the full `text`; ElevenLabs audio on the server is
  made from `speak` too. The server's instructions ask Claude to use it for long answers.
- Spoken text is cleaned of markdown, code blocks ("code on screen") and URLs before TTS.
- Fixed a race in `SpeechManager`: a finished or cancelled earlier utterance could mark a newer one
  as done, so the app started listening over a reply.
- **Snapshots: Always / Auto / Never** (Settings → Video Source). **Auto is the new default**: a
  picture goes only with questions that sound visual ("what's this", "read the label", "how many…")
  or when a camera mode (Mechanic, HVAC, Documents…) is on. The glasses camera is only warmed up
  for those. Pick Always for the old behaviour.
- Snapshots are downscaled to 1280 px on the longest side (fewer bytes and tokens, text still
  readable).
- **Sound cues** (Settings → Voice, on by default): rising notes = listening, a high blip = sent,
  falling notes = reply, low notes = error, and a soft tick every 3 s while Claude thinks.
- **Follow-up window** slider (5–30 s, default 10): how long after a reply you can talk without
  "Hey Claude".
- Main screen with the glasses: shows the glasses battery next to the source icon, and the last
  snapshot or "Double-tap the glasses to ask" instead of the old "Receiving stream..." spinner
  (the camera is off between questions, so there was never a stream to receive). The unused
  live-video view is gone; Frame Interval only shows for the iPhone camera.

### Voice approvals (from the Task 2 "investigate first" item)
- Claude Code **does** relay tool approvals to channels (documented: capability
  `experimental['claude/channel/permission']`, request `notifications/claude/channel/permission_request`,
  verdict `notifications/claude/channel/permission` with `allow`/`deny`; Claude Code 2.1.234+).
- Implemented, **off by default**: add `VISIONCLAUDE_PERMISSION_RELAY=1` to
  `%USERPROFILE%\.claude\channels\visionclaude\.env` and restart the channel. Then the phone says
  "PC wants to run a command: List files. Allow or deny?" and shows an Allow / Deny card with the
  tool's input. The computer's dialog stays open too; first answer wins; each answer covers one call.
- Safety: any "no"-type word is a deny; an approval must be short and not a question ("what does it
  do?" makes it ask again); only request ids Claude Code issued are answered, once; they expire
  after 10 minutes. Off by default because anyone with the token could then approve tool use.
- Tested on the PC with a fake Claude Code client (port 18791). Not tested with real Claude Code.

### Tests (Task 3)
- New `ClaudeVisionTests` target and a separate **test** job in the workflow (simulator), so a
  failing test never blocks the IPA. Covers host commands and routing, wake word, snapshot policy,
  spoken-text cleanup, approval answers, add-host links, host URLs, migrating old settings,
  default-host mirroring and the settings backup round trip.
- Wake-word matching moved into `Models/WakeWord.swift` so it can be tested. When the app is
  launched as the test host it skips the glasses toolkit, camera and mic.

### More polish
- **Glasses off = pause**: taking them off (with the glasses as the source) stops speech, listening
  and the camera. A reply that arrives meanwhile is kept (it's in the transcript) and read out,
  "While your glasses were off, …", when they go back on.
- **Settings** regrouped in setup order: connection + hosts, glasses + camera, voice + ElevenLabs,
  then modes and backup.
- **Fewer tokens per question**: the mode's full instructions are sent once per host session (and
  again after a reconnect, a mode change or Reset); otherwise just `[Mode: Name]`. The server tells
  Claude what the bare tag means, and that a message without a picture has no image to describe.

### Task 2 items skipped or changed, and why
- **Speak the first sentence early (latency):** not possible on this path. Claude's reply arrives as
  one `reply` tool call, not a stream, so there's no first sentence to start on. The `speak` field
  (short spoken version) is the practical win. With ElevenLabs on, the server waits for the audio
  before sending; Apple TTS starts at once.
- **`session.pause()` on doff:** not used. The toolkit's known issue (beta capabilities don't come
  back after a resume) would break glasses speech recognition after every doff. Stopping our own
  speech, listening and camera gets most of the battery saving without that risk.
- **100 KB WebSocket vs `/upload` threshold:** kept. A 1280 px snapshot at the default quality (0.85)
  is roughly 150–350 KB, so snapshots go through `/upload` (multipart, no base64 bloat); text and
  thumbnails go over the WebSocket. If you lower JPEG quality, small snapshots switch to the socket,
  which is fine.

### Security fix
- `/files/` (ElevenLabs audio of Claude's replies, files Claude attached) was served **before** the
  token check, so anyone who could reach the port and guess `tts-<milliseconds>.mp3` could fetch it.
  It now needs the token; the app adds `?token=` to those URLs. (Only matters with ElevenLabs on.)

## Decisions I made instead of asking

- **Task 0 needed no changes.** The first CI build of main's code (run 48490856125) passed as it was.
- Workflow: pushes that only change `.md` files no longer trigger a build (`paths-ignore`).
- The old single-host fields (`gatewayHost`, `gatewayPort`, `channelToken`) are kept and mirror the
  default host, so installing an older build over this one still finds the PC.
- Route-change announcements are done by prefixing the reply with the host's name rather than a
  separate "Asking the laptop" sentence, which would have raced the reply audio.
- "what's this" doesn't count as a follow-up (it's about the camera), "that"/"it" do.
- Gateway (REST) mode code is left in `ClaudeBridge` but the app no longer switches to it; it was
  never reachable from the UI.
- Add-host links always ask before adding, because a link could otherwise add a computer that
  receives your questions and photos.
- Snapshot mode defaults to **Auto** (battery); the old behaviour is one tap away (Always).
- Voice approvals are opt-in on each computer, not a phone setting, because the risk (anyone with
  the token approving tool use) is on the computer's side.
- The approval prompt is shown as a card on the main screen, not a modal alert, so it doesn't
  fight the voice flow.

## Morning test checklist

Hosts:
- [ ] Settings → Hosts shows **PC** with a green dot and the star. Questions still work as before.
- [ ] Add the laptop (after running `setup-host.ps1` there, scan its QR code with the iPhone camera,
      tap Add). Both dots green; the host chip appears on the main screen.
- [ ] "switch to the laptop" → spoken "Switched to Laptop."; chip shows Laptop; next question goes there.
- [ ] "on the PC, what folder are you in?" → answered by the PC, prefixed "PC: …".
- [ ] Ask something, then "no, the laptop" → same question answered by the laptop.
- [ ] Close the laptop's VisionClaude window: its dot goes red; questions routed there say it's offline.
- [ ] Turn Wi-Fi off/on (cellular ↔ Wi-Fi): the app reconnects within a few seconds.
- [ ] Transcript shows "You → Laptop", "Claude · PC" and a snapshot thumbnail on your questions.

Voice:
- [ ] Ask for something long ("list the files in this folder"): it should speak a short summary and
      show the full answer (needs the PC's channel restarted).
- [ ] Sound cues: double-tap → rising notes; after the question → blip; soft ticks while waiting;
      falling notes before the answer. Turn them off in Settings → Voice if they're annoying.
- [ ] Snapshots on Auto: "what's this?" sends a picture (thumbnail in the transcript); "what time is
      it?" doesn't. Mechanic mode always sends one.
- [ ] Main screen with glasses: battery % shows; the hint says "Double-tap the glasses to ask".
- [ ] Ask something long, take the glasses off while it's answering: speech stops. Put them back
      on: "While your glasses were off, …" is read out if a reply came in meanwhile.

Voice approvals (after adding `VISIONCLAUDE_PERMISSION_RELAY=1` to the PC's `.env` and restarting):
- [ ] Ask something that makes Claude run a command not on its allow list: the phone reads the
      request and shows the card. Say "allow": it runs. Next time say "no": it's denied.
- [ ] Answer on the PC instead: the card on the phone goes away when the reply arrives.

## Things you need to do

- **Restart the PC's channel** after merging (server changes).
- **Meta Wearables Developer Center:** if the double-tap or glasses speech recognition don't work,
  make sure the app's **Inputs**, **Speech** and **Voice Invocation** capabilities are enabled there
  (the toolkit refuses them otherwise; the app then falls back to the phone mic).
- **Laptop**: clone the repo, run `ClaudeVision\channel\setup-host.ps1 -Name Laptop`, start it with
  the shortcut, scan the QR code with the phone.
- **Activity hook** (optional, for routing by topic): on each computer run
  `bun ClaudeVision\channel\hooks\install-context-hook.ts`, then restart open Claude Code sessions.
- **Voice approvals** (optional): add `VISIONCLAUDE_PERMISSION_RELAY=1` to
  `%USERPROFILE%\.claude\channels\visionclaude\.env` on each computer you want it on, restart the
  channel. Needs Claude Code 2.1.234+ (`claude --version`; this PC has 2.1.341).
- Install the new IPA **and** restart the channel together: the new server wants the token for
  audio files, which the old app doesn't send (only matters with ElevenLabs on).

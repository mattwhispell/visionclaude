# Overnight log: 2026-12-10 (branch `overnight/2026-12-10`)

Work done on the Windows PC while you slept, following `OVERNIGHT_HANDOFF.md`. Nothing here was
tested on a phone or glasses; CI (the "Build unsigned IPA" workflow) only proves it compiles.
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
| next | Host setup script, activity hook, add-host link + QR, short spoken replies | see below |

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

## Things you need to do

- **Restart the PC's channel** after merging (server changes).
- **Laptop**: clone the repo, run `ClaudeVision\channel\setup-host.ps1 -Name Laptop`, start it with
  the shortcut, scan the QR code with the phone.
- **Activity hook** (optional, for routing by topic): on each computer run
  `bun ClaudeVision\channel\hooks\install-context-hook.ts`, then restart open Claude Code sessions.

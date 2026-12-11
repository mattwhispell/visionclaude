# Overnight handoff (2026-12-11 night): bug hunt + make the app more useful, working alone

For a Claude Code agent on the user's always-on Windows PC (Tailscale host `beast`). The user went
to bed. **Nobody will answer questions until morning.** Keep working until the usage limit stops
you, which will happen mid-task, so what's pushed must always be in a good state.
(The previous night's handoff is in git history: `git show a190d71:OVERNIGHT_HANDOFF.md`.)

Read `HANDOFF.md` for background (build pipeline, glasses toolkit, PC paths) and skim the top of
`OVERNIGHT_LOG.md`.

## Ground rules

1. **Don't disturb the live setup.** The channel session in `C:\Users\river\Desktop\VisionClaude\visionclaude-session`
   runs `ClaudeVision/channel/server.ts` from the main clone (`C:\Users\river\Desktop\VisionClaude\visionclaude`).
   Leave that clone on `main` and leave the running `claude`/`bun` processes alone. Work in a worktree:
   ```
   cd C:\Users\river\Desktop\VisionClaude\visionclaude
   git pull
   git worktree add ..\visionclaude-overnight overnight/2026-12-11-night
   ```
   (If `..\visionclaude-overnight` exists from an earlier night, remove it first:
   `git worktree remove --force ..\visionclaude-overnight`, after checking it has nothing unpushed.)
   To test server changes, run a second copy on another port:
   `VISIONCLAUDE_PORT=18791 bun ClaudeVision/channel/server.ts`, and stop it when done.
2. **Branch `overnight/2026-12-11-night` only.** Never push to `main`, never merge, never force-push.
   The user reviews and merges in the morning.
3. **Every push is compiled by CI.** "Build unsigned IPA" runs on each push to `main` and
   `overnight/**` (code changes only; `.md`-only pushes are skipped), builds with the user's Team ID
   and runs the unit tests. There's no Mac here, so CI is the only compiler. After each push, wait for
   the run and read the result. If it fails, fix it before starting anything new. Never leave the
   branch red.
4. **Small steps.** One feature or fix per commit, pushed as soon as it's done. End commit messages
   with the `Co-Authored-By` line your instructions give you.
5. **Log as you go** in `OVERNIGHT_LOG.md` (top section, for tonight): what you did, decisions made in
   place of asking, and a **morning test checklist** for the phone and glasses.
6. **Secrets.** Never print, commit or paste the channel token
   (`%USERPROFILE%\.claude\channels\visionclaude\.channel-token`). Don't send the user's personal
   details to outside services.
7. **No new paid services, no new dependencies.** Don't change the user's Claude settings.
8. **Settings compatibility:** `ClaudeConfig` is one Codable JSON blob. New fields must be Optional
   with a computed accessor (see `wakeWordSetting`), or old configs reset to defaults.
9. **Don't message the user's glasses** overnight (they're asleep).

### Checking CI (no `gh` needed; the repo is public)
```
curl -s "https://api.github.com/repos/mattwhispell/visionclaude/actions/runs?branch=overnight/2026-12-11-night&per_page=1"
curl -s "https://api.github.com/repos/mattwhispell/visionclaude/actions/runs/<run id>/jobs"
curl -s "https://api.github.com/repos/mattwhispell/visionclaude/check-runs/<job id>/annotations"
```
The last one gives compile errors (`error:` lines become annotations). Unauthenticated calls: 60 an
hour. A build takes about 10–15 minutes: poll every 3–4 minutes and work on the next item meanwhile.

## What's already on the branch (from the laptop, this evening)

- **Barge-in** (`Models/BargeIn.swift`, `SessionViewModel` "Barge-in" section): while a reply plays
  and speech recognition runs on the glasses, the glasses keep listening. "stop", "wait", "hold on",
  "Hey Claude, …" etc. cut the reply off; other talk is ignored (the user may be talking to a friend),
  and phrases that appear in the reply itself (its echo) don't count.
- **End the conversation by voice:** "okay, that's good", "that's enough", "thanks", "stop", "never
  mind" end listening with no follow-up window. "Wait" / "hold on" only pause and keep listening.
- Barge-in restarts the glasses recognizer after a non-interrupting final result and every ~50 s
  (it stops by itself after about a minute).
- The workflow builds `overnight/**` on push again.
- **CI:** a manual run of the barge-in code on the *old* base (branch `barge-in`, before the rebase onto
  `a190d71`) succeeded: https://github.com/mattwhispell/visionclaude/actions/runs/48721422787 .
  The rebased branch's own runs were still pending at handoff. Your first job is to make sure it's green.
  The regexes in `BargeIn.swift` were checked in Node against the cases in
  `ClaudeVisionTests/VoiceParsingTests.swift` (`BargeInTests`), but the Swift was never compiled.

## Task 0: get the branch green

Check CI for the latest commit. Fix compile errors and failing tests first.

## Task 1 (top priority, user-reported): "switch to the PC" doesn't stick

The user said "switch to the PC". The app spoke "Switched to PC" and showed the PC as current, but
the next questions still went to the **laptop**. Likely cause (check it): `HostRouting.route`
(`Models/HostRouting.swift`) runs step 2, the **activity match** against each host's context note,
*before* falling back to the current host. So when the laptop's recent activity matches the
question's keywords, it overrides the host the user just picked. Then `lastQuestionHostId` becomes
the laptop and the follow-up rule (step 1) keeps everything there for 10 minutes.
Fix idea: an explicit choice (`switch to …`, tapping the host chip) should beat activity matching.
E.g. pass a flag or timestamp "current host chosen explicitly" into `route` and skip step 2 while
it holds, at least until the user names another host. Add a test to `HostRoutingTests.swift` that
reproduces it (laptop's context matches the question, current = PC after a switch → routes to PC).
Also check the voice "switch" path and the chip tap path both set the same state, and that a reply
from the laptop arriving after the switch doesn't move things back.

## Task 1b: bug hunt

The user asked: "look for bugs, work on stuff in the app, find things you can make better, be
proactive and creative". Read `SessionViewModel.swift`, `RayBanManager.swift`, `SpeechManager.swift`,
`HostManager.swift`, `ClaudeBridge.swift` and `channel/server.ts` looking for:
- stuck states: deaf when the user expects listening, or listening (battery) when nobody wants it;
- races between speech end, "Yeah?" prompt, barge-in and the 1 s listener watchdog;
- leaks (e.g. `observeSpeechCompletion` adds a subscription to `cancellables` per reply and never
  removes it);
- known small one: `interruptSpeaking()` (the tap-to-interrupt button) calls `stopSpeaking()` while
  `state == .speaking`, so `replyFinished()` also starts listening, then it starts again 0.3 s later.
  Setting `state = .listening` first (as `bargeIn()` does) avoids the double start.
Fix real bugs, one commit each, with a test when the logic is pure.

## Task 2: make the app more useful (pick by value; log what you did and skipped)

Ideas from tonight's conversation, best first:
1. **"Repeat that" / "say that again" / "what did you say"**: replay the last spoken reply locally,
   no round trip to Claude. Keep the last spoken text; answer with local TTS and barge-in. Pure
   matcher in `BargeIn.swift` (or a new small file) + tests. Whole-utterance only, like the end phrases.
2. **Blur check:** if a snapshot is too blurry (e.g. variance of a Laplacian on a downscaled
   grayscale copy, below a threshold), retake once before sending. The user's glasses photos are
   often shaky.
3. **"Shorter" / "more detail"** follow-ups: recognize them locally and send a clear instruction
   ("Answer again, shorter.") to the same host.
4. Anything else you find that makes hands-free use smoother. Be creative but keep each change
   small, safe and tested.

## Morning summary

Before the limit, keep the top of `OVERNIGHT_LOG.md` current: what's done, what's half done, and
the test checklist. The user installs from the latest green run's `ClaudeVision-ipa` artifact.

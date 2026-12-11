import XCTest
@testable import ClaudeVision

final class WakeWordTests: XCTestCase {
    func testCommandAfterWakeWord() {
        XCTAssertEqual(WakeWord.command(in: "Hey Claude, what's this?"), "what's this?")
        XCTAssertEqual(WakeWord.command(in: "hey cloud read the label"), "read the label")
        XCTAssertEqual(WakeWord.command(in: "okay clawed, run the tests"), "run the tests")
    }

    func testBareWakeWord() {
        XCTAssertEqual(WakeWord.command(in: "Hey Claude"), "")
        XCTAssertEqual(WakeWord.command(in: "hey claude!"), "")
    }

    func testNoWakeWord() {
        XCTAssertNil(WakeWord.command(in: "what's the weather"))
        XCTAssertNil(WakeWord.command(in: "hey claudette how are you"))
        XCTAssertFalse(WakeWord.matches("I told Claude about it"))
        XCTAssertTrue(WakeWord.matches("so, hey Claude"))
    }
}

final class SnapshotPolicyTests: XCTestCase {
    func testVisualQuestions() {
        XCTAssertTrue(SnapshotPolicy.looksVisual("what's this"))
        XCTAssertTrue(SnapshotPolicy.looksVisual("Read the label for me"))
        XCTAssertTrue(SnapshotPolicy.looksVisual("how many screws are left"))
        XCTAssertTrue(SnapshotPolicy.looksVisual("what kind of plant is that"))
    }

    func testRememberWhereIPutThis() {
        XCTAssertTrue(SnapshotPolicy.looksVisual("Remember I left my keys in the kitchen drawer"))
        XCTAssertTrue(SnapshotPolicy.looksVisual("remember where I parked"))
        XCTAssertTrue(SnapshotPolicy.looksVisual("I'm putting the passport in the safe"))
        XCTAssertFalse(SnapshotPolicy.looksVisual("remind me to call mom"))
    }

    func testNonVisualQuestions() {
        XCTAssertFalse(SnapshotPolicy.looksVisual("run the tests on the laptop"))
        XCTAssertFalse(SnapshotPolicy.looksVisual("what's the weather tomorrow"))
        XCTAssertFalse(SnapshotPolicy.looksVisual("commit and push"))
    }

    func testModes() {
        XCTAssertTrue(SnapshotPolicy.wantsSnapshot(question: "run tests", modeId: "mechanic", setting: .auto))
        XCTAssertFalse(SnapshotPolicy.wantsSnapshot(question: "run tests", modeId: "general", setting: .auto))
        XCTAssertTrue(SnapshotPolicy.wantsSnapshot(question: "run tests", modeId: "general", setting: .always))
        XCTAssertFalse(SnapshotPolicy.wantsSnapshot(question: "what's this", modeId: "mechanic", setting: .never))
    }
}

final class SpokenTextTests: XCTestCase {
    func testMarkdownStripped() {
        XCTAssertEqual(SpokenText.clean("**Done.** Run `npm test` now."), "Done. Run npm test now.")
        XCTAssertEqual(SpokenText.clean("# Title\nBody"), "Title. Body")
        XCTAssertEqual(SpokenText.clean("- one\n- two"), "one. two")
    }

    func testLinks() {
        XCTAssertEqual(SpokenText.clean("See https://example.com/docs for more"), "See a link for more")
        XCTAssertEqual(SpokenText.clean("Use [the docs](https://x.y/z) please"), "Use the docs please")
    }

    func testCodeBlocksNotRead() {
        let spoken = SpokenText.clean("Here:\n```swift\nlet x = 1\n```\nDone")
        XCTAssertTrue(spoken.contains("(code on screen)"))
        XCTAssertFalse(spoken.contains("let x"))
        XCTAssertFalse(spoken.contains("`"))
    }

    func testPlainTextUnchanged() {
        XCTAssertEqual(SpokenText.clean("It's a silver MacBook Pro."), "It's a silver MacBook Pro.")
    }
}

final class PermissionVoiceTests: XCTestCase {
    func testAllow() {
        for answer in ["yes", "Yes please", "allow it", "go ahead", "okay", "sure, do it"] {
            XCTAssertEqual(PermissionVoice.verdict(for: answer), .allow, answer)
        }
    }

    func testDeny() {
        for answer in ["no", "Deny", "no, don't allow that", "stop", "yes no", "wait"] {
            XCTAssertEqual(PermissionVoice.verdict(for: answer), .deny, answer)
        }
    }

    func testUnclearAsksAgain() {
        for answer in ["", "hmm", "what does it do", "okay what is it", "yes I think that is probably the right thing"] {
            XCTAssertNil(PermissionVoice.verdict(for: answer), answer)
        }
    }

    func testSpokenPrompt() {
        let request = PermissionRequest(requestId: "abcde", toolName: "Bash", description: "List files", inputPreview: "{}")
        XCTAssertEqual(PermissionVoice.spokenPrompt(request, hostName: "PC"), "PC wants to run a command: List files. Allow or deny?")
        let bare = PermissionRequest(requestId: "abcde", toolName: "Write", description: "", inputPreview: "")
        XCTAssertEqual(PermissionVoice.spokenPrompt(bare, hostName: nil), "Claude wants to create a file. Allow or deny?")
    }

    func testToolPhrases() {
        XCTAssertEqual(PermissionVoice.toolPhrase("Edit"), "edit a file")
        XCTAssertEqual(PermissionVoice.toolPhrase("mcp__github__create_issue"), "use github")
        XCTAssertEqual(PermissionVoice.toolPhrase("mcp__claude-in-chrome__navigate"), "use claude in chrome")
        XCTAssertEqual(PermissionVoice.toolPhrase("Glob"), "use Glob")
    }

    func testRequestFromJSON() {
        let request = PermissionRequest(json: ["type": "permission", "request_id": "abcde", "tool_name": "Bash",
                                               "description": "List files", "input_preview": "{\"command\": \"ls\"}"])
        XCTAssertEqual(request?.requestId, "abcde")
        XCTAssertEqual(request?.toolName, "Bash")
        XCTAssertNil(PermissionRequest(json: ["type": "permission"]))
    }
}

final class BargeInTests: XCTestCase {
    let reply = "The build finished and all twelve tests passed."

    func testClearInterruptions() {
        XCTAssertTrue(BargeIn.shouldInterrupt(heard: "stop", speaking: reply, isFinal: false))
        XCTAssertTrue(BargeIn.shouldInterrupt(heard: "okay that's enough", speaking: reply, isFinal: false))
        XCTAssertTrue(BargeIn.shouldInterrupt(heard: "hold on a second", speaking: reply, isFinal: false))
        XCTAssertTrue(BargeIn.shouldInterrupt(heard: "Hey Claude, what about the laptop", speaking: reply, isFinal: false))
        XCTAssertTrue(BargeIn.shouldInterrupt(heard: "Okay, that's good.", speaking: reply, isFinal: true))
    }

    func testOtherTalkIsIgnored() {
        XCTAssertFalse(BargeIn.shouldInterrupt(heard: "yeah I'll grab coffee later", speaking: reply, isFinal: true))
        XCTAssertFalse(BargeIn.shouldInterrupt(heard: "the build finished and all", speaking: reply, isFinal: true)) // its own echo
        XCTAssertFalse(BargeIn.shouldInterrupt(heard: "that's good", speaking: reply, isFinal: false)) // "…coffee" may follow
        XCTAssertFalse(BargeIn.shouldInterrupt(heard: "thanks for the coffee", speaking: reply, isFinal: true))
    }

    func testEchoOfAStopWordIsIgnored() {
        let speaking = "Wait for the upload, then press stop."
        XCTAssertFalse(BargeIn.shouldInterrupt(heard: "wait for the upload", speaking: speaking, isFinal: true))
        XCTAssertTrue(BargeIn.shouldInterrupt(heard: "stop", speaking: "That one is unstoppable.", isFinal: false))
    }

    func testIntent() {
        XCTAssertEqual(BargeIn.intent("Okay, that's good. That's enough."), .end)
        XCTAssertEqual(BargeIn.intent("Stop."), .end)
        XCTAssertEqual(BargeIn.intent("thanks Claude"), .end)
        XCTAssertEqual(BargeIn.intent("never mind"), .end)
        XCTAssertEqual(BargeIn.intent("okay, wait please"), .pause)
        XCTAssertEqual(BargeIn.intent("hold on a second"), .pause)
        XCTAssertNil(BargeIn.intent("okay"))
        XCTAssertNil(BargeIn.intent("wait, what was the second one?"))
        XCTAssertNil(BargeIn.intent("stop the server on the PC"))
        XCTAssertNil(BargeIn.intent("that's good, now run the tests"))
    }
}

final class ReplyCommandTests: XCTestCase {
    func testRepeat() {
        for text in ["Repeat that", "say that again", "Sorry, what did you say?", "what was that",
                     "can you repeat that please", "I didn't catch that", "Come again?", "wait, say that again",
                     "one more time", "pardon?"] {
            XCTAssertEqual(ReplyCommand.parse(text), .repeatLast, text)
        }
    }

    func testShorterAndMoreDetail() {
        XCTAssertEqual(ReplyCommand.parse("shorter"), .shorter)
        XCTAssertEqual(ReplyCommand.parse("That's too long."), .shorter)
        XCTAssertEqual(ReplyCommand.parse("give me the short version"), .shorter)
        XCTAssertEqual(ReplyCommand.parse("TL;DR"), .shorter)
        XCTAssertEqual(ReplyCommand.parse("Tell me more"), .moreDetail)
        XCTAssertEqual(ReplyCommand.parse("can you go into more detail"), nil) // not a whole-phrase match: Claude handles it
        XCTAssertEqual(ReplyCommand.parse("more detail please"), .moreDetail)
        XCTAssertEqual(ReplyCommand.parse("elaborate on that"), .moreDetail)
    }

    func testQuestionsAreNotCommands() {
        for text in ["what was that sign", "repeat the last command in the terminal", "make the font shorter",
                     "what's this", "tell me more about the laptop's battery", "how long is the drive", ""] {
            XCTAssertNil(ReplyCommand.parse(text), text)
        }
    }
}


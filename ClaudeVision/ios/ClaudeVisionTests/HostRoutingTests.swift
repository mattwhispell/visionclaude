import XCTest
@testable import ClaudeVision

final class HostRoutingTests: XCTestCase {
    let pc = HostConfig(name: "PC", host: "100.84.175.4")
    let laptop = HostConfig(name: "Laptop", host: "laptop.tail1234.ts.net")
    var hosts: [HostConfig] { [pc, laptop] }

    // MARK: - parseCommand

    func testSwitchTo() {
        XCTAssertEqual(HostRouting.parseCommand("switch to the laptop", hosts: hosts), .switchTo(laptop.id))
        XCTAssertEqual(HostRouting.parseCommand("Use the PC please", hosts: hosts), .switchTo(pc.id))
        XCTAssertEqual(HostRouting.parseCommand("switch back to the P.C.", hosts: hosts), .switchTo(pc.id))
    }

    func testSwitchToMisheard() {
        XCTAssertEqual(HostRouting.parseCommand("switch to the lap top", hosts: hosts), .switchTo(laptop.id))
        XCTAssertEqual(HostRouting.parseCommand("use the peace", hosts: hosts), .switchTo(pc.id))
    }

    func testAskOneHost() {
        XCTAssertEqual(HostRouting.parseCommand("on the laptop, run the tests", hosts: hosts), .ask(laptop.id, "run the tests"))
        XCTAssertEqual(HostRouting.parseCommand("ask the PC what changed", hosts: hosts), .ask(pc.id, "what changed"))
        XCTAssertEqual(HostRouting.parseCommand("Laptop: run the tests", hosts: hosts), .ask(laptop.id, "run the tests"))
        XCTAssertEqual(HostRouting.parseCommand("tell the laptop to commit", hosts: hosts), .ask(laptop.id, "commit"))
    }

    func testResendLast() {
        XCTAssertEqual(HostRouting.parseCommand("no, the PC", hosts: hosts), .resendLast(pc.id))
        XCTAssertEqual(HostRouting.parseCommand("No I meant the laptop", hosts: hosts), .resendLast(laptop.id))
    }

    func testOrdinaryQuestionsAreNotCommands() {
        XCTAssertNil(HostRouting.parseCommand("what's on the screen", hosts: hosts))
        XCTAssertNil(HostRouting.parseCommand("turn on the lights", hosts: hosts))
        XCTAssertNil(HostRouting.parseCommand("no idea what that is", hosts: hosts))
        XCTAssertNil(HostRouting.parseCommand("use a bigger font", hosts: hosts))
        XCTAssertNil(HostRouting.parseCommand("switch to the PC", hosts: []))
    }

    // MARK: - route

    func testFollowUpGoesToLastHost() {
        let now = Date()
        let decision = HostRouting.route(
            question: "and the next step?", hosts: hosts, online: [pc.id, laptop.id], contexts: [:],
            lastHostId: laptop.id, lastAskedAt: now.addingTimeInterval(-60),
            currentHostId: pc.id, defaultHostId: pc.id, now: now)
        XCTAssertEqual(decision, RouteDecision(hostId: laptop.id, reason: .followUp))
    }

    func testFollowUpWordsAfterALongGap() {
        let now = Date()
        let decision = HostRouting.route(
            question: "what about that error", hosts: hosts, online: [pc.id, laptop.id], contexts: [:],
            lastHostId: laptop.id, lastAskedAt: now.addingTimeInterval(-3600),
            currentHostId: pc.id, defaultHostId: pc.id, now: now)
        XCTAssertEqual(decision?.hostId, laptop.id)
        XCTAssertEqual(decision?.reason, .followUp)
    }

    func testThisIsNotAFollowUpWord() {
        XCTAssertFalse(HostRouting.isFollowUp("what's this"))
        XCTAssertTrue(HostRouting.isFollowUp("try that again"))
    }

    func testContextMatch() {
        let project = "C:/Users/me/code/visionclaude"
        let laptopNote = HostContext(
            projects: [.init(path: project)],
            files: nil,
            prompts: [.init(text: "fix the routing bug in HostRouting", cwd: project)])
        let decision = HostRouting.route(
            question: "run the visionclaude tests", hosts: hosts, online: [pc.id, laptop.id],
            contexts: [laptop.id: laptopNote, pc.id: .empty],
            lastHostId: nil, lastAskedAt: nil, currentHostId: pc.id, defaultHostId: pc.id)
        XCTAssertEqual(decision, RouteDecision(hostId: laptop.id, reason: .context, projectPath: project))
    }

    /// "switch to the PC" must stick even when the laptop's recent activity matches the question.
    func testChosenHostBeatsActivityMatch() {
        let project = "C:/Users/me/code/visionclaude"
        let laptopNote = HostContext(
            projects: [.init(path: project)],
            files: nil,
            prompts: [.init(text: "fix the routing bug in HostRouting", cwd: project)])
        let decision = HostRouting.route(
            question: "run the visionclaude tests", hosts: hosts, online: [pc.id, laptop.id],
            contexts: [laptop.id: laptopNote, pc.id: .empty],
            lastHostId: nil, lastAskedAt: nil, currentHostId: pc.id, currentChosen: true, defaultHostId: pc.id)
        XCTAssertEqual(decision, RouteDecision(hostId: pc.id, reason: .current))
    }

    /// A chosen host that's offline doesn't block the activity match.
    func testOfflineChosenHostStillAllowsActivityMatch() {
        let project = "C:/Users/me/code/visionclaude"
        let laptopNote = HostContext(projects: [.init(path: project)], files: nil, prompts: nil)
        let mac = HostConfig(name: "Mac", host: "mac.local")
        let decision = HostRouting.route(
            question: "run the visionclaude tests", hosts: hosts + [mac], online: [laptop.id, mac.id],
            contexts: [laptop.id: laptopNote],
            lastHostId: nil, lastAskedAt: nil, currentHostId: pc.id, currentChosen: true, defaultHostId: pc.id)
        XCTAssertEqual(decision?.hostId, laptop.id)
        XCTAssertEqual(decision?.reason, .context)
    }

    /// Work from days ago doesn't pull a question away from the current host.
    func testStaleActivityIsIgnored() {
        let now = HostContext.parseDate("2026-12-11T05:00:00.000Z")!
        let project = "C:/Users/me/code/visionclaude"
        let laptopNote = HostContext(
            projects: [.init(path: project, lastActive: "2026-12-07T05:00:00.000Z")],
            files: nil,
            prompts: [.init(text: "fix the visionclaude tests", cwd: project, at: "2026-12-07T05:00:00Z")])
        let decision = HostRouting.route(
            question: "run the visionclaude tests", hosts: hosts, online: [pc.id, laptop.id],
            contexts: [laptop.id: laptopNote], lastHostId: nil, lastAskedAt: nil,
            currentHostId: pc.id, defaultHostId: pc.id, now: now)
        XCTAssertEqual(decision, RouteDecision(hostId: pc.id, reason: .current))

        let fresh = HostContext(projects: [.init(path: project, lastActive: "2026-12-11T04:30:00.000Z")], files: nil, prompts: nil)
        XCTAssertEqual(HostRouting.route(
            question: "run the visionclaude tests", hosts: hosts, online: [pc.id, laptop.id],
            contexts: [laptop.id: fresh], lastHostId: nil, lastAskedAt: nil,
            currentHostId: pc.id, defaultHostId: pc.id, now: now)?.hostId, laptop.id)
    }

    func testNoMatchUsesCurrentHost() {
        let decision = HostRouting.route(
            question: "what time is it", hosts: hosts, online: [pc.id, laptop.id], contexts: [:],
            lastHostId: nil, lastAskedAt: nil, currentHostId: laptop.id, defaultHostId: pc.id)
        XCTAssertEqual(decision, RouteDecision(hostId: laptop.id, reason: .current))
    }

    func testOfflineCurrentFallsBackToDefault() {
        let decision = HostRouting.route(
            question: "hello", hosts: hosts, online: [pc.id], contexts: [:],
            lastHostId: nil, lastAskedAt: nil, currentHostId: laptop.id, defaultHostId: pc.id)
        XCTAssertEqual(decision, RouteDecision(hostId: pc.id, reason: .fallback))
    }

    func testNothingOnlineKeepsTheChosenHost() {
        let decision = HostRouting.route(
            question: "hello", hosts: hosts, online: [], contexts: [:],
            lastHostId: nil, lastAskedAt: nil, currentHostId: laptop.id, defaultHostId: pc.id)
        XCTAssertEqual(decision?.hostId, laptop.id)
        XCTAssertNil(HostRouting.route(
            question: "hello", hosts: [], online: [], contexts: [:],
            lastHostId: nil, lastAskedAt: nil, currentHostId: nil, defaultHostId: nil))
    }

    func testNamedHostBeatsFollowUp() {
        let now = Date()
        let decision = HostRouting.route(
            question: "Switch to the laptop and try to fix that issue on there", hosts: hosts,
            online: [pc.id, laptop.id], contexts: [:],
            lastHostId: pc.id, lastAskedAt: now.addingTimeInterval(-30),
            currentHostId: pc.id, defaultHostId: pc.id, now: now)
        XCTAssertEqual(decision, RouteDecision(hostId: laptop.id, reason: .explicit))
    }

    func testNamedHostSpellings() {
        XCTAssertEqual(HostRouting.mentionedHost(in: "why is the P.C. so slow", hosts: hosts)?.id, pc.id)
        XCTAssertEqual(HostRouting.mentionedHost(in: "open the lap top browser", hosts: hosts)?.id, laptop.id)
    }

    func testNamedHostIgnoresLooseMishearingsAndAmbiguity() {
        XCTAssertNil(HostRouting.mentionedHost(in: "read this piece of paper", hosts: hosts))
        XCTAssertNil(HostRouting.mentionedHost(in: "I think it's on the PC, not the laptop", hosts: hosts))
        XCTAssertNil(HostRouting.mentionedHost(in: "what's on the screen", hosts: hosts))
    }

    func testStatusCommand() {
        XCTAssertEqual(HostRouting.parseCommand("Which computer am I on?", hosts: hosts), .status)
        XCTAssertEqual(HostRouting.parseCommand("who am I talking to", hosts: hosts), .status)
        XCTAssertNil(HostRouting.parseCommand("which computer should I buy", hosts: hosts))
    }

    func testStatusSentence() {
        XCTAssertEqual(HostRouting.statusSentence(current: pc, hosts: hosts, online: [pc.id, laptop.id]),
                       "You're talking to PC. Laptop is online too.")
        XCTAssertEqual(HostRouting.statusSentence(current: pc, hosts: hosts, online: [laptop.id]),
                       "You're set to PC, but it's offline. Laptop is online too.")
        XCTAssertEqual(HostRouting.statusSentence(current: laptop, hosts: hosts, online: [laptop.id]),
                       "You're talking to Laptop. PC is offline.")
        XCTAssertEqual(HostRouting.statusSentence(current: nil, hosts: [], online: []), "No computer is set up yet.")
    }

    func testNormalize() {
        XCTAssertEqual(HostRouting.normalize("On the P.C., run it!"), "on the p c run it")
    }
}

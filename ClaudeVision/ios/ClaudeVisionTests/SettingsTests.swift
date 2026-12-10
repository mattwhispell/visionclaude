import XCTest
@testable import ClaudeVision

final class AddHostLinkTests: XCTestCase {
    func testFullLink() throws {
        let url = try XCTUnwrap(URL(string: "claudevision://add-host?name=Laptop&host=100.1.2.3&port=18791&token=abc123"))
        let host = try XCTUnwrap(HostConfig.fromAddHostLink(url))
        XCTAssertEqual(host.name, "Laptop")
        XCTAssertEqual(host.host, "100.1.2.3")
        XCTAssertEqual(host.port, 18791)
        XCTAssertEqual(host.token, "abc123")
    }

    func testDefaults() throws {
        let url = try XCTUnwrap(URL(string: "claudevision://add-host?name=My%20Laptop&host=laptop.tail1234.ts.net"))
        let host = try XCTUnwrap(HostConfig.fromAddHostLink(url))
        XCTAssertEqual(host.name, "My Laptop")
        XCTAssertEqual(host.port, HostConfig.defaultPort)
        XCTAssertEqual(host.token, "")
        let unnamed = try XCTUnwrap(HostConfig.fromAddHostLink(XCTUnwrap(URL(string: "claudevision://add-host?host=beast"))))
        XCTAssertEqual(unnamed.name, "beast")
    }

    func testRejected() throws {
        for link in [
            "claudevision://add-host?name=X",                 // no address
            "claudevision://add-host?host=x&port=99999",      // bad port
            "https://add-host?host=x",                        // wrong scheme
            "claudevision://something-else?host=x",           // wrong action
        ] {
            XCTAssertNil(HostConfig.fromAddHostLink(try XCTUnwrap(URL(string: link))), link)
        }
    }

    func testURLs() {
        let host = HostConfig(name: "PC", host: "100.1.2.3", port: 18790, token: "t0k")
        XCTAssertEqual(host.healthURL.absoluteString, "http://100.1.2.3:18790/health")
        XCTAssertEqual(host.wsURL.absoluteString, "ws://100.1.2.3:18790/ws?token=t0k")
        XCTAssertEqual(host.fileURL("/files/tts-1.mp3")?.absoluteString, "http://100.1.2.3:18790/files/tts-1.mp3?token=t0k")
        let open = HostConfig(name: "PC", host: "100.1.2.3")
        XCTAssertEqual(open.fileURL("/files/a.mp3")?.absoluteString, "http://100.1.2.3:18790/files/a.mp3")
        XCTAssertEqual(host.authorizedRequest(host.contextURL).value(forHTTPHeaderField: "Authorization"), "Bearer t0k")
    }
}

final class ClaudeConfigTests: XCTestCase {
    /// A config saved by a build from before hosts and the newer settings existed.
    let oldJSON = """
    {"gatewayHost":"beast","gatewayPort":18790,"videoFrameInterval":1,"videoJPEGQuality":0.85,
     "speechPauseThreshold":1.5,"elevenLabsAPIKey":"","elevenLabsVoiceId":"x","channelToken":"tok"}
    """

    func testOldConfigBecomesOneHost() throws {
        let config = try JSONDecoder().decode(ClaudeConfig.self, from: Data(oldJSON.utf8))
        XCTAssertEqual(config.hosts.count, 1)
        XCTAssertEqual(config.hosts[0].id, ClaudeConfig.legacyHostId)
        XCTAssertEqual(config.hosts[0].name, "PC")
        XCTAssertEqual(config.hosts[0].host, "beast")
        XCTAssertEqual(config.hosts[0].token, "tok")
        XCTAssertEqual(config.defaultHostId, ClaudeConfig.legacyHostId)
        // Newer settings get their defaults.
        XCTAssertEqual(config.snapshotMode, .auto)
        XCTAssertEqual(config.followUpWindow, 10)
        XCTAssertTrue(config.soundCuesEnabled)
        XCTAssertFalse(config.wakeWordEnabled)
    }

    func testDefaultHostIsMirroredIntoOldFields() throws {
        var config = try JSONDecoder().decode(ClaudeConfig.self, from: Data(oldJSON.utf8))
        let laptop = HostConfig(name: "Laptop", host: "laptop.ts.net", port: 18791, token: "lap")
        config.hosts = config.hosts + [laptop]
        config.defaultHostId = laptop.id
        XCTAssertEqual(config.gatewayHost, "laptop.ts.net")
        XCTAssertEqual(config.gatewayPort, 18791)
        XCTAssertEqual(config.channelToken, "lap")

        // Deleting the default host moves the star to the remaining one.
        config.hosts = config.hosts.filter { $0.id != laptop.id }
        XCTAssertEqual(config.defaultHostId, ClaudeConfig.legacyHostId)
        XCTAssertEqual(config.gatewayHost, "beast")
    }

    func testRoundTrip() throws {
        var config = ClaudeConfig()
        config.hosts = [HostConfig(name: "PC", host: "a"), HostConfig(name: "Laptop", host: "b")]
        config.snapshotMode = .never
        config.followUpWindow = 20
        config.soundCuesEnabled = false
        let decoded = try JSONDecoder().decode(ClaudeConfig.self, from: JSONEncoder().encode(config))
        XCTAssertEqual(decoded.hosts, config.hosts)
        XCTAssertEqual(decoded.defaultHostId, config.defaultHostId)
        XCTAssertEqual(decoded.snapshotMode, .never)
        XCTAssertEqual(decoded.followUpWindow, 20)
        XCTAssertFalse(decoded.soundCuesEnabled)
    }
}

final class SettingsBackupTests: XCTestCase {
    private let keys = ["ClaudeConfig", "VisionClaude_CustomModes", "VisionClaude_HiddenBuiltInModes", "VisionClaude_ActiveModeId"]
    private var saved: [String: Any] = [:]

    override func setUp() {
        super.setUp()
        for key in keys { saved[key] = UserDefaults.standard.object(forKey: key) }
    }

    override func tearDown() {
        for key in keys {
            if let value = saved[key] { UserDefaults.standard.set(value, forKey: key) }
            else { UserDefaults.standard.removeObject(forKey: key) }
        }
        super.tearDown()
    }

    func testExportRestoreRoundTrip() throws {
        var config = ClaudeConfig()
        config.hosts = [HostConfig(name: "Backup test", host: "10.0.0.9", token: "secret")]
        config.save()
        UserDefaults.standard.set("mechanic", forKey: "VisionClaude_ActiveModeId")
        let backup = try XCTUnwrap(SettingsBackup.export())

        UserDefaults.standard.removeObject(forKey: "ClaudeConfig")
        UserDefaults.standard.set("general", forKey: "VisionClaude_ActiveModeId")
        XCTAssertTrue(SettingsBackup.restore(backup))

        XCTAssertEqual(ClaudeConfig.load().hosts.first?.name, "Backup test")
        XCTAssertEqual(ClaudeConfig.load().hosts.first?.token, "secret")
        XCTAssertEqual(UserDefaults.standard.string(forKey: "VisionClaude_ActiveModeId"), "mechanic")
    }

    func testRejectsOtherFiles() {
        XCTAssertFalse(SettingsBackup.restore(Data("not a backup".utf8)))
        let otherPlist = try? PropertyListSerialization.data(fromPropertyList: ["hello": "world"], format: .xml, options: 0)
        XCTAssertFalse(SettingsBackup.restore(otherPlist ?? Data()))
    }
}

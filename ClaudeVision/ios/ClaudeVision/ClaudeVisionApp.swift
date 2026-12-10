import SwiftUI
import MWDATCore

@main
struct ClaudeVisionApp: App {
    @Environment(\.scenePhase) private var scenePhase

    /// Unit tests launch the app as their host: skip the glasses toolkit, camera and mic.
    private static let isRunningTests = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil

    init() {
        guard !Self.isRunningTests else { return }
        // Before anything reads settings: bring them back after a delete-and-reinstall.
        SettingsBackup.restoreFromKeychainIfFreshInstall()
        do {
            try Wearables.configure()
            print("[App] DAT SDK configured")
        } catch {
            print("[App] DAT SDK configuration failed: \(error)")
        }
    }

    var body: some Scene {
        WindowGroup {
            if Self.isRunningTests {
                Color.black
            } else {
                mainView
            }
        }
    }

    private var mainView: some View {
            ContentView()
                .preferredColorScheme(.dark)
                .onChange(of: scenePhase) { _, phase in
                    if phase == .background { SettingsBackup.saveToKeychain() }
                }
                .onOpenURL { url in
                    // "Add this computer" link from setup-host.ps1 (ContentView asks first).
                    if HostConfig.fromAddHostLink(url) != nil {
                        NotificationCenter.default.post(name: .addHostLink, object: url)
                        return
                    }
                    // Handle Meta AI callback after registration/permission
                    guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
                          components.queryItems?.contains(where: { $0.name == "metaWearablesAction" }) == true
                    else {
                        return // Not a DAT SDK callback
                    }

                    print("[App] Received DAT SDK callback: \(url)")
                    Task {
                        do {
                            _ = try await Wearables.shared.handleUrl(url)
                            print("[App] DAT SDK URL handled successfully")
                        } catch {
                            print("[App] DAT SDK URL error: \(error)")
                        }
                    }
                }
    }
}

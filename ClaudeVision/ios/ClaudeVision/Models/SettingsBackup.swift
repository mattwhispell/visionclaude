import Foundation
import Security

/// Copies the app's settings (server, tokens, voice, custom modes) out of UserDefaults so they
/// survive deleting and reinstalling the app:
/// - automatically, into the Keychain (iOS keeps Keychain items after an app is deleted, as long
///   as the reinstall is signed with the same Apple ID), restored on a fresh install;
/// - by hand, as a file saved to and loaded from the Files app.
enum SettingsBackup {
    /// Only our own settings: toolkit state (glasses registration) must not be restored.
    private static let keys = [
        "ClaudeConfig",
        "VisionClaude_CustomModes",
        "VisionClaude_HiddenBuiltInModes",
        "VisionClaude_ActiveModeId",
    ]
    private static let keychainService = "ClaudeVision.settingsBackup"

    static func export() -> Data? {
        var values: [String: Any] = [:]
        for key in keys {
            if let value = UserDefaults.standard.object(forKey: key) { values[key] = value }
        }
        guard !values.isEmpty else { return nil }
        return try? PropertyListSerialization.data(fromPropertyList: values, format: .xml, options: 0)
    }

    /// Writes a backup's settings into UserDefaults. False if the data isn't a backup.
    @discardableResult
    static func restore(_ data: Data) -> Bool {
        guard let values = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              values["ClaudeConfig"] is Data else { return false }
        for key in keys {
            if let value = values[key] { UserDefaults.standard.set(value, forKey: key) }
        }
        return true
    }

    // MARK: - Keychain (automatic)

    static func saveToKeychain() {
        guard let data = export() else { return }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
        ]
        SecItemDelete(query as CFDictionary)
        var item = query
        item[kSecValueData as String] = data
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        SecItemAdd(item as CFDictionary, nil)
    }

    /// On a fresh install (no settings yet), brings back the last Keychain backup.
    static func restoreFromKeychainIfFreshInstall() {
        guard UserDefaults.standard.object(forKey: "ClaudeConfig") == nil else { return }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return }
        print("[Settings] Restored settings from Keychain backup: \(restore(data))")
    }
}

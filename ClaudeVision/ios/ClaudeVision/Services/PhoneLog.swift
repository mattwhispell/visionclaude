import Foundation

/// Sends the app's glasses and session log lines to the computer (phone.log in the channel's
/// folder), so glasses problems can be debugged without a Mac and Console.app.
enum PhoneLog {
    /// Set by SessionViewModel: sends one line to the current host.
    @MainActor static var sink: ((String) -> Void)?

    static func forward(_ line: String) {
        Task { @MainActor in sink?(line) }
    }
}

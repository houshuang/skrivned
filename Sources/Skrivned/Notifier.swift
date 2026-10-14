import Foundation

/// macOS banner notifications. Goes through osascript because
/// UNUserNotificationCenter requires an app bundle and skrivned is a bare binary.
enum Notifier {
    static func show(title: String, message: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = [
            "-e", "on run argv",
            "-e", "display notification (item 2 of argv) with title (item 1 of argv)",
            "-e", "end run",
            title, message,
        ]
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            Log.error("Notifier: \(error.localizedDescription)")
        }
    }
}

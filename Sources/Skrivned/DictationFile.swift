import AppKit
import Foundation

enum DictationFile {
    static var directory: URL {
        Config.configDir.appendingPathComponent("dictations")
    }

    private static let nameFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd-HHmmss"
        return f
    }()

    /// Writes the dictation to its own file and puts the path on the clipboard.
    static func save(_ text: String) -> URL? {
        let stem = nameFormatter.string(from: Date())
        var url = directory.appendingPathComponent("\(stem).md")
        var suffix = 2
        while FileManager.default.fileExists(atPath: url.path) {
            url = directory.appendingPathComponent("\(stem)-\(suffix).md")
            suffix += 1
        }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try (text + "\n").write(to: url, atomically: true, encoding: .utf8)
        } catch {
            Log.error("DictationFile: failed to write \(url.path): \(error.localizedDescription)")
            return nil
        }
        DispatchQueue.main.async {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(url.path, forType: .string)
        }
        return url
    }
}

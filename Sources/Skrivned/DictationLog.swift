import Foundation

struct DictationEntry: Codable {
    let timestamp: String
    let raw: String
    let cleaned: String
    let project: String?
    let target: String?
    let audio: String?
}

/// Where the time went between the stop tap and the text being inserted.
struct DictationTiming {
    /// Hotkey to first audio.
    let startDelay: Double?
    let stoppedAt: Date
    let audioSeconds: Double
    /// Stop tap to transcript, including closing the file and the round trip.
    let transcribeSeconds: Double
    /// The part of that spent inside `stt`.
    let sttSeconds: Double
    let earlyChunks: Int
}

enum DictationLog {
    private static let logFile: URL = {
        Config.configDir.appendingPathComponent("dictation_log.jsonl")
    }()

    private static let isoFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    static func record(raw: String, cleaned: String, project: String?, target: DictationTarget? = nil, audio: URL? = nil,
                       timing: DictationTiming? = nil) {
        var entry: [String: Any] = [
            "timestamp": isoFormatter.string(from: Date()),
            "raw": raw,
            "cleaned": cleaned,
        ]
        if let project = project {
            entry["project"] = project
        }
        if let target = target {
            entry["target"] = target.rawValue
        }
        if let audio = audio {
            entry["audio"] = audio.path
        }
        if let timing = timing {
            let rounded = { (s: Double) in NSDecimalNumber(string: String(format: "%.2f", s)) }
            var fields: [String: Any] = [
                "audio": rounded(timing.audioSeconds),
                "stt": rounded(timing.sttSeconds),
                "transcribe": rounded(timing.transcribeSeconds),
                "total": rounded(Date().timeIntervalSince(timing.stoppedAt)),
                "earlyChunks": timing.earlyChunks,
            ]
            if let delay = timing.startDelay { fields["start"] = rounded(delay) }
            entry["timing"] = fields
        }

        guard let data = try? JSONSerialization.data(withJSONObject: entry),
              var line = String(data: data, encoding: .utf8) else {
            Log.error("DictationLog: failed to serialize entry")
            return
        }
        line += "\n"

        if let lineData = line.data(using: .utf8) {
            if FileManager.default.fileExists(atPath: logFile.path) {
                if let handle = try? FileHandle(forWritingTo: logFile) {
                    handle.seekToEndOfFile()
                    handle.write(lineData)
                    handle.closeFile()
                }
            } else {
                try? lineData.write(to: logFile)
            }
        }
        Log.info("DictationLog: recorded entry (\(raw.count) raw → \(cleaned.count) cleaned)")
    }

    static func lastEntry() -> DictationEntry? {
        guard let data = try? Data(contentsOf: logFile),
              let content = String(data: data, encoding: .utf8) else { return nil }
        let lines = content.split(separator: "\n").filter { !$0.isEmpty }
        guard let lastLine = lines.last,
              let lineData = lastLine.data(using: .utf8),
              let entry = try? JSONDecoder().decode(DictationEntry.self, from: lineData) else { return nil }
        return entry
    }
}

import Foundation

struct LocalTranscript {
    let text: String
    let language: String?
    let noSpeech: Bool
    let elapsed: Double
    let engines: [String]
    /// Chunks that were transcribed while the recording was still running.
    let earlyChunks: Int
}

/// Transcribes a recorded WAV with the shared `stt` tool (~/src/stt): first
/// through its server on 127.0.0.1, which keeps the models loaded, and if that
/// is not running, by running the command itself (slower: it loads the models).
enum LocalTranscriber {
    static let port = 8778
    static var sttCommand: String {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/stt").path
    }

    static func serverIsUp() -> Bool {
        guard let url = URL(string: "http://127.0.0.1:\(port)/health") else { return false }
        var req = URLRequest(url: url)
        req.timeoutInterval = 1
        let sem = DispatchSemaphore(value: 0)
        var ok = false
        URLSession.shared.dataTask(with: req) { data, _, _ in
            if let data = data, let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                ok = obj["ok"] as? Bool ?? false
            }
            sem.signal()
        }.resume()
        _ = sem.wait(timeout: .now() + 2)
        return ok
    }

    /// Blocking; call off the main thread.
    static func transcribe(_ wav: URL, vocabulary: [String], audioSeconds: Double) -> Result<LocalTranscript, Error> {
        let body: [String: Any] = ["path": wav.path, "language": "auto", "vocabulary": vocabulary]
        if let result = viaServer(body: body, timeout: 30 + audioSeconds) {
            return result
        }
        Log.info("stt server not reachable — running \(sttCommand) directly")
        return viaCommand(wav, vocabulary: vocabulary)
    }

    /// Ask the server to transcribe the finished part of a WAV that is still
    /// being written; `transcribe` on the same file then only has the end left.
    /// `completion` gets false when there is no point in asking again.
    static func advance(_ wav: URL, vocabulary: [String], completion: @escaping (Bool) -> Void) {
        let body: [String: Any] = ["path": wav.path, "language": "auto", "vocabulary": vocabulary, "partial": true]
        guard let req = request(body: body, timeout: 60) else { return completion(false) }
        URLSession.shared.dataTask(with: req) { data, _, _ in
            let obj = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            completion(obj?["live"] as? Bool ?? false)
        }.resume()
    }

    private static func request(body: [String: Any], timeout: Double) -> URLRequest? {
        guard let url = URL(string: "http://127.0.0.1:\(port)/transcribe"),
              let payload = try? JSONSerialization.data(withJSONObject: body) else { return nil }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = payload
        req.timeoutInterval = timeout
        return req
    }

    /// nil when the server cannot be reached at all (so the command is tried).
    private static func viaServer(body: [String: Any], timeout: Double) -> Result<LocalTranscript, Error>? {
        guard let req = request(body: body, timeout: timeout) else { return nil }

        let sem = DispatchSemaphore(value: 0)
        var outcome: Result<LocalTranscript, Error>?
        URLSession.shared.dataTask(with: req) { data, response, error in
            defer { sem.signal() }
            if let error = error as? URLError,
               [.cannotConnectToHost, .networkConnectionLost, .timedOut].contains(error.code) {
                Log.error("stt server: \(error.localizedDescription)")
                return  // not running or hung: fall back to the command
            }
            if let error = error {
                outcome = .failure(error)
                return
            }
            guard let data = data else {
                outcome = .failure(err("empty reply from stt server"))
                return
            }
            outcome = parse(data, status: (response as? HTTPURLResponse)?.statusCode ?? 0)
        }.resume()
        sem.wait()
        return outcome
    }

    private static func viaCommand(_ wav: URL, vocabulary: [String]) -> Result<LocalTranscript, Error> {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: sttCommand)
        var args = ["transcribe", "--json", "--local", wav.path]
        for term in vocabulary { args += ["--vocabulary", term] }
        process.arguments = args
        let out = Pipe(), errPipe = Pipe()
        process.standardOutput = out
        process.standardError = errPipe
        do {
            try process.run()
        } catch {
            return .failure(err("cannot run \(sttCommand): \(error.localizedDescription)"))
        }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        let errText = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            return .failure(err("stt exited \(process.terminationStatus): \(errText.suffix(300))"))
        }
        return parse(data, status: 200)
    }

    private static func parse(_ data: Data, status: Int) -> Result<LocalTranscript, Error> {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return .failure(err("unreadable reply from stt (HTTP \(status))"))
        }
        if let message = obj["error"] as? String {
            return .failure(err("stt: \(message)"))
        }
        let chunks = obj["chunks"] as? [[String: Any]] ?? []
        return .success(LocalTranscript(
            text: obj["text"] as? String ?? "",
            language: obj["language"] as? String,
            noSpeech: obj["no_speech"] as? Bool ?? false,
            elapsed: obj["elapsed"] as? Double ?? 0,
            engines: chunks.compactMap { $0["engine"] as? String },
            earlyChunks: obj["early_chunks"] as? Int ?? 0))
    }

    private static func err(_ message: String) -> NSError {
        NSError(domain: "skrivned.stt", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
}

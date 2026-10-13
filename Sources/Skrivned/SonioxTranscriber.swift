import Foundation

protocol SonioxTranscriberDelegate: AnyObject {
    func transcriber(_ transcriber: SonioxTranscriber, didProduceFinalText text: String)
    func transcriber(_ transcriber: SonioxTranscriber, didUpdatePreview finalText: String, tentative: String)
    func transcriber(_ transcriber: SonioxTranscriber, didChangeState connected: Bool)
}

class SonioxTranscriber {
    weak var delegate: SonioxTranscriberDelegate?

    private let apiKey: String
    private let languageHints: [String]

    /// Every mutable property below is confined to this queue. sendAudio() runs
    /// on the audio render thread while receive callbacks land on URLSession's
    /// delegate queue, so the buffer needs a single owner.
    private let queue = DispatchQueue(label: "no.skrivned.transcriber")

    private var webSocketTask: URLSessionWebSocketTask?
    private var urlSession: URLSession?

    /// Bumped whenever a socket is opened or torn down. Every callback captures
    /// the generation it was created under and bails if it has moved on, so a
    /// superseded socket can never flip state belonging to the live one.
    private var generation = 0
    private var isConnected = false
    private var lastNotifiedState = false

    /// True while audio is still being captured. A drop here means reconnect;
    /// a drop after the session ended means stay closed.
    private var sessionActive = false

    private var pendingAudio: [Data] = []
    private var didWarnOverflow = false
    private var accumulatedFinal = ""
    private var contextTerms: [String] = []
    private var reconnectAttempts = 0
    private var finalizeCompletion: (() -> Void)?

    /// Audio arrives at ~12 chunks/sec, so this is roughly 50 seconds of speech.
    private static let maxPendingChunks = 600
    private static let maxReconnectAttempts = 5
    private static let endpoint = URL(string: "wss://stt-rt.soniox.com/transcribe-websocket")!

    init(apiKey: String, languageHints: [String]) {
        self.apiKey = apiKey
        self.languageHints = languageHints
    }

    // MARK: - Session lifecycle

    func connect(terms: [String] = []) {
        queue.async { [weak self] in
            guard let self = self else { return }
            self.sessionActive = true
            self.contextTerms = terms
            self.accumulatedFinal = ""
            self.reconnectAttempts = 0
            self.didWarnOverflow = false
            self.finalizeCompletion = nil
            self.openSocket()
        }
    }

    func disconnect() {
        queue.async { [weak self] in
            guard let self = self else { return }
            Log.info("WS disconnect (isConnected=\(self.isConnected), buffer=\(self.pendingAudio.count) chunks)")
            self.sessionActive = false
            self.pendingAudio.removeAll()
            self.finalizeCompletion = nil
            self.closeSocket()
            self.notifyState(false)
        }
    }

    func finalize(completion: @escaping () -> Void) {
        queue.async { [weak self] in
            guard let self = self else {
                completion()
                return
            }
            Log.info("WS finalize (isConnected=\(self.isConnected), buffer=\(self.pendingAudio.count) chunks)")

            // No more reconnecting: the user has stopped talking.
            self.sessionActive = false

            guard self.isConnected, let task = self.webSocketTask else {
                completion()
                return
            }

            var finished = false
            let finish: () -> Void = { [weak self] in
                guard !finished else { return }
                finished = true
                self?.finalizeCompletion = nil
                completion()
            }
            self.finalizeCompletion = finish

            task.send(.string("{\"type\":\"finalize\"}")) { error in
                guard let error = error else { return }
                Log.error("Finalize send: \(error.localizedDescription)")
                self.queue.async(execute: finish)
            }

            // Soniox usually answers with {"finished": true}; the deadline is
            // the floor, not the target, so a prompt reply cuts the wait short.
            self.queue.asyncAfter(deadline: .now() + 0.6, execute: finish)
        }
    }

    func sendAudio(_ data: Data) {
        queue.async { [weak self] in
            guard let self = self else { return }
            guard self.isConnected, let task = self.webSocketTask else {
                self.bufferAudio(data)
                return
            }
            task.send(.data(data)) { error in
                if let error = error {
                    Log.error("Send audio: \(error.localizedDescription)")
                }
            }
        }
    }

    // MARK: - Socket management (queue-confined)

    private func openSocket() {
        closeSocket()

        generation += 1
        let gen = generation

        Log.info("WS connecting to soniox... (gen \(gen))")
        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForRequest = 30
        configuration.waitsForConnectivity = true

        let session = URLSession(configuration: configuration)
        let task = session.webSocketTask(with: Self.endpoint)
        urlSession = session
        webSocketTask = task
        task.resume()

        sendInitMessage(gen: gen, task: task)
        receiveMessage(gen: gen, task: task)
    }

    private func closeSocket() {
        guard webSocketTask != nil || urlSession != nil else { return }
        // Bumping the generation orphans the dying socket's in-flight callbacks,
        // including the receive failure that cancelling is about to provoke.
        generation += 1
        webSocketTask?.cancel(with: .normalClosure, reason: nil)
        webSocketTask = nil
        urlSession?.invalidateAndCancel()
        urlSession = nil
        isConnected = false
    }

    private func sendInitMessage(gen: Int, task: URLSessionWebSocketTask) {
        var initMsg: [String: Any] = [
            "api_key": apiKey,
            "model": "stt-rt-v5",
            "audio_format": "pcm_s16le",
            "sample_rate": 16000,
            "num_channels": 1,
            "language_hints": languageHints,
        ]

        if !contextTerms.isEmpty {
            initMsg["context"] = ["terms": contextTerms]
            Log.info("WS context: \(contextTerms.count) terms")
        }

        guard let data = try? JSONSerialization.data(withJSONObject: initMsg),
              let jsonString = String(data: data, encoding: .utf8) else {
            Log.error("WS init message: could not serialize")
            return
        }

        Log.info("WS sending init message...")
        task.send(.string(jsonString)) { [weak self] error in
            guard let self = self else { return }
            self.queue.async {
                guard gen == self.generation else { return }

                if let error = error {
                    Log.error("WS init message: \(error.localizedDescription)")
                    self.isConnected = false
                    self.notifyState(false)
                    self.scheduleReconnect()
                    return
                }

                Log.info("WS connected + init sent OK (gen \(gen))")
                self.isConnected = true
                self.reconnectAttempts = 0
                self.flushPendingAudio(task: task)
                self.notifyState(true)
            }
        }
    }

    private func receiveMessage(gen: Int, task: URLSessionWebSocketTask) {
        task.receive { [weak self] result in
            guard let self = self else { return }
            self.queue.async {
                guard gen == self.generation else { return }

                switch result {
                case .success(let message):
                    switch message {
                    case .string(let text):
                        self.handleMessage(text)
                    case .data(let data):
                        if let text = String(data: data, encoding: .utf8) {
                            self.handleMessage(text)
                        }
                    @unknown default:
                        break
                    }
                    self.receiveMessage(gen: gen, task: task)

                case .failure(let error):
                    let closeInfo = task.closeCode == .invalid
                        ? "no close frame"
                        : "close code \(task.closeCode.rawValue)"
                    let reason = task.closeReason
                        .flatMap { String(data: $0, encoding: .utf8) }
                        .flatMap { $0.isEmpty ? nil : " reason=\($0)" } ?? ""
                    Log.error("WS receive (gen \(gen), \(closeInfo)\(reason)): \(error.localizedDescription)")

                    self.isConnected = false
                    self.notifyState(false)
                    self.scheduleReconnect()
                }
            }
        }
    }

    /// A drop mid-utterance used to strand every remaining chunk in the pending
    /// buffer with nothing left to flush it, silently truncating the dictation.
    private func scheduleReconnect() {
        guard sessionActive else {
            Log.info("WS dropped after session end — not reconnecting")
            return
        }
        guard reconnectAttempts < Self.maxReconnectAttempts else {
            Log.error("WS reconnect: giving up after \(reconnectAttempts) attempts")
            return
        }

        reconnectAttempts += 1
        let delay = min(0.25 * pow(2, Double(reconnectAttempts - 1)), 2.0)
        Log.info("WS reconnecting in \(String(format: "%.2f", delay))s "
            + "(attempt \(reconnectAttempts)/\(Self.maxReconnectAttempts), \(pendingAudio.count) chunks buffered)")

        queue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self = self, self.sessionActive else { return }
            self.openSocket()
        }
    }

    // MARK: - Audio buffering (queue-confined)

    private func bufferAudio(_ data: Data) {
        pendingAudio.append(data)
        guard pendingAudio.count > Self.maxPendingChunks else { return }
        let overflow = pendingAudio.count - Self.maxPendingChunks
        pendingAudio.removeFirst(overflow)
        if !didWarnOverflow {
            didWarnOverflow = true
            Log.error("Pending audio buffer full (\(Self.maxPendingChunks) chunks) — dropping oldest audio")
        }
    }

    private func flushPendingAudio(task: URLSessionWebSocketTask) {
        guard !pendingAudio.isEmpty else { return }
        let buffered = pendingAudio
        pendingAudio.removeAll()
        Log.info("Flushing \(buffered.count) buffered audio chunks")
        for chunk in buffered {
            task.send(.data(chunk)) { error in
                if let error = error {
                    Log.error("Flush audio: \(error.localizedDescription)")
                }
            }
        }
    }

    // MARK: - Message handling (queue-confined)

    private func handleMessage(_ text: String) {
        guard let data = text.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            Log.info("WS msg: unparseable: \(text.prefix(200))")
            return
        }

        if let errorCode = json["error_code"] {
            let message = json["error_message"] as? String ?? "(no message)"
            Log.error("WS server error \(errorCode): \(message)")
        }

        if json["finished"] as? Bool == true {
            Log.info("WS msg: finished")
            finalizeCompletion?()
            return
        }

        guard let tokens = json["tokens"] as? [[String: Any]] else {
            Log.info("WS msg (no tokens): \(text.prefix(200))")
            return
        }

        var newFinal = ""
        var nonFinal = ""
        for token in tokens {
            guard let tokenText = token["text"] as? String else { continue }
            let cleaned = cleanToken(tokenText)
            if cleaned.isEmpty { continue }

            if token["is_final"] as? Bool == true {
                newFinal += cleaned
            } else {
                nonFinal += cleaned
            }
        }

        accumulatedFinal += newFinal

        // Emit new final text delta for accumulation
        if !newFinal.isEmpty {
            Log.info("Final: \"\(newFinal)\" (total \(accumulatedFinal.count) chars)")
            let delta = newFinal
            DispatchQueue.main.async {
                self.delegate?.transcriber(self, didProduceFinalText: delta)
            }
        }

        // Always update preview with full state
        let final = accumulatedFinal
        let tentative = nonFinal
        DispatchQueue.main.async {
            self.delegate?.transcriber(self, didUpdatePreview: final, tentative: tentative)
        }
    }

    private func notifyState(_ connected: Bool) {
        guard connected != lastNotifiedState else { return }
        lastNotifiedState = connected
        DispatchQueue.main.async {
            self.delegate?.transcriber(self, didChangeState: connected)
        }
    }

    private func cleanToken(_ text: String) -> String {
        var result = text
        result = result.replacingOccurrences(of: "<fin>", with: "", options: .caseInsensitive)
        result = result.replacingOccurrences(of: "</fin>", with: "", options: .caseInsensitive)
        if let regex = try? NSRegularExpression(pattern: "<[^>]*>") {
            result = regex.stringByReplacingMatches(in: result, range: NSRange(result.startIndex..., in: result), withTemplate: "")
        }
        return result
    }
}

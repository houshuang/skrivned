import AppKit
import AVFoundation
import CoreAudio
import Foundation

/// Something that happened to a recording which the user should know about.
struct RecordingEvent: Codable {
    let at: Double          // seconds since the recording started (wall clock)
    let kind: String        // device_changed, restarted, restart_failed, stalled, silent_input, wake
    let detail: String
}

/// What a finished recording contains, written next to the WAV as JSON.
struct RecordingInfo: Codable {
    let file: String
    let started: String
    var device: String
    var audioSeconds: Double
    var wallSeconds: Double
    /// Start request to first audio; anything said before that is not recorded.
    var startDelay: Double?
    var peakLevel: Float
    var events: [RecordingEvent]

    var url: URL { URL(fileURLWithPath: file) }
    /// Seconds of wall-clock time with no audio written (device switches, stalls).
    var lostSeconds: Double { max(0, wallSeconds - audioSeconds - 0.5) }
}

/// Records the microphone to a 16 kHz mono 16-bit WAV file and watches the
/// input while it does. The file is valid on disk at every moment: the header
/// sizes are rewritten and the file synced about once a second, so a crash
/// loses at most the last second. A device change or a stalled input restarts
/// the engine on the current default device and keeps writing to the same file.
class AudioRecorder {
    /// 16-bit PCM for a streaming transcriber; called on the audio thread.
    var onAudioData: ((Data) -> Void)?
    /// Input level 0…1 (peak of the last buffer), on the main thread.
    var onLevel: ((Float) -> Void)?
    /// The first audio buffer of a recording has arrived; on the main thread.
    var onFirstAudio: (() -> Void)?
    /// An event worth showing the user; on the main thread.
    var onEvent: ((RecordingEvent) -> Void)?

    private var engine = AVAudioEngine()
    private let io = DispatchQueue(label: "skrivned.recorder.io")
    private var file: FileHandle?
    private var info: RecordingInfo?
    private var startDate = Date()
    private var dataBytes: UInt32 = 0
    private var lastHeaderUpdate = Date.distantPast
    private var lastBufferAt = Date()
    private var gotFirstBuffer = false
    private var zeroRunSince: Date?
    private var silentWarned = false
    private var monitor: Timer?
    private var restarting = false
    private(set) var isRecording = false

    private let targetFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000,
                                             channels: 1, interleaved: false)!

    init() {
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(handleWake), name: NSWorkspace.didWakeNotification, object: nil)
    }

    // MARK: - Start / stop

    func start(to url: URL) throws {
        guard !isRecording else { return }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: url.path, contents: AudioRecorder.wavHeader(dataBytes: 0))
        guard let handle = try? FileHandle(forWritingTo: url) else {
            throw NSError(domain: "skrivned", code: 1, userInfo: [NSLocalizedDescriptionKey: "cannot open \(url.path)"])
        }
        handle.seekToEndOfFile()

        startDate = Date()
        let device = AudioRecorder.defaultInputName()
        let deviceSeconds = Date().timeIntervalSince(startDate)
        io.sync {
            file = handle
            dataBytes = 0
            lastHeaderUpdate = Date()
            info = RecordingInfo(file: url.path, started: ISO8601DateFormatter().string(from: startDate),
                                 device: device, audioSeconds: 0, wallSeconds: 0, peakLevel: 0, events: [])
        }
        gotFirstBuffer = false
        zeroRunSince = nil
        silentWarned = false
        lastBufferAt = Date()
        isRecording = true

        do {
            try startEngine()
        } catch {
            isRecording = false
            _ = finishFile()
            throw error
        }
        Log.info(String(format: "Recording to %@ from %@ (microphone opened in %.2fs: device lookup %.2fs, engine %.2fs)",
                        url.lastPathComponent, device, Date().timeIntervalSince(startDate), deviceSeconds,
                        Date().timeIntervalSince(startDate) - deviceSeconds))

        monitor = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in self?.check() }
    }

    /// Stops recording and finalises the file. Returns what was recorded.
    func stop() -> RecordingInfo? {
        guard isRecording else { return nil }
        isRecording = false
        monitor?.invalidate()
        monitor = nil
        stopEngine()
        let result = finishFile()
        if let r = result {
            Log.info(String(format: "Recording stopped: %.1fs audio, %.1fs wall, peak %.2f, %d events",
                            r.audioSeconds, r.wallSeconds, r.peakLevel, r.events.count))
        }
        return result
    }

    // MARK: - Engine

    private func startEngine() throws {
        let input = engine.inputNode
        let inputFormat = input.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            throw NSError(domain: "skrivned", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "no usable microphone input (\(inputFormat))"])
        }
        guard let converter = AVAudioConverter(from: inputFormat, to: targetFormat) else {
            throw NSError(domain: "skrivned", code: 3,
                          userInfo: [NSLocalizedDescriptionKey: "cannot convert from \(inputFormat)"])
        }
        Log.info("Audio input format: \(inputFormat)")

        input.installTap(onBus: 0, bufferSize: 4096, format: inputFormat) { [weak self] buffer, _ in
            self?.handle(buffer: buffer, converter: converter, inputRate: inputFormat.sampleRate)
        }
        NotificationCenter.default.addObserver(self, selector: #selector(handleConfigChange),
                                               name: .AVAudioEngineConfigurationChange, object: engine)
        engine.prepare()
        try engine.start()
    }

    private func stopEngine() {
        NotificationCenter.default.removeObserver(self, name: .AVAudioEngineConfigurationChange, object: engine)
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
    }

    /// Rebuild the engine on the current default input and keep recording.
    private func restart(reason: String) {
        guard isRecording, !restarting else { return }
        restarting = true
        defer { restarting = false }
        let before = info?.device ?? "?"
        stopEngine()
        engine = AVAudioEngine()
        let now = AudioRecorder.defaultInputName()
        do {
            try startEngine()
            // Give the new input the same grace as a fresh start before the
            // watchdog judges it.
            lastBufferAt = Date()
            gotFirstBuffer = false
            let ev = event("restarted", "\(reason); input \(before) → \(now)")
            io.sync {
                info?.events.append(ev)
                info?.device = now
            }
            emit(ev)
            Log.info("Recorder restarted (\(reason)): \(before) → \(now)")
        } catch {
            let ev = event("restart_failed", "\(reason): \(error.localizedDescription)")
            io.sync { info?.events.append(ev) }
            emit(ev)
            Log.error("Recorder restart failed: \(error.localizedDescription)")
        }
    }

    // MARK: - Audio thread

    private func handle(buffer: AVAudioPCMBuffer, converter: AVAudioConverter, inputRate: Double) {
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * 16000.0 / inputRate) + 32
        guard let out = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: capacity) else { return }
        // Hand the input buffer over exactly once; returning it on every call
        // would make the converter read the same audio twice.
        var supplied = false
        var error: NSError?
        converter.convert(to: out, error: &error) { _, status in
            if supplied {
                status.pointee = .noDataNow
                return nil
            }
            supplied = true
            status.pointee = .haveData
            return buffer
        }
        guard error == nil, out.frameLength > 0, let samples = out.floatChannelData?[0] else { return }

        let n = Int(out.frameLength)
        var pcm = Data(count: n * 2)
        var peak: Float = 0
        var allZero = true
        pcm.withUnsafeMutableBytes { raw in
            let dst = raw.bindMemory(to: Int16.self)
            for i in 0..<n {
                let s = max(-1, min(1, samples[i]))
                if s != 0 { allZero = false }
                peak = max(peak, abs(s))
                dst[i] = Int16(s * 32767)
            }
        }
        onAudioData?(pcm)

        let arrived = Date()
        io.async { [weak self] in
            guard let self = self, let file = self.file else { return }
            if self.info?.startDelay == nil {
                let delay = arrived.timeIntervalSince(self.startDate)
                self.info?.startDelay = delay
                Log.info(String(format: "First audio %.2fs after the start request", delay))
            }
            file.write(pcm)
            self.dataBytes += UInt32(pcm.count)
            if peak > (self.info?.peakLevel ?? 0) { self.info?.peakLevel = peak }
            if Date().timeIntervalSince(self.lastHeaderUpdate) > 1 {
                self.writeHeader()
                try? file.synchronize()
                self.lastHeaderUpdate = Date()
            }
        }
        DispatchQueue.main.async { [weak self] in
            guard let self = self, self.isRecording else { return }
            self.lastBufferAt = Date()
            if !self.gotFirstBuffer {
                self.gotFirstBuffer = true
                self.onFirstAudio?()
            }
            if allZero {
                if self.zeroRunSince == nil { self.zeroRunSince = Date() }
            } else {
                self.zeroRunSince = nil
            }
            self.onLevel?(peak)
        }
    }

    // MARK: - Watchdog (main thread)

    private func check() {
        guard isRecording, !restarting else { return }
        let silentFor = Date().timeIntervalSince(lastBufferAt)
        // Bluetooth inputs can take a second to deliver the first buffer.
        let limit = gotFirstBuffer ? 1.0 : 3.0
        if silentFor > limit {
            let ev = event("stalled", String(format: "no audio from the microphone for %.1f s", silentFor))
            io.sync { info?.events.append(ev) }
            emit(ev)
            Log.error("Recorder: \(ev.detail)")
            restart(reason: "input stalled")
        }
        if let since = zeroRunSince, !silentWarned, Date().timeIntervalSince(since) > 2 {
            silentWarned = true
            let ev = event("silent_input", "the microphone is sending pure silence (muted, or no permission?)")
            io.sync { info?.events.append(ev) }
            emit(ev)
            Log.error("Recorder: \(ev.detail)")
        }
    }

    @objc private func handleConfigChange(_ note: Notification) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            if self.isRecording {
                let ev = self.event("device_changed", "audio device configuration changed")
                self.io.sync { self.info?.events.append(ev) }
                Log.info("Recorder: audio configuration changed while recording")
                self.restart(reason: "device changed")
            } else {
                self.engine = AVAudioEngine()
            }
        }
    }

    @objc private func handleWake(_ note: Notification) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            if self.isRecording {
                self.restart(reason: "system woke from sleep")
            } else {
                self.engine = AVAudioEngine()
            }
        }
    }

    // MARK: - File

    private func finishFile() -> RecordingInfo? {
        io.sync {
            guard let file = file else { return nil }
            writeHeader()
            try? file.synchronize()
            try? file.close()
            self.file = nil
            info?.audioSeconds = Double(dataBytes) / 32000.0
            info?.wallSeconds = Date().timeIntervalSince(startDate)
            if let info = info {
                let enc = JSONEncoder()
                enc.outputFormatting = [.prettyPrinted, .sortedKeys]
                let sidecar = info.url.deletingPathExtension().appendingPathExtension("json")
                try? enc.encode(info).write(to: sidecar)
            }
            return info
        }
    }

    /// On the io queue.
    private func writeHeader() {
        guard let file = file else { return }
        let end = file.offsetInFile
        file.seek(toFileOffset: 0)
        file.write(AudioRecorder.wavHeader(dataBytes: dataBytes))
        file.seek(toFileOffset: end)
    }

    static func wavHeader(dataBytes: UInt32) -> Data {
        var d = Data()
        func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        func u16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        d.append(contentsOf: Array("RIFF".utf8)); u32(36 + dataBytes)
        d.append(contentsOf: Array("WAVE".utf8))
        d.append(contentsOf: Array("fmt ".utf8)); u32(16); u16(1); u16(1); u32(16000); u32(32000); u16(2); u16(16)
        d.append(contentsOf: Array("data".utf8)); u32(dataBytes)
        return d
    }

    // MARK: - Helpers

    private func event(_ kind: String, _ detail: String) -> RecordingEvent {
        RecordingEvent(at: (Date().timeIntervalSince(startDate) * 10).rounded() / 10, kind: kind, detail: detail)
    }

    private func emit(_ ev: RecordingEvent) {
        if Thread.isMainThread { onEvent?(ev) } else { DispatchQueue.main.async { self.onEvent?(ev) } }
    }

    static func defaultInputName() -> String {
        var deviceID = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultInputDevice,
                                              mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &deviceID) == noErr
        else { return "unknown input" }
        var name: Unmanaged<CFString>?
        size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        addr.mSelector = kAudioObjectPropertyName
        guard AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &name) == noErr, let n = name
        else { return "input \(deviceID)" }
        return n.takeRetainedValue() as String
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
        NSWorkspace.shared.notificationCenter.removeObserver(self)
    }
}

/// The recordings folder: every dictation's audio, kept for a while so a
/// failed transcription can be retried.
enum Recordings {
    static var directory: URL { Config.configDir.appendingPathComponent("recordings") }

    private static let nameFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd-HHmmss"
        return f
    }()

    static func newURL() -> URL {
        let stem = nameFormatter.string(from: Date())
        var url = directory.appendingPathComponent("\(stem).wav")
        var n = 2
        while FileManager.default.fileExists(atPath: url.path) {
            url = directory.appendingPathComponent("\(stem)-\(n).wav")
            n += 1
        }
        return url
    }

    /// Newest first.
    static func all() -> [URL] {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == "wav" }.sorted { $0.lastPathComponent > $1.lastPathComponent }
    }

    static func info(for wav: URL) -> RecordingInfo? {
        let sidecar = wav.deletingPathExtension().appendingPathExtension("json")
        guard let data = try? Data(contentsOf: sidecar) else { return nil }
        return try? JSONDecoder().decode(RecordingInfo.self, from: data)
    }

    /// Keep the newest `keep` recordings (never fewer than 2) and remove older ones.
    static func prune(keep: Int) {
        for wav in all().dropFirst(max(2, keep)) {
            try? FileManager.default.removeItem(at: wav)
            try? FileManager.default.removeItem(at: wav.deletingPathExtension().appendingPathExtension("json"))
        }
    }
}

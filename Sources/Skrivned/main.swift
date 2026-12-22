import AppKit
import Foundation

setvbuf(stdout, nil, _IOLBF, 0)
setvbuf(stderr, nil, _IOLBF, 0)

enum Skrivned {
    static let version = "0.1.0"
}

func printUsage() {
    print("""
    skrivned v\(Skrivned.version) — Voice-to-text for macOS (local stt, or Soniox)

    USAGE:
        skrivned start              Start the dictation daemon
        skrivned status             Show configuration
        skrivned disable            Disable the hotkey (daemon keeps running)
        skrivned enable             Re-enable the hotkey
        skrivned last               Show last transcript (copies cleaned to clipboard)
        skrivned last --raw         Show last transcript (copies raw to clipboard)
        skrivned log                Open transcript log
        skrivned recordings         List recent recordings and any interruptions
        skrivned retry [FILE.wav]   Transcribe the newest (or given) recording again
        skrivned check-mic [SECS]   Record a few seconds, report level and events, transcribe
        skrivned --help             Show this help message

    SETUP:
        Local transcription needs the stt tool (~/src/stt, see its README).
        For Soniox instead: set "engine": "soniox" in config.json and
        echo 'SONIOX_KEY=your_key_here' > ~/.config/skrivned/.env
    """)
}

func cmdStart() {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)

    let delegate = AppDelegate()
    app.delegate = delegate

    signal(SIGINT) { _ in
        print("\nStopping skrivned...")
        exit(0)
    }

    app.run()
}

func cmdStatus() {
    let config = Config.load()
    let hotkeyDesc = KeyCodes.describe(keyCode: config.hotkey.keyCode, modifiers: config.hotkey.modifiers)
    let hasKey = Config.loadApiKey() != nil

    print("skrivned v\(Skrivned.version)")
    print("Config:     \(Config.configFile.path)")
    print("Hotkey:     \(hotkeyDesc)")
    print("Languages:  \(config.languageHints.joined(separator: ", "))")
    if config.usesSoniox {
        print("Engine:     soniox")
        print("API key:    \(hasKey ? "configured" : "MISSING — add to ~/.config/skrivned/.env")")
    } else {
        print("Engine:     local (\(LocalTranscriber.sttCommand))")
        print("stt server: \(LocalTranscriber.serverIsUp() ? "running" : "not running (each dictation loads the models: slower)")")
    }
    print("Recordings: \(Recordings.directory.path) (keeping \(max(2, config.keepRecordings ?? 50)))")
    print("State:      \(AppState.isDisabled ? "disabled" : "enabled")")
}

func cmdDisable() {
    AppState.disable()
    print("skrivned disabled — hotkey will be ignored. Re-enable with: skrivned enable")
}

func cmdEnable() {
    AppState.enable()
    print("skrivned enabled — hotkey is active.")
}

func cmdLast(copyRaw: Bool = false) {
    guard let entry = DictationLog.lastEntry() else {
        print("No transcripts found.")
        exit(0)
    }
    print(entry.cleaned)
    if entry.cleaned != entry.raw {
        print("\n--- raw ---")
        print(entry.raw)
    }

    var meta = ""
    if let proj = entry.project { meta += "[\(proj)] " }
    if let target = entry.target { meta += "(\(target)) " }
    meta += entry.timestamp
    print("\n\(meta)")

    let textToCopy = copyRaw ? entry.raw : entry.cleaned
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(textToCopy, forType: .string)
    print("(copied \(copyRaw ? "raw" : "cleaned") to clipboard)")
}

func cmdLog() {
    let logFile = Config.configDir.appendingPathComponent("dictation_log.jsonl")
    if FileManager.default.fileExists(atPath: logFile.path) {
        NSWorkspace.shared.open(logFile)
    } else {
        print("No transcript log found at \(logFile.path)")
    }
}

func describe(_ wav: URL) -> String {
    guard let info = Recordings.info(for: wav) else { return "\(wav.lastPathComponent)  (no sidecar: still recording, or the app stopped)" }
    var line = String(format: "%@  %@ audio  peak %.2f  %@", wav.lastPathComponent, formatDuration(info.audioSeconds),
                      info.peakLevel, info.device)
    if info.lostSeconds > 1 { line += String(format: "  ⚠ %.1f s missing", info.lostSeconds) }
    for ev in info.events { line += "\n    ⚠ \(formatDuration(ev.at)) \(ev.kind): \(ev.detail)" }
    return line
}

func cmdRecordings() {
    let all = Recordings.all()
    print(Recordings.directory.path)
    if all.isEmpty { print("(none)") }
    for wav in all.prefix(15) { print(describe(wav)) }
}

func cmdRetry(_ path: String?) {
    guard let wav = path.map({ URL(fileURLWithPath: $0) }) ?? Recordings.all().first else {
        print("No recordings in \(Recordings.directory.path)")
        exit(1)
    }
    print(describe(wav))
    let seconds = Recordings.info(for: wav)?.audioSeconds ?? 600
    switch LocalTranscriber.transcribe(wav, vocabulary: VocabularyData.load().sonioxTerms(project: nil), audioSeconds: seconds) {
    case .success(let t):
        print("\n" + (t.noSpeech ? "(no speech)" : t.text))
        if !t.text.isEmpty {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(t.text, forType: .string)
            print("\n(copied to clipboard; \(t.language ?? "?"), \(Set(t.engines).sorted().joined(separator: "+")), \(t.elapsed)s)")
        }
    case .failure(let error):
        print("Transcription failed: \(error.localizedDescription)")
        exit(1)
    }
}

func cmdCheckMic(seconds: Double) {
    let recorder = AudioRecorder()
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("skrivned-check-mic.wav")
    var peak: Float = 0
    var first: Date?
    let start = Date()
    recorder.onLevel = { peak = max(peak, $0) }
    recorder.onFirstAudio = { first = first ?? Date() }
    recorder.onEvent = { print("⚠ \(formatDuration($0.at)) \($0.kind): \($0.detail)") }
    print("Recording \(Int(seconds)) s from \(AudioRecorder.defaultInputName()) — say something…")
    do { try recorder.start(to: url) } catch {
        print("Could not start recording: \(error.localizedDescription)")
        exit(1)
    }
    RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    guard let info = recorder.stop() else { exit(1) }
    if let f = first { print(String(format: "First audio after %.2f s", f.timeIntervalSince(start))) } else { print("⚠ No audio arrived at all") }
    print(describe(url))
    if peak < 0.01 { print("⚠ Very low level: is the right microphone selected?") }
    switch LocalTranscriber.transcribe(url, vocabulary: [], audioSeconds: info.audioSeconds) {
    case .success(let t): print("Heard: \(t.noSpeech ? "(no speech)" : t.text)")
    case .failure(let e): print("Transcription failed: \(e.localizedDescription)")
    }
}

let args = CommandLine.arguments
let command = args.count > 1 ? args[1] : nil

switch command {
case "start":
    cmdStart()
case "status":
    cmdStatus()
case "disable":
    cmdDisable()
case "enable":
    cmdEnable()
case "last":
    let copyRaw = args.contains("--raw")
    cmdLast(copyRaw: copyRaw)
case "log":
    cmdLog()
case "recordings":
    cmdRecordings()
case "retry":
    cmdRetry(args.count > 2 ? args[2] : nil)
case "check-mic":
    cmdCheckMic(seconds: args.count > 2 ? Double(args[2]) ?? 5 : 5)
case "--help", "-h", "help":
    printUsage()
case nil:
    // Default to start
    cmdStart()
default:
    print("Unknown command: \(command!)")
    printUsage()
    exit(1)
}

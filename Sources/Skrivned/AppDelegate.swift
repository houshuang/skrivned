import AppKit

class AppDelegate: NSObject, NSApplicationDelegate, SonioxTranscriberDelegate {
    var statusBar: StatusBarController!
    var hotkeyManager: HotkeyManager?
    var recorder: AudioRecorder!
    /// Only set when config.engine is "soniox".
    var transcriber: SonioxTranscriber?
    var inserter: TextInserter!
    var textCleaner: TextCleaner?
    var config: Config!
    var vocabulary: VocabularyData!
    var floatingIndicator: FloatingIndicator!
    private var disabledWatcher: DisabledStateWatcher?

    private var isDictating = false
    private var isReady = false
    /// Bumped by every start/stop. Target detection runs async and can take
    /// seconds; connecting on a superseded generation would strand a live
    /// socket on a dead session and block the next one from opening.
    private var sessionGeneration = 0
    private var textAccumulator = ""
    private var activeProject: String?
    private var activeTarget: DictationTarget = .general
    private var insertionCancelled = false
    /// True from audio start until the stop tap; gates the file hotkey so it
    /// is only intercepted while you are actually speaking.
    private var isCapturing = false
    private var deliverToFile = false
    private var recordingStarted = Date()
    private var recordingDevice = ""
    private var hasAudio = false
    private var elapsedTimer: Timer?
    private var liveTimer: Timer?

    func applicationDidFinishLaunching(_ notification: Notification) {
        Log.info("App launching")
        statusBar = StatusBarController()
        floatingIndicator = FloatingIndicator()
        floatingIndicator.onClose = { [weak self] in self?.abandonSession() }
        recorder = AudioRecorder()
        recorder.onLevel = { [weak self] level in self?.floatingIndicator.updateLevel(level) }
        recorder.onFirstAudio = { [weak self] in self?.audioArrived() }
        recorder.onEvent = { [weak self] event in self?.recordingProblem(event) }
        inserter = TextInserter()

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.setup()
        }
    }

    private func setup() {
        config = Config.load()
        vocabulary = VocabularyData.load()
        Log.info("Config loaded: engine=\(config.usesSoniox ? "soniox" : "local"), languages=\(config.languageHints)")
        Log.info("Vocabulary loaded: \(vocabulary.global.count) global terms, \(vocabulary.projects.count) projects")

        guard configureEngine() else {
            DispatchQueue.main.async { self.statusBar.state = .error }
            return
        }

        if let openAIKey = Config.loadOpenAIKey() {
            textCleaner = TextCleaner(apiKey: openAIKey)
            Log.info("OpenAI key loaded — post-processing enabled")
        } else {
            Log.info("No OPENAI_API_KEY in .env — will insert raw transcription")
        }

        Permissions.ensureMicrophone()

        if !AXIsProcessTrusted() {
            Log.info("Accessibility: not granted, waiting...")
            Permissions.promptAccessibility()
            Permissions.openAccessibilitySettings()
            while !AXIsProcessTrusted() {
                Thread.sleep(forTimeInterval: 2)
            }
            Log.info("Accessibility: granted")
        } else {
            Log.info("Accessibility: granted")
        }

        DispatchQueue.main.async { [weak self] in
            self?.startListening()
        }
    }

    private func startListening() {
        Recordings.prune(keep: config.keepRecordings ?? 50)
        let manager = HotkeyManager()
        manager.addBinding(
            keyCode: config.hotkey.keyCode,
            modifiers: config.hotkey.modifierFlags,
            onKeyDown: { [weak self] in self?.handleHotkeyDown() },
            onKeyUp: { }
        )
        let fileHotkey = config.fileHotkey ?? Config.defaultFileHotkey
        manager.addBinding(
            keyCode: fileHotkey.keyCode,
            modifiers: fileHotkey.modifierFlags,
            exactModifiers: true,
            isActive: { [weak self] in self?.isCapturing ?? false },
            onKeyDown: { [weak self] in self?.finishSessionToFile() },
            onKeyUp: { }
        )
        manager.start()
        hotkeyManager = manager

        isReady = true
        applyDisabledState()

        if disabledWatcher == nil {
            let watcher = DisabledStateWatcher { [weak self] in self?.applyDisabledState() }
            watcher.start()
            disabledWatcher = watcher
        }

        let desc = KeyCodes.describe(keyCode: config.hotkey.keyCode, modifiers: config.hotkey.modifiers)
        Log.info("Ready — \(desc) to dictate")
    }

    private func applyDisabledState() {
        let disabled = AppState.isDisabled
        if disabled && isDictating {
            Log.info("Disabled while dictating — abandoning session")
            abandonSession()
        }
        statusBar.state = disabled ? .disabled : .idle
        statusBar.buildMenu()
        Log.info("State: \(disabled ? "disabled" : "enabled")")
    }

    @objc func toggleDisabled() {
        if AppState.isDisabled {
            AppState.enable()
        } else {
            AppState.disable()
        }
        applyDisabledState()
    }

    func reloadConfig() {
        config = Config.load()
        vocabulary = VocabularyData.load()
        ProjectDetector.reloadMappings()

        if isDictating { finishSession() }
        hotkeyManager?.stop()

        guard configureEngine() else {
            statusBar.state = .error
            return
        }

        if let openAIKey = Config.loadOpenAIKey() {
            textCleaner = TextCleaner(apiKey: openAIKey)
        }

        startListening()
        Log.info("Config reloaded")
    }

    /// Soniox needs its key and a socket; the local engine only needs `stt`.
    private func configureEngine() -> Bool {
        transcriber?.disconnect()
        transcriber = nil
        recorder.onAudioData = nil
        if config.usesSoniox {
            guard let apiKey = Config.loadApiKey() else {
                Log.error("No Soniox API key found at \(Config.envFile.path)")
                return false
            }
            Log.info("API key loaded (\(apiKey.prefix(8))...)")
            let soniox = SonioxTranscriber(apiKey: apiKey, languageHints: config.languageHints)
            soniox.delegate = self
            transcriber = soniox
            recorder.onAudioData = { [weak soniox] data in soniox?.sendAudio(data) }
        } else {
            let up = LocalTranscriber.serverIsUp()
            Log.info("Local transcription: stt server \(up ? "running" : "NOT running — will run \(LocalTranscriber.sttCommand) per dictation (slower)")")
        }
        return true
    }

    // MARK: - Hotkey toggle (tap to start, tap to stop)

    private func handleHotkeyDown() {
        guard isReady else { return }

        if AppState.isDisabled {
            Log.info("Hotkey DOWN — ignored (skrivned disabled)")
            return
        }

        Log.info("Hotkey DOWN — isDictating=\(isDictating)")

        if isDictating {
            finishSession()
        } else {
            isDictating = true
            startSession()
        }
    }

    private func finishSessionToFile() {
        guard isCapturing else { return }
        deliverToFile = true
        floatingIndicator.changeColor(.systemPurple)
        Log.info("Save to file — stopping dictation")
        finishSession()
    }

    // MARK: - Session management

    private var isRecording: Bool {
        isDictating
    }

    private func startSession() {
        // Opening the microphone blocks this thread, for seconds on a busy
        // machine. Show that it is not recording yet before starting.
        // Grey until the first audio buffer arrives: only then is it recording.
        floatingIndicator.show(color: .systemGray)
        floatingIndicator.setStatus("Not recording yet — starting microphone…")
        floatingIndicator.flush()

        // Everything else waits until audio runs: delay here loses speech.
        let url = Recordings.newURL()
        do {
            try recorder.start(to: url)
        } catch {
            Log.error("Audio error: \(error.localizedDescription)")
            isDictating = false
            floatingIndicator.hide()
            statusBar.state = .error
            Notifier.show(title: "Skrivned could not start recording", message: error.localizedDescription)
            return
        }
        recordingStarted = Date()
        recordingDevice = AudioRecorder.defaultInputName()
        hasAudio = false

        sessionGeneration += 1
        let generation = sessionGeneration

        textAccumulator = ""
        insertionCancelled = false
        isCapturing = true
        deliverToFile = false
        statusBar.state = .listening
        updateRecordingStatus()
        elapsedTimer?.invalidate()
        elapsedTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            self?.updateRecordingStatus()
        }

        // Project + target detection + WS connect run after audio is already capturing
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }

            let target = ProjectDetector.detectDictationTarget()
            let project = ProjectDetector.detectProject()
            let terms = self.vocabulary.sonioxTerms(project: project)
            guard self.config.usesSoniox else {
                DispatchQueue.main.async {
                    guard generation == self.sessionGeneration else { return }
                    self.activeTarget = target
                    self.activeProject = project
                    Log.info("Session START (local, project=\(project ?? "-"), target=\(target.rawValue))")
                    self.startLiveTranscription(of: url, terms: terms)
                }
                return
            }

            DispatchQueue.main.async {
                guard generation == self.sessionGeneration else {
                    Log.info("Session START skipped — session \(generation) already ended")
                    return
                }

                self.activeTarget = target
                self.activeProject = project

                if let proj = project {
                    Log.info("Detected project: \(proj)")
                }
                Log.info("Dictation target: \(target.rawValue)")
                Log.info("Session START (\(terms.count) terms)")
                self.transcriber?.connect(terms: terms)
            }
        }
    }

    private func finishSession() {
        let stoppedAt = Date()
        Log.info("Session STOP — accumulated \(textAccumulator.count) chars")
        sessionGeneration += 1
        stopElapsedTimer()
        let recording = recorder.stop()
        isCapturing = false
        let toFile = deliverToFile
        Recordings.prune(keep: config.keepRecordings ?? 50)

        guard let transcriber = transcriber else {
            finishLocal(recording: recording, toFile: toFile, stoppedAt: stoppedAt)
            return
        }

        let willClean = textCleaner != nil && !toFile && !activeTarget.isAI
        if willClean {
            floatingIndicator.showProcessing()
            statusBar.state = .cleaning
        }

        transcriber.finalize { [weak self] in
            // Back to main so the read of textAccumulator is ordered after any
            // final-token deltas the transcriber has already dispatched there.
            DispatchQueue.main.async {
                guard let self = self else { return }
                transcriber.disconnect()

                let rawText = self.textAccumulator
                self.textAccumulator = ""
                self.isDictating = false

                guard !rawText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    Log.info("Nothing to insert")
                    self.idleUnlessRecording()
                    return
                }

                let allTerms = self.vocabulary.allTerms(project: self.activeProject)
                let project = self.activeProject
                let startTarget = self.activeTarget

                DispatchQueue.global(qos: .userInitiated).async {
                    self.deliver(rawText: rawText, project: project, allTerms: allTerms, startTarget: startTarget,
                                 toFile: toFile, audio: recording?.url)
                }
            }
        }
        if let recording = recording { reportProblems(recording) }
    }

    /// Have `stt` transcribe a long dictation while it is being spoken, so that
    /// only the last chunk is left when recording stops.
    private func startLiveTranscription(of wav: URL, terms: [String]) {
        var inFlight = false
        liveTimer?.invalidate()
        liveTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] timer in
            // stt has nothing to cut before 31 s.
            guard let self = self, !inFlight, Date().timeIntervalSince(self.recordingStarted) > 31 else { return }
            inFlight = true
            LocalTranscriber.advance(wav, vocabulary: terms) { goOn in
                DispatchQueue.main.async {
                    inFlight = false
                    guard !goOn, timer.isValid else { return }
                    Log.info("Transcribing while recording is unavailable; the whole recording waits for the stop")
                    timer.invalidate()
                }
            }
        }
    }

    /// Local engine: the WAV is complete on disk; transcribe it with `stt`.
    private func finishLocal(recording: RecordingInfo?, toFile: Bool, stoppedAt: Date) {
        guard let recording = recording else {
            isDictating = false
            floatingIndicator.hide()
            statusBar.state = .idle
            return
        }
        // The audio is safely on disk: free the hotkey so a new recording can
        // start while this one is transcribed.
        isDictating = false
        floatingIndicator.showProcessing("Transcribing \(formatDuration(recording.audioSeconds))…")
        statusBar.state = .cleaning
        let project = activeProject
        let startTarget = activeTarget
        let terms = vocabulary.sonioxTerms(project: project)
        let allTerms = vocabulary.allTerms(project: project)
        reportProblems(recording)

        DispatchQueue.global(qos: .userInitiated).async {
            let result = LocalTranscriber.transcribe(recording.url, vocabulary: terms, audioSeconds: recording.audioSeconds)
            DispatchQueue.main.async {
                switch result {
                case .failure(let error):
                    Log.error("Transcription failed for \(recording.url.lastPathComponent): \(error.localizedDescription)")
                    DictationLog.record(raw: "", cleaned: "(transcription failed: \(error.localizedDescription))",
                                        project: project, target: startTarget, audio: recording.url)
                    Notifier.show(title: "Transcription failed — the audio is kept",
                                  message: "\(error.localizedDescription). Menu → Transcribe Last Recording Again.")
                    self.idleUnlessRecording()
                case .success(let transcript) where transcript.noSpeech || transcript.text.isEmpty:
                    Log.info("No speech in \(recording.url.lastPathComponent) (\(formatDuration(recording.audioSeconds)), peak \(recording.peakLevel))")
                    DictationLog.record(raw: "", cleaned: "(no speech)", project: project, target: startTarget, audio: recording.url)
                    if recording.audioSeconds > 1.5 {
                        Notifier.show(title: "No speech heard",
                                      message: String(format: "%@ recorded, peak level %.2f. Audio kept: %@",
                                                      formatDuration(recording.audioSeconds), recording.peakLevel,
                                                      recording.url.lastPathComponent))
                    }
                    self.idleUnlessRecording()
                case .success(let transcript):
                    let timing = DictationTiming(startDelay: recording.startDelay, stoppedAt: stoppedAt, audioSeconds: recording.audioSeconds,
                                                 transcribeSeconds: Date().timeIntervalSince(stoppedAt),
                                                 sttSeconds: transcript.elapsed, earlyChunks: transcript.earlyChunks)
                    Log.info(String(format: "Transcribed %@ %.1fs after stop (stt %.1fs, %d of %d chunks early, %@, %@)",
                                    formatDuration(recording.audioSeconds), timing.transcribeSeconds,
                                    transcript.elapsed, transcript.earlyChunks, transcript.engines.count, transcript.language ?? "?",
                                    Set(transcript.engines).sorted().joined(separator: "+")))
                    DispatchQueue.global(qos: .userInitiated).async {
                        self.deliver(rawText: transcript.text, project: project, allTerms: allTerms,
                                     startTarget: startTarget, toFile: toFile, audio: recording.url, timing: timing)
                    }
                }
            }
        }
    }

    /// A finished dictation must not close the panel of one that has started since.
    private func idleUnlessRecording() {
        guard !recorder.isRecording else { return }
        floatingIndicator.hide()
        statusBar.state = .idle
    }

    // MARK: - Recording feedback

    private func audioArrived() {
        hasAudio = true
        floatingIndicator.changeColor(deliverToFile ? .systemPurple : .systemRed)
        updateRecordingStatus()
    }

    private func updateRecordingStatus() {
        guard recorder.isRecording else { return }
        let elapsed = Date().timeIntervalSince(recordingStarted)
        if hasAudio {
            floatingIndicator.setStatus("Recording \(formatDuration(elapsed)) · \(recordingDevice)")
        } else {
            floatingIndicator.setStatus("Not recording yet — starting microphone… \(formatDuration(elapsed)) (\(recordingDevice))")
        }
    }

    private func stopElapsedTimer() {
        elapsedTimer?.invalidate()
        elapsedTimer = nil
        liveTimer?.invalidate()
        liveTimer = nil
    }

    private func recordingProblem(_ event: RecordingEvent) {
        Log.error("Recording problem at \(event.at)s: \(event.kind) — \(event.detail)")
        if event.kind == "restarted" {
            recordingDevice = AudioRecorder.defaultInputName()
        }
        floatingIndicator.showWarning("\(formatDuration(event.at)): \(event.detail)")
        floatingIndicator.changeColor(.systemOrange)
    }

    /// A notification after the fact, so an interruption is never missed.
    private func reportProblems(_ recording: RecordingInfo) {
        guard !recording.events.isEmpty || recording.lostSeconds > 1 else { return }
        let summary = recording.events.map { "\(formatDuration($0.at)) \($0.detail)" }.joined(separator: "; ")
        let lost = recording.lostSeconds > 1 ? String(format: " About %.1f s of audio is missing.", recording.lostSeconds) : ""
        Notifier.show(title: "The recording was interrupted", message: summary + lost)
    }

    /// Transcribe the newest recording again and put the text on the clipboard.
    func retranscribeLatest() {
        guard let wav = Recordings.all().first else {
            Notifier.show(title: "No recordings", message: Recordings.directory.path)
            return
        }
        let info = Recordings.info(for: wav)
        let project = activeProject
        Notifier.show(title: "Transcribing \(wav.lastPathComponent)…", message: info.map { formatDuration($0.audioSeconds) } ?? "")
        DispatchQueue.global(qos: .userInitiated).async {
            let result = LocalTranscriber.transcribe(wav, vocabulary: self.vocabulary.sonioxTerms(project: project),
                                                     audioSeconds: info?.audioSeconds ?? 600)
            DispatchQueue.main.async {
                switch result {
                case .success(let t) where !t.text.isEmpty:
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(t.text, forType: .string)
                    DictationLog.record(raw: t.text, cleaned: t.text, project: project, target: nil, audio: wav)
                    Notifier.show(title: "Transcript copied", message: String(t.text.prefix(120)))
                case .success:
                    Notifier.show(title: "No speech heard", message: wav.lastPathComponent)
                case .failure(let error):
                    Notifier.show(title: "Transcription failed", message: error.localizedDescription)
                }
            }
        }
    }

    /// Re-detect, clean and type out the finished dictation. Runs off the main
    /// thread — target detection can take seconds.
    private func deliver(rawText: String, project: String?, allTerms: [String], startTarget: DictationTarget, toFile: Bool, audio: URL?,
                         timing: DictationTiming? = nil) {
        // Re-detect at insert time: the start-of-session title check can miss
        // (a command was running, focus hadn't settled), which leaves long
        // dictations with Soniox segment newlines submitting mid-stream. Trust
        // an AI classification from either detection point.
        let target: DictationTarget
        if toFile {
            target = .file
        } else if startTarget.isAI {
            target = startTarget
        } else {
            target = ProjectDetector.detectDictationTarget()
        }
        DispatchQueue.main.async { self.activeTarget = target }

        // Saved files are handed to coding agents, which read raw dictation fine.
        let skipCleaning = target.isAI || target == .file
        let useShiftReturn = target.isAI

        let finishInsert: (String, String) -> Void = { [weak self] textToInsert, reason in
            guard let self = self else { return }
            if self.insertionCancelled {
                DictationLog.record(raw: rawText, cleaned: "(abandoned)", project: project, target: target, audio: audio)
                DispatchQueue.main.async {
                    self.idleUnlessRecording()
                }
                return
            }
            DictationLog.record(raw: rawText, cleaned: textToInsert, project: project, target: target, audio: audio, timing: timing)
            if toFile {
                if let url = DictationFile.save(textToInsert) {
                    Log.info("Saved dictation to \(url.path), path copied")
                    Notifier.show(title: "Dictation saved", message: "\(url.path) (path copied)")
                } else {
                    // Keep the words even if the file write failed.
                    DispatchQueue.main.async {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(textToInsert, forType: .string)
                    }
                    Notifier.show(title: "Could not save dictation", message: "The text was copied to the clipboard instead")
                }
            } else {
                if target == .pasteCLI {
                    self.inserter.paste(text: textToInsert)
                } else {
                    self.inserter.insert(text: textToInsert, useShiftReturn: useShiftReturn)
                }
            }
            DispatchQueue.main.async {
                self.idleUnlessRecording()
                Log.info("\(reason), idle")
            }
        }

        if let cleaner = textCleaner, !skipCleaning {
            if !recorder.isRecording { floatingIndicator.showProcessing("Cleaning…") }
            cleaner.clean(text: rawText, vocabulary: allTerms) { cleaned in
                finishInsert(cleaned, "Cleaned text inserted")
            }
        } else {
            let reason = skipCleaning ? "AI target: \(target.rawValue)" : "no OpenAI key"
            finishInsert(rawText, "Raw text inserted (\(reason))")
        }
    }

    func abandonSession() {
        Log.info("Session ABANDONED — accumulated \(textAccumulator.count) chars")
        sessionGeneration += 1
        stopElapsedTimer()
        if let recording = recorder.stop() {
            Log.info("Abandoned recording kept: \(recording.url.path)")
        }
        transcriber?.disconnect()

        let rawText = textAccumulator
        textAccumulator = ""
        isDictating = false
        isCapturing = false
        insertionCancelled = true

        if !rawText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            DictationLog.record(raw: rawText, cleaned: "(abandoned)", project: activeProject, target: activeTarget)
        }

        DispatchQueue.main.async {
            self.floatingIndicator.hide()
            self.statusBar.state = .idle
        }
    }

    // MARK: - SonioxTranscriberDelegate

    func transcriber(_ transcriber: SonioxTranscriber, didProduceFinalText text: String) {
        textAccumulator += text
    }

    func transcriber(_ transcriber: SonioxTranscriber, didUpdatePreview finalText: String, tentative: String) {
        floatingIndicator.updateText(final: finalText, tentative: tentative)
    }

    func transcriber(_ transcriber: SonioxTranscriber, didChangeState connected: Bool) {
        Log.info("Transcriber connected=\(connected)")
    }
}

func formatDuration(_ seconds: Double) -> String {
    let s = Int(seconds.rounded(.down))
    return String(format: "%d:%02d", s / 60, s % 60)
}

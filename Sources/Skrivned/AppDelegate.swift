import AppKit

class AppDelegate: NSObject, NSApplicationDelegate, SonioxTranscriberDelegate {
    var statusBar: StatusBarController!
    var hotkeyManager: HotkeyManager?
    var audioStreamer: AudioStreamer!
    var transcriber: SonioxTranscriber!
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

    func applicationDidFinishLaunching(_ notification: Notification) {
        Log.info("App launching")
        statusBar = StatusBarController()
        floatingIndicator = FloatingIndicator()
        floatingIndicator.onClose = { [weak self] in self?.abandonSession() }
        audioStreamer = AudioStreamer()
        inserter = TextInserter()

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.setup()
        }
    }

    private func setup() {
        config = Config.load()
        vocabulary = VocabularyData.load()
        Log.info("Config loaded: languages=\(config.languageHints)")
        Log.info("Vocabulary loaded: \(vocabulary.global.count) global terms, \(vocabulary.projects.count) projects")

        guard let apiKey = Config.loadApiKey() else {
            Log.error("No Soniox API key found at \(Config.envFile.path)")
            DispatchQueue.main.async {
                self.statusBar.state = .error
            }
            return
        }
        Log.info("API key loaded (\(apiKey.prefix(8))...)")

        transcriber = SonioxTranscriber(apiKey: apiKey, languageHints: config.languageHints)
        transcriber.delegate = self

        audioStreamer.onAudioData = { [weak self] data in
            self?.transcriber.sendAudio(data)
        }

        if let openAIKey = Config.loadOpenAIKey() {
            textCleaner = TextCleaner(apiKey: openAIKey)
            Log.info("OpenAI key loaded — post-processing enabled")
        } else {
            Log.info("No OPENAI_API_KEY in .env — will insert raw transcription")
        }

        Permissions.ensureMicrophone()
        audioStreamer.prepare()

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
        guard let apiKey = Config.loadApiKey() else {
            Log.error("No Soniox API key")
            return
        }

        finishSession()
        hotkeyManager?.stop()

        transcriber = SonioxTranscriber(apiKey: apiKey, languageHints: config.languageHints)
        transcriber.delegate = self
        audioStreamer.onAudioData = { [weak self] data in
            self?.transcriber.sendAudio(data)
        }

        if let openAIKey = Config.loadOpenAIKey() {
            textCleaner = TextCleaner(apiKey: openAIKey)
        }

        startListening()
        Log.info("Config reloaded")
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
        // Start audio FIRST — every millisecond of delay loses speech
        do {
            try audioStreamer.start()
            Log.info("Audio streaming started")
        } catch {
            Log.error("Audio error: \(error.localizedDescription)")
            statusBar.state = .error
            return
        }

        sessionGeneration += 1
        let generation = sessionGeneration

        textAccumulator = ""
        insertionCancelled = false
        isCapturing = true
        deliverToFile = false
        statusBar.state = .listening
        floatingIndicator.show(color: .systemBlue)

        // Project + target detection + WS connect run after audio is already capturing
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }

            let target = ProjectDetector.detectDictationTarget()
            let project = ProjectDetector.detectProject()
            let terms = self.vocabulary.sonioxTerms(project: project)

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
                self.transcriber.connect(terms: terms)
            }
        }
    }

    private func finishSession() {
        Log.info("Session STOP — accumulated \(textAccumulator.count) chars")
        sessionGeneration += 1
        audioStreamer.stop()
        isCapturing = false
        let toFile = deliverToFile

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
                self.transcriber.disconnect()

                let rawText = self.textAccumulator
                self.textAccumulator = ""
                self.isDictating = false

                guard !rawText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    Log.info("Nothing to insert")
                    self.floatingIndicator.hide()
                    self.statusBar.state = .idle
                    return
                }

                let allTerms = self.vocabulary.allTerms(project: self.activeProject)
                let project = self.activeProject
                let startTarget = self.activeTarget

                DispatchQueue.global(qos: .userInitiated).async {
                    self.deliver(rawText: rawText, project: project, allTerms: allTerms, startTarget: startTarget, toFile: toFile)
                }
            }
        }
    }

    /// Re-detect, clean and type out the finished dictation. Runs off the main
    /// thread — target detection can take seconds.
    private func deliver(rawText: String, project: String?, allTerms: [String], startTarget: DictationTarget, toFile: Bool) {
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
                DispatchQueue.main.async {
                    self.floatingIndicator.hide()
                    self.statusBar.state = .idle
                }
                return
            }
            DictationLog.record(raw: rawText, cleaned: textToInsert, project: project, target: target)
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
                self.floatingIndicator.hide()
                self.statusBar.state = .idle
                Log.info("\(reason), idle")
            }
        }

        if let cleaner = textCleaner, !skipCleaning {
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
        audioStreamer.stop()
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

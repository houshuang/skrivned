import Foundation

enum AppState {
    static var disabledFlagFile: URL {
        Config.configDir.appendingPathComponent("disabled")
    }

    static var isDisabled: Bool {
        FileManager.default.fileExists(atPath: disabledFlagFile.path)
    }

    static func disable() {
        try? FileManager.default.createDirectory(at: Config.configDir, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: disabledFlagFile.path, contents: Data())
    }

    static func enable() {
        try? FileManager.default.removeItem(at: disabledFlagFile)
    }
}

final class DisabledStateWatcher {
    private var source: DispatchSourceFileSystemObject?
    private var fd: Int32 = -1
    private let onChange: () -> Void

    init(onChange: @escaping () -> Void) {
        self.onChange = onChange
    }

    func start() {
        try? FileManager.default.createDirectory(at: Config.configDir, withIntermediateDirectories: true)
        fd = open(Config.configDir.path, O_EVTONLY)
        guard fd >= 0 else {
            Log.error("DisabledStateWatcher: failed to open \(Config.configDir.path)")
            return
        }
        let src = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .delete, .rename],
            queue: DispatchQueue.main
        )
        src.setEventHandler { [weak self] in self?.onChange() }
        src.setCancelHandler { [weak self] in
            guard let self = self else { return }
            if self.fd >= 0 {
                close(self.fd)
                self.fd = -1
            }
        }
        src.resume()
        source = src
    }

    deinit {
        source?.cancel()
    }
}

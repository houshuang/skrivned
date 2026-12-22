import AppKit
import Foundation

class TextInserter {
    private let queue = DispatchQueue(label: "skrivned.inserter", qos: .userInteractive)

    func insert(text: String, useShiftReturn: Bool = false) {
        queue.async { [self] in
            self.doInsert(text: text, useShiftReturn: useShiftReturn)
        }
    }

    /// Paste via the clipboard and ⌘V, then put the previous clipboard back.
    func paste(text: String) {
        queue.async { [self] in
            let pasteboard = NSPasteboard.general
            let saved: [NSPasteboardItem] = DispatchQueue.main.sync {
                let items = (pasteboard.pasteboardItems ?? []).map { item -> NSPasteboardItem in
                    let copy = NSPasteboardItem()
                    for type in item.types {
                        if let data = item.data(forType: type) { copy.setData(data, forType: type) }
                    }
                    return copy
                }
                pasteboard.clearContents()
                pasteboard.setString(text, forType: .string)
                return items
            }

            guard let source = CGEventSource(stateID: .hidSystemState),
                  let keyDown = CGEvent(keyboardEventSource: source, virtualKey: 9, keyDown: true),
                  let keyUp = CGEvent(keyboardEventSource: source, virtualKey: 9, keyDown: false) else { return }
            keyDown.flags = .maskCommand
            keyUp.flags = .maskCommand
            keyDown.post(tap: .cghidEventTap)
            keyUp.post(tap: .cghidEventTap)

            // The target reads the clipboard asynchronously after ⌘V.
            usleep(500_000)
            DispatchQueue.main.sync {
                pasteboard.clearContents()
                if !saved.isEmpty { pasteboard.writeObjects(saved) }
            }
        }
    }

    private func doInsert(text: String, useShiftReturn: Bool) {
        guard let source = CGEventSource(stateID: .hidSystemState) else { return }

        let lines = text.components(separatedBy: "\n")
        for (lineIndex, line) in lines.enumerated() {
            if lineIndex > 0 {
                postReturnKey(source: source, withShift: useShiftReturn)
                usleep(2000)
            }
            insertLine(line, source: source)
        }
    }

    private func insertLine(_ text: String, source: CGEventSource) {
        let utf16 = Array(text.utf16)
        guard !utf16.isEmpty else { return }

        let chunkSize = 16
        var offset = 0
        while offset < utf16.count {
            let end = min(offset + chunkSize, utf16.count)
            let chunk = Array(utf16[offset..<end])

            guard let keyDown = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true),
                  let keyUp = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: false) else { break }

            // Clear all modifier flags so held keys (Option, etc.) don't contaminate
            keyDown.flags = []
            keyUp.flags = []

            chunk.withUnsafeBufferPointer { buffer in
                keyDown.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: buffer.baseAddress!)
                keyUp.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: buffer.baseAddress!)
            }

            keyDown.post(tap: .cghidEventTap)
            keyUp.post(tap: .cghidEventTap)

            offset = end
            if offset < utf16.count {
                usleep(2000)
            }
        }
    }

    private func postReturnKey(source: CGEventSource, withShift: Bool) {
        guard let keyDown = CGEvent(keyboardEventSource: source, virtualKey: 36, keyDown: true),
              let keyUp = CGEvent(keyboardEventSource: source, virtualKey: 36, keyDown: false) else { return }
        let flags: CGEventFlags = withShift ? .maskShift : []
        keyDown.flags = flags
        keyUp.flags = flags
        keyDown.post(tap: .cghidEventTap)
        keyUp.post(tap: .cghidEventTap)
    }
}

import AppKit
import ApplicationServices

@MainActor enum FinderInlineRename {
    static func reveal(_ file: URL) {
        NSWorkspace.shared.activateFileViewerSelecting([file])
        Task {
            guard AXIsProcessTrusted() else { return }
            let deadline = ProcessInfo.processInfo.systemUptime + 1.5
            for _ in 0..<10 {
                guard ProcessInfo.processInfo.systemUptime < deadline else { return }
                try? await Task.sleep(for: .milliseconds(100))
                guard let finder = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder").first,
                      NSWorkspace.shared.frontmostApplication?.processIdentifier == finder.processIdentifier else { continue }
                let app = AXUIElementCreateApplication(finder.processIdentifier)
                var focused: CFTypeRef?
                guard AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &focused) == .success,
                      let focused, CFGetTypeID(focused) == AXUIElementGetTypeID() else { continue }
                let window = unsafeDowncast(focused, to: AXUIElement.self)
                AXUIElementSetMessagingTimeout(app, 0.1)
                var budget = 400
                guard containsSelection(window, file: file.standardizedFileURL, selected: false, budget: &budget, deadline: deadline) else { continue }
                // Finder performs its own inline editing, including extension
                // selection and validation. Send Return only after verifying the
                // focused Finder window selected the newly created file.
                let down = CGEvent(keyboardEventSource: nil, virtualKey: 36, keyDown: true)
                let up = CGEvent(keyboardEventSource: nil, virtualKey: 36, keyDown: false)
                down?.postToPid(finder.processIdentifier); up?.postToPid(finder.processIdentifier)
                return
            }
        }
    }
    private static func containsSelection(_ element: AXUIElement, file: URL, selected: Bool, budget: inout Int, deadline: TimeInterval) -> Bool {
        guard budget > 0, ProcessInfo.processInfo.systemUptime < deadline else { return false }; budget -= 1
        var value: CFTypeRef?
        _ = AXUIElementCopyAttributeValue(element, kAXSelectedAttribute as CFString, &value)
        let selected = selected || (value as? Bool == true)
        value = nil
        if selected, AXUIElementCopyAttributeValue(element, kAXURLAttribute as CFString, &value) == .success,
           let url = value as? URL, url.standardizedFileURL == file { return true }
        value = nil
        guard AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &value) == .success,
              let children = value as? [AXUIElement] else { return false }
        for child in children { if containsSelection(child, file: file, selected: selected, budget: &budget, deadline: deadline) { return true } }
        return false
    }
}

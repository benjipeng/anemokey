import AppKit
import SwiftUI

/* The popover's content in an ordinary window that can be moved and stays open. It reports whether
   any of it can be seen, so a covered window costs no more than a closed popover. */
@MainActor
final class MonitorWindow: NSObject, NSWindowDelegate {
    private let model: MonitorModel
    private let onVisibilityChange: () -> Void
    private(set) var window: NSWindow?

    init(model: MonitorModel, onVisibilityChange: @escaping () -> Void) {
        self.model = model
        self.onVisibilityChange = onVisibilityChange
    }

    var isOpen: Bool { window != nil }
    var isVisible: Bool { window?.occlusionState.contains(.visible) ?? false }

    func show() {
        if window == nil {
            let host = NSHostingController(rootView: PopoverView(model: model))
            host.sizingOptions = [.preferredContentSize]
            let w = NSWindow(contentViewController: host)
            w.styleMask = [.titled, .closable, .miniaturizable]
            w.title = "Anemokey"
            w.isReleasedWhenClosed = false
            w.delegate = self
            w.center()
            w.setFrameAutosaveName("AnemokeyMonitor")
            window = w
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.deminiaturize(nil)
        window?.makeKeyAndOrderFront(nil)
        onVisibilityChange()
    }

    func windowDidChangeOcclusionState(_ notification: Notification) {
        onVisibilityChange()
    }

    func windowWillClose(_ notification: Notification) {
        window?.delegate = nil
        window = nil
        onVisibilityChange()
    }
}

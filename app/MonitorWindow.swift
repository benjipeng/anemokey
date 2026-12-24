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

    /* A new window opens with its top edge on that of `origin`, a rectangle on the screen, so the
       popover seems to stay where it was. An open window comes forward where it is. */
    func show(over origin: NSRect? = nil) {
        if window == nil {
            let host = NSHostingController(rootView: GlassMonitor(model: model))
            host.sizingOptions = [.preferredContentSize]
            let w = NSWindow(contentViewController: host)
            w.styleMask = [.titled, .closable, .miniaturizable, .fullSizeContentView]
            w.title = "Anemokey"
            /* macOS gives a popover its glass but leaves a plain window opaque, so clear the
               window and let GlassMonitor draw one sheet behind the title bar and the content. */
            w.titlebarAppearsTransparent = true
            w.titleVisibility = .hidden
            w.isOpaque = false
            w.backgroundColor = .clear
            w.isReleasedWhenClosed = false
            w.delegate = self
            w.setContentSize(host.view.fittingSize)
            if let origin, let screen = NSScreen.screens.first(where: { $0.frame.intersects(origin) }) {
                let area = screen.visibleFrame
                w.setFrameTopLeftPoint(NSPoint(x: min(max(origin.minX, area.minX), area.maxX - w.frame.width),
                                               y: min(origin.maxY, area.maxY)))
            } else {
                w.center()
            }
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

extension EnvironmentValues {
    /* True where text sits on glass and needs the stronger inks. */
    @Entry var onGlass = false
}

/* Clear glass lets nearly everything through, so a backing layer keeps the text readable. Its
   strength and the text colours were computed for the worst case, pure white or pure black behind
   the window: small text stays at 4.5:1 or better, and the large watts figure at 3:1 or better. */
struct GlassMonitor: View {
    let model: MonitorModel
    @Environment(\.colorScheme) private var scheme

    private var backing: Color { scheme == .dark ? Color(white: 0.09).opacity(0.7) : .white.opacity(0.65) }

    var body: some View {
        PopoverView(model: model)
            .padding(.top, -20)   // the header's left side is empty at the top, where the window buttons are
            .environment(\.onGlass, true)
            .background {
                ZStack {
                    Color.clear.glassEffect(.clear, in: .rect)
                    backing
                }
                .ignoresSafeArea()
            }
    }
}

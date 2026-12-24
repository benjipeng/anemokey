import AppKit
import Darwin

/* Ends a process from the app list. An app is asked to quit the way the Dock does it, so it can save
   its work. A command-line tool gets a signal, for the listed process only: other copies of the
   same tool are separate jobs. */
@MainActor
enum ProcessControl {
    static func quit(_ app: AppUse) {
        report(end(app, force: false), app)
    }

    static func confirmForceQuit(_ app: AppUse) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Force quit \(app.name)?"
        alert.informativeText = "Process \(app.pid)\n\(app.command ?? "")\n\nUnsaved work will be lost."
        let force = alert.addButton(withTitle: "Force Quit")
        force.hasDestructiveAction = true
        force.keyEquivalent = ""   // Return must not end a process by accident
        alert.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        report(end(app, force: true), app)
    }

    /* Returns nil on success, otherwise what went wrong. */
    static func end(_ app: AppUse, force: Bool) -> String? {
        /* macOS reuses process IDs, so make sure this is still the process that was listed. */
        guard AppUsageSampler.startTime(of: app.pid) == app.start else { return "It has already ended." }
        if app.isApp, let running = NSRunningApplication(processIdentifier: app.pid) {
            let sent = force ? running.forceTerminate() : running.terminate()
            return sent ? nil : "macOS did not accept the request."
        }
        return kill(app.pid, force ? SIGKILL : SIGTERM) == 0 ? nil : String(cString: strerror(errno))
    }

    private static func report(_ problem: String?, _ app: AppUse) {
        guard let problem else { return }
        let alert = NSAlert()
        alert.messageText = "Couldn't quit \(app.name)"
        alert.informativeText = problem
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }
}

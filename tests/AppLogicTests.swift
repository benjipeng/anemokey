import Foundation

/* Plain executable so the suite needs no Xcode project. Run with `make test`. */
@main
struct AppLogicTests {
    static let gb: UInt64 = 1_000_000_000
    static let start: UInt64 = 63_000 * gb
    nonisolated(unsafe) static var failures = 0

    static let calendar: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "America/New_York")!
        return c
    }()

    static func at(_ month: Int, _ day: Int, _ hour: Int, _ minute: Int = 0) -> Date {
        calendar.date(from: DateComponents(year: 2026, month: month, day: day, hour: hour, minute: minute))!
    }

    static func expect(_ ok: Bool, _ what: String) {
        print(ok ? "ok    \(what)" : "FAIL  \(what)")
        if !ok { failures += 1 }
    }

    static func main() {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("anemokey-tests-\(getpid())")
        defer { try? FileManager.default.removeItem(at: dir) }
        var n = 0
        func freshFile() -> URL { n += 1; return dir.appendingPathComponent("\(n)/ssd.json") }
        func tracker(_ f: URL, host: String = "mac") -> SSDTracker { SSDTracker(file: f, host: host, calendar: calendar) }

        var f = freshFile()
        var t = tracker(f)
        t.record(lifetimeBytes: start, now: at(6, 1, 9))
        expect(t.summary?.todayBytes == 0, "first reading is a baseline, not a day's writes")
        t.record(lifetimeBytes: start + 5 * gb, now: at(6, 1, 9, 30))
        expect(t.summary?.todayBytes == 5 * gb, "later readings add the difference")
        expect(t.summary?.countingSince == at(6, 1, 9), "a partial first day says when counting began")
        expect(t.saveCount == 1, "readings within the hour stay in memory")
        t.record(lifetimeBytes: start + 6 * gb, now: at(6, 1, 10, 1))
        expect(t.saveCount == 2, "saves again after an hour")

        t.record(lifetimeBytes: start + 9 * gb, now: at(6, 1, 11))
        t = tracker(f)
        t.record(lifetimeBytes: start + 20 * gb, now: at(6, 1, 18))
        expect(t.summary?.todayBytes == 20 * gb, "same-day writes while closed, or after a crash, are recovered")
        t.save(now: at(6, 1, 18))

        t = tracker(f)
        t.record(lifetimeBytes: start + 900 * gb, now: at(6, 4, 8))
        expect(t.summary?.todayBytes == 0 && t.summary?.gap == SSDGap(from: "2026-06-01", to: "2026-06-04", bytes: 880 * gb),
               "writes across closed days are reported separately, not as today")
        expect(t.summary?.isOverAlert == false, "a multi-day gap does not trigger the alert")

        t.record(lifetimeBytes: start + 910 * gb, now: at(6, 4, 23, 50))
        t.record(lifetimeBytes: start + 912 * gb, now: at(6, 5, 8))
        expect(t.summary?.todayBytes == 2 * gb && t.summary?.countingSince == nil, "overnight sleep with the app open keeps the day continuous")
        expect(t.summary?.days.last == SSDDay(day: "2026-06-04", bytes: 10 * gb, complete: false), "a day joined midway is marked incomplete")

        f = freshFile()
        t = tracker(f)
        var total = start
        t.record(lifetimeBytes: total, now: at(3, 1, 12))
        for d in 2...9 {
            total += 1; t.record(lifetimeBytes: total, now: at(3, d, 0, 1))
            total += 300 * gb; t.record(lifetimeBytes: total, now: at(3, d, 23, 59))
        }
        expect(t.summary?.alertBytes == 900 * gb || t.summary.map { $0.alertBytes / gb } == 900, "after a week the alert is three times the median day (across a DST change)")
        total += 950 * gb; t.record(lifetimeBytes: total, now: at(3, 10, 0, 1))
        expect(t.summary?.isOverAlert == true, "a runaway day trips the alert")

        t = tracker(freshFile())
        t.record(lifetimeBytes: start, now: at(6, 1, 9))
        t.record(lifetimeBytes: start + 499 * gb, now: at(6, 1, 10))
        expect(t.summary?.isOverAlert == false, "499 GB is under the floor")
        t.record(lifetimeBytes: start + 501 * gb, now: at(6, 1, 11))
        expect(t.summary?.isOverAlert == true, "501 GB is over the floor")
        t.record(lifetimeBytes: 10 * gb, now: at(6, 1, 12))
        expect(t.summary?.todayBytes == 0, "a counter that goes backwards restarts the baseline")

        f = freshFile()
        t = tracker(f, host: "old-mac")
        t.record(lifetimeBytes: start, now: at(6, 1, 9))
        t = tracker(f, host: "new-mac")
        t.record(lifetimeBytes: start + 5000 * gb, now: at(6, 1, 10))
        expect(t.summary?.todayBytes == 0, "a ledger migrated from another Mac is ignored")

        f = freshFile()
        try! FileManager.default.createDirectory(at: f.deletingLastPathComponent(), withIntermediateDirectories: true)
        try! Data("{broken".utf8).write(to: f)
        t = tracker(f)
        t.record(lifetimeBytes: start, now: at(6, 1, 9))
        expect(t.summary?.todayBytes == 0, "a damaged file starts a fresh baseline")

        t = tracker(freshFile())
        t.record(lifetimeBytes: start, now: at(6, 2, 0, 30))
        t.record(lifetimeBytes: start + 3 * gb, now: at(6, 1, 23))
        expect(t.summary?.todayBytes == 3 * gb && t.summary?.days.isEmpty == true, "travelling west does not close the day twice")

        func watch(_ watts: [Double?], target: Double) -> GpuLimitWatch {
            var g = GpuLimitWatch()
            for w in watts { g.add(watts: w, targetW: target) }
            return g
        }
        let bursts = [17.3, 10.3, 4.9, 17.5, 5.7, 17.6, 10.6, 0.5, 20.9, 7.9, 16.4, 9.5, 2.4, 19.3]   // measured at 12 W
        expect((10...bursts.count).allSatisfy { !watch(Array(bursts.prefix($0)), target: 12).isExceeded },
               "bursts that average under the GPU limit are not a violation")
        expect(watch([Double](repeating: 18, count: 10), target: 12).isExceeded, "a sustained overshoot is")
        expect(!watch([Double](repeating: 18, count: 9), target: 12).isExceeded, "but not before a full 10 s window")
        var g = watch([Double](repeating: 40, count: 10), target: 45)
        g.add(watts: 40, targetW: 12)
        expect(!g.isExceeded && g.average == nil, "changing the limit starts a new window")
        g.add(watts: 40, targetW: nil)
        expect(g.average == nil, "removing the limit clears it")

        expect(AppUsageSampler.displayName(path: "/Applications/A.app/Contents/Helpers/B.app/Contents/MacOS/B") == "A",
               "a helper counts as the app that contains it")
        expect(AppUsageSampler.displayName(path: "/Users/x/.local/share/claude/versions/2.1.354") == "claude",
               "a tool named after its version takes its folder's name")
        expect(GpuTimeSampler.pid(creator: "pid 412, WindowServer") == 412 && GpuTimeSampler.pid(creator: "?") == nil,
               "the owner of a GPU connection is read from its label")
        let args = [UInt8]([3, 0, 0, 0]) + Array("/bin/py\0\0\0py\0-m\0train\0SECRET=1\0".utf8)
        expect(AppUsageSampler.command(procargs: args[...]) == "py -m train", "a command line stops before the environment")

        func use(_ name: String, _ cpu: Double, _ gpu: Double?, _ memory: UInt64) -> AppUse {
            AppUse(name: name, pid: 1, start: 0, isApp: false, processCount: 1, cpuPct: cpu, gpuPct: gpu, memoryBytes: memory, writeRate: 0)
        }
        let apps = [use("b", 5, 0, 1), use("a", 5, nil, 3), use("c", 1, 90, 2)]
        expect(AppSort.allCases.map { $0.top(apps, 3).map(\.name).joined() } == ["cab", "abc", "cab", "acb"],
               "apps sort by each column, with equal ones by name")

        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/sleep")
        child.arguments = ["30"]
        try! child.run()
        func listed(start: UInt64) -> AppUse {
            AppUse(name: "sleep", pid: child.processIdentifier, start: start, isApp: false, processCount: 1,
                   cpuPct: 0, gpuPct: nil, memoryBytes: 0, writeRate: 0)
        }
        let started = AppUsageSampler.startTime(of: child.processIdentifier)!
        expect(ProcessControl.end(listed(start: started - 1), force: true) != nil && child.isRunning,
               "a process that took over a listed ID is left alone")
        expect(ProcessControl.end(listed(start: started), force: false) == nil, "the listed process is ended")
        child.waitUntilExit()

        print(failures == 0 ? "All app logic tests passed." : "\(failures) failed.")
        exit(failures == 0 ? 0 : 1)
    }
}

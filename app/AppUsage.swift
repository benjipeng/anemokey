import Darwin
import Foundation

struct AppUse: Equatable, Sendable {
    let name: String
    let cpuPct: Double        // share of the whole Mac, the same scale as the CPU row
    let memoryBytes: UInt64
    let writeRate: Double     // bytes per second
}

/* Per-app usage between two samples, with an app's helper processes added together. Covers the
   user's own processes only: macOS does not let an unprivileged app read those of root. */
final class AppUsageSampler {
    private struct Counters { let start: UInt64, cpuTicks: UInt64, written: UInt64 }

    private var previous: [pid_t: Counters] = [:]
    private var previousTicks: UInt64 = 0
    private var names: [pid_t: (start: UInt64, name: String)] = [:]
    private let cores = Double(ProcessInfo.processInfo.processorCount)
    private let nsPerTick: Double = {
        var tb = mach_timebase_info_data_t()
        mach_timebase_info(&tb)
        return Double(tb.numer) / Double(tb.denom)
    }()

    /* Forget the last sample, so the next reading does not average over the time in between. */
    func reset() {
        previous.removeAll()
        previousTicks = 0
    }

    /* Returns nil on the first call after a reset, because a rate needs two samples. */
    func sample() -> [AppUse]? {
        var pids = [pid_t](repeating: 0, count: Int(proc_listallpids(nil, 0)) + 64)
        let count = Int(proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size)))
        guard count > 0 else { return nil }

        let now = mach_absolute_time()
        let seconds = Double(now - previousTicks) * nsPerTick / 1e9
        var current: [pid_t: Counters] = [:]
        var liveNames: [pid_t: (start: UInt64, name: String)] = [:]
        var totals: [String: (ticks: UInt64, memory: UInt64, written: UInt64)] = [:]

        for pid in pids.prefix(count) where pid > 0 {
            var info = rusage_info_v4()
            let ok = withUnsafeMutablePointer(to: &info) {
                $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                    proc_pid_rusage(pid, RUSAGE_INFO_V4, $0)
                }
            }
            guard ok == 0 else { continue }
            let c = Counters(start: info.ri_proc_start_abstime,
                             cpuTicks: info.ri_user_time + info.ri_system_time,
                             written: info.ri_diskio_byteswritten)
            current[pid] = c
            let known = names[pid].flatMap { $0.start == c.start ? $0.name : nil }
            guard let name = known ?? Self.name(of: pid) else { continue }
            liveNames[pid] = (c.start, name)

            /* Same process as last time: count the change. New since then: count all of it. */
            var ticks: UInt64 = 0, written: UInt64 = 0
            if let p = previous[pid], p.start == c.start {
                ticks = c.cpuTicks - min(p.cpuTicks, c.cpuTicks)
                written = c.written - min(p.written, c.written)
            } else if c.start > previousTicks {
                ticks = c.cpuTicks
                written = c.written
            }
            let t = totals[name] ?? (0, 0, 0)
            totals[name] = (t.ticks + ticks, t.memory + info.ri_phys_footprint, t.written + written)
        }

        let isFirst = previousTicks == 0
        previous = current
        previousTicks = now
        names = liveNames
        guard !isFirst, seconds > 0 else { return nil }
        return totals.map { name, t in
            AppUse(name: name,
                   cpuPct: Double(t.ticks) * nsPerTick / 1e9 / seconds / cores * 100,
                   memoryBytes: t.memory,
                   writeRate: Double(t.written) / seconds)
        }
    }

    private static func name(of pid: pid_t) -> String? {
        var buf = [CChar](repeating: 0, count: 4096)
        guard proc_pidpath(pid, &buf, UInt32(buf.count)) > 0 else { return nil }
        return displayName(path: String(cString: buf))
    }

    /* The outermost .app wins, so browser helpers count as the browser. Command-line tools are
       often installed as .../claude/versions/2.1.354, where the useful name is a parent folder. */
    static func displayName(path: String) -> String {
        let parts = path.split(separator: "/").map(String.init)
        var name = parts.last ?? path
        if let app = parts.first(where: { $0.hasSuffix(".app") }) {
            name = String(app.dropLast(4))
        } else if name.first?.isNumber == true {
            let generic: Set<String> = ["versions", "bin", "current", "releases"]
            name = parts.dropLast().last { $0.first?.isNumber != true && !generic.contains($0.lowercased()) } ?? name
        }
        return name.lowercased().hasPrefix("python") ? "Python" : name
    }
}

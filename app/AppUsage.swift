import Darwin
import Foundation
import IOKit

struct AppUse: Equatable, Sendable {
    let name: String
    let pid: pid_t            // the main process of an app; for command-line tools, the busiest one
    let start: UInt64         // when that process started; tells it from a later one with the same ID
    let isApp: Bool           // lives in an .app bundle
    let processCount: Int     // how many processes are added together here
    let cpuPct: Double        // share of the whole Mac, the same scale as the CPU row
    let gpuPct: Double?       // share of the time that passed; nil = not measured
    let memoryBytes: UInt64
    let writeRate: Double     // bytes per second
    var command: String?      // what was launched; filled in only for apps that are listed
}

/* How the app list is ordered. The default adds the CPU and GPU shares together. */
enum AppSort: String, CaseIterable, Sendable {
    case load, cpu, gpu, memory

    func top(_ apps: [AppUse], _ count: Int) -> [AppUse] {
        func value(_ a: AppUse) -> Double {
            switch self {
            case .load: return a.cpuPct + (a.gpuPct ?? 0)
            case .cpu: return a.cpuPct
            case .gpu: return a.gpuPct ?? 0
            case .memory: return Double(a.memoryBytes)
            }
        }
        /* Equal values fall back to the name, so idle rows keep a steady order. */
        return Array(apps.sorted { (value($0), $1.name) > (value($1), $0.name) }.prefix(count))
    }
}

/* Per-app usage between two samples, with an app's helper processes added together. Covers the
   user's own processes only: macOS does not let an unprivileged app read those of root. */
final class AppUsageSampler {
    private struct Counters { let start: UInt64, cpuTicks: UInt64, written: UInt64 }
    private struct Identity { let start: UInt64, name: String, isApp: Bool }
    private struct Total {
        var ticks: UInt64 = 0, gpuNs: UInt64 = 0, memory: UInt64 = 0, written: UInt64 = 0
        var count = 0, isApp = false
        var pid: pid_t = 0, pidStart: UInt64 = 0, pidWork = -1.0
    }

    private var previous: [pid_t: Counters] = [:]
    private var previousTicks: UInt64 = 0
    private var names: [pid_t: Identity] = [:]
    private let gpuTime = GpuTimeSampler()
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
        var liveNames: [pid_t: Identity] = [:]
        var totals: [String: Total] = [:]
        let gpu = gpuTime.sample()

        for pid in pids.prefix(count) where pid > 0 {
            guard let info = Self.usage(of: pid) else { continue }   // not the user's own process
            let c = Counters(start: info.ri_proc_start_abstime,
                             cpuTicks: info.ri_user_time + info.ri_system_time,
                             written: info.ri_diskio_byteswritten)
            current[pid] = c
            let known = names[pid].flatMap { $0.start == c.start ? $0 : nil }
            guard let who = known ?? Self.identity(of: pid, start: c.start) else { continue }
            liveNames[pid] = who

            /* Same process as last time: count the change. New since then: count all of it. */
            var ticks: UInt64 = 0, written: UInt64 = 0
            if let p = previous[pid], p.start == c.start {
                ticks = c.cpuTicks - min(p.cpuTicks, c.cpuTicks)
                written = c.written - min(p.written, c.written)
            } else if c.start > previousTicks {
                ticks = c.cpuTicks
                written = c.written
            }
            let gpuNs = gpu?[pid] ?? 0
            let work = Double(ticks) * nsPerTick / cores + Double(gpuNs)
            var t = totals[who.name] ?? Total()
            t.ticks += ticks
            t.gpuNs += gpuNs
            t.memory += info.ri_phys_footprint
            t.written += written
            t.count += 1
            t.isApp = who.isApp
            /* An app's oldest process is its main one. Copies of a tool are separate jobs. */
            let represents = who.isApp ? (t.pid == 0 || c.start < t.pidStart)
                                       : (work > t.pidWork || (work == t.pidWork && c.start < t.pidStart))
            if represents {
                t.pid = pid
                t.pidStart = c.start
                t.pidWork = work
            }
            totals[who.name] = t
        }

        let isFirst = previousTicks == 0
        previous = current
        previousTicks = now
        names = liveNames
        guard !isFirst, seconds > 0 else { return nil }
        return totals.map { name, t in
            AppUse(name: name, pid: t.pid, start: t.pidStart, isApp: t.isApp, processCount: t.count,
                   cpuPct: Double(t.ticks) * nsPerTick / 1e9 / seconds / cores * 100,
                   gpuPct: gpu.map { _ in min(100, Double(t.gpuNs) / 1e9 / seconds * 100) },
                   memoryBytes: t.memory,
                   writeRate: Double(t.written) / seconds)
        }
    }

    static func startTime(of pid: pid_t) -> UInt64? { usage(of: pid)?.ri_proc_start_abstime }

    private static func usage(of pid: pid_t) -> rusage_info_v4? {
        var info = rusage_info_v4()
        let status = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(pid, RUSAGE_INFO_V4, $0)
            }
        }
        return status == 0 ? info : nil
    }

    /* The full command line, so a "Python" can be told from another. Shown only, never logged,
       because arguments can hold secrets. */
    static func command(of pid: pid_t) -> String? {
        var mib = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 4 else { return nil }
        var buf = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buf, &size, nil, 0) == 0 else { return nil }
        return command(procargs: buf.prefix(size))
    }

    /* Layout: argument count, executable path, padding zeros, then the arguments and environment. */
    static func command(procargs buf: ArraySlice<UInt8>) -> String? {
        guard buf.count > 4 else { return nil }
        let argc = buf.prefix(4).reversed().reduce(0) { $0 << 8 | Int($1) }
        let rest = buf.dropFirst(4).drop { $0 != 0 }.drop { $0 == 0 }
        let args = rest.split(separator: 0, maxSplits: argc, omittingEmptySubsequences: false).prefix(argc)
        let text = args.map { String(decoding: $0, as: UTF8.self) }.joined(separator: " ")
        guard !text.isEmpty else { return nil }
        return text.count > 400 ? text.prefix(400) + "…" : text
    }

    private static func identity(of pid: pid_t, start: UInt64) -> Identity? {
        var buf = [CChar](repeating: 0, count: 4096)
        guard proc_pidpath(pid, &buf, UInt32(buf.count)) > 0 else { return nil }
        let path = String(cString: buf)
        return Identity(start: start, name: displayName(path: path), isApp: path.contains(".app/"))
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

/* GPU time per process. The GPU driver keeps a running total for every program that has it open,
   in the I/O Registry, readable without root. */
final class GpuTimeSampler {
    private var previous: [UInt64: UInt64]?   // registry entry ID of the connection: nanoseconds so far
    private var accelerator: io_service_t = 0

    deinit { if accelerator != 0 { IOObjectRelease(accelerator) } }

    /* Nanoseconds each process used since the last call. Returns nil when the GPU is unavailable. */
    func sample() -> [pid_t: UInt64]? {
        if accelerator == 0 {
            accelerator = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AGXAccelerator"))
        }
        var clients: io_iterator_t = 0
        guard accelerator != 0,
              IORegistryEntryGetChildIterator(accelerator, kIOServicePlane, &clients) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(clients) }

        var current: [UInt64: UInt64] = [:]
        var used: [pid_t: UInt64] = [:]
        while case let client = IOIteratorNext(clients), client != 0 {
            defer { IOObjectRelease(client) }
            var id: UInt64 = 0
            guard IORegistryEntryGetRegistryEntryID(client, &id) == KERN_SUCCESS,
                  let creator = Self.property(client, "IOUserClientCreator") as? String,
                  let pid = Self.pid(creator: creator),
                  let queues = Self.property(client, "AppUsage") as? [[String: Any]] else { continue }
            let total = queues.reduce(UInt64(0)) { $0 + (($1["accumulatedGPUTime"] as? NSNumber)?.uint64Value ?? 0) }
            current[id] = total
            /* A connection that was not there last time is new, so all of its time counts. */
            let before = previous?[id] ?? 0
            used[pid, default: 0] += total - min(before, total)
        }
        defer { previous = current }
        return previous == nil ? [:] : used
    }

    /* "pid 412, WindowServer" */
    static func pid(creator: String) -> pid_t? {
        guard creator.hasPrefix("pid ") else { return nil }
        return pid_t(creator.dropFirst(4).prefix { $0.isNumber })
    }

    private static func property(_ entry: io_registry_entry_t, _ key: String) -> Any? {
        IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
    }
}

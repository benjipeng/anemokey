import AppKit
import Darwin
import SwiftUI

private let kDaemonSocketPath = "/var/run/dev.ac.anemokeyd/sock"

struct GpuPreset: Identifiable, Equatable {
    let id: String
    let title: String
    let gpuWatts: Int?       // nil = Auto (uncapped)
}

let kPresets: [GpuPreset] = [
    GpuPreset(id: "auto", title: "Auto", gpuWatts: nil),
    GpuPreset(id: "7w", title: "7 W", gpuWatts: 7),
    GpuPreset(id: "12w", title: "12 W", gpuWatts: 12),
    GpuPreset(id: "25w", title: "25 W", gpuWatts: 25),
]

struct DaemonStatus: Sendable {
    let gpuCapped: Bool
    let gpuTargetMw: Int32
    let gpuOverrideCount: UInt32   // since the helper started
    let fanManual: Bool
    let fanTargetRpm: Int32
    let thermalOverride: Bool
    let logSeq: UInt64
}

/* The C layer reports an unmeasured value as NAN. In Swift it is nil, so it can neither be drawn
   as zero nor crash an Int conversion. */
private func measured(_ v: Double) -> Double? { v.isFinite ? v : nil }
private func measuredInt(_ v: Double) -> Int? { v.isFinite ? Int(v.rounded()) : nil }

struct MenuBarData: Sendable, Equatable {
    var totalW: Int?
    var cpuPct: Double?
    var gpuPct: Double?
    var diePeakC: Int?
    var state: Int = 0     // 0=normal, 1=controlled, 2=thermal warning
    var ssdAlert: Bool = false
    var lowPowerMode: Bool = false
}

struct HistorySample: Sendable, Equatable {
    let totalW: Double?    // nil = not measured, drawn as a gap
    let cpuW: Double?
    let gpuW: Double?
    let memoryW: Double?
    let cachesW: Double?
    let screenW: Double?
    let ssdW: Double?

    /* What no row accounts for: the logic board, wireless, power conversion, and estimates that run low. */
    var restW: Double? {
        totalW.map { total in
            max(0, total - [cpuW, gpuW, memoryW, cachesW, screenW, ssdW].reduce(0) { $0 + ($1 ?? 0) })
        }
    }
}

struct SSDSnapshot: Sendable, Equatable {
    var lifetimeBytes: UInt64?   // nil = the drive did not answer the latest read
    var percentUsed: Int?
    var tempC: Int?
    var writeRate: Double?       // bytes per second since the previous read
    var summary: SSDSummary?
}

struct AppsSnapshot: Sendable, Equatable {
    static let rows = 6
    var top: [AppSort: [AppUse]] = [:]   // every order at once, so a click needs no new sample; empty until two exist
    var topWriter: AppUse?
}

private func swapUsedBytes() -> UInt64? {
    var usage = xsw_usage()
    var size = MemoryLayout<xsw_usage>.size
    return sysctlbyname("vm.swapusage", &usage, &size, nil, 0) == 0 ? usage.xsu_used : nil
}

struct SnapshotUpdate: Sendable {
    let cpuPct: Double?
    let cpuTempC: Double?
    let cpuPowerW: Double?
    let gpuPct: Double?
    let gpuTempC: Double?
    let gpuPowerW: Double?
    let gpuOverLimitAverageW: Double?   // set only while the 10 s average really exceeds the limit
    let memUsedGb: Double?
    let memBwGbs: Double?
    let dramPowerW: Double?
    let cachesPowerW: Double?
    let screenPowerW: Double?
    let ssdPowerW: Double?
    let totalPowerW: Double?
    let palmTempC: Double?
    let diePeakTempC: Double?
    let thermalLevel: Int
    let lowPowerMode: Bool
    let fan0Rpm: Double?
    let fan1Rpm: Double?
    let fanMinRpm: Double
    let fanMaxRpm: Double
    let daemonConnected: Bool
    let daemonBusy: Bool
    let daemonStatus: DaemonStatus?
    let ssd: SSDSnapshot
    let apps: AppsSnapshot
    let swapBytes: UInt64?
    let menuBar: MenuBarData
}

struct TelemetryViewState: Equatable {
    var cpuPct: Double?
    var cpuTempC: Double?
    var cpuPowerW: Double?

    var gpuPct: Double?
    var gpuTempC: Double?
    var gpuPowerW: Double?
    var gpuOverLimitAverageW: Double?

    var memUsedGb: Double?
    var memBwGbs: Double?
    var dramPowerW: Double?
    var cachesPowerW: Double?
    var screenPowerW: Double?
    var ssdPowerW: Double?

    var totalPowerW: Double?
    var palmTempC: Double?
    var diePeakTempC: Double?
    var thermalLevel: Int = 0
    var lowPowerMode: Bool = false

    var fan0Rpm: Double?
    var fan1Rpm: Double?
    var fanMinRpm: Double = 0
    var fanMaxRpm: Double = 0

    var daemonConnected: Bool = false
    var daemonBusy: Bool = false
    var thermalOverride: Bool = false

    var ssd = SSDSnapshot()
    var apps = AppsSnapshot()
    var swapBytes: UInt64?

    var history: [HistorySample] = []

    var hasValidFanRange: Bool {
        fanMaxRpm > fanMinRpm && fanMinRpm > 0
    }
}

/* Strictly owned by TelemetryEngine's serial ioQueue. */
final class TelemetryEngine: @unchecked Sendable {
    private let ioQueue = DispatchQueue(label: "dev.ac.anemokey.io", qos: .utility)
    private let logger: EventLogger
    private var sensors: OpaquePointer?
    private var sockFd: Int32 = -1
    private var rxBuffer = Data()
    private var daemonBusy: Bool = false
    private var isStopped: Bool = false
    private var timer: DispatchSourceTimer?
    private var reconnectCounter: Int = 0
    private var popoverVisible: Bool = false
    private var statusPollTick: Int = 0
    private var lastDaemonStatus: DaemonStatus?
    private var lastDaemonLogSeq: UInt64 = 0
    private var lastThermalLevel: Int = -1
    private var wasConnected: Bool = false
    private var wasBusy: Bool = false
    private var ssdNextPollNs: UInt64 = 0
    private var ssd = SSDSnapshot()
    private var ssdAlertLoggedDay: String?
    private let ssdTracker = SSDTracker()
    private var ssdLastRead: (bytes: UInt64, ns: UInt64)?
    private let appSampler = AppUsageSampler()
    private var apps = AppsSnapshot()
    private var appsTick: Int = 0
    private var gpuWatch = GpuLimitWatch()
    private var gpuOverridesSeen: UInt32?
    private var isDisplayAsleep: Bool = false
    private var gpuWasExceeded: Bool = false
    private var gpuContextPending: Bool = false
    private var gpuContextLastNs: UInt64 = 0
    private let onUpdate: @Sendable (SnapshotUpdate) -> Void

    init(logger: EventLogger, onUpdate: @escaping @Sendable (SnapshotUpdate) -> Void) {
        self.logger = logger
        self.onUpdate = onUpdate
    }

    deinit {
        if sockFd >= 0 {
            Darwin.close(sockFd)
            sockFd = -1
        }
        if let s = sensors {
            sensors_destroy(s)
            sensors = nil
        }
    }

    func setPopoverVisible(_ visible: Bool) {
        ioQueue.async { [weak self] in
            guard let self, !self.isStopped else { return }
            self.popoverVisible = visible
            if visible {
                self.statusPollTick = 0
                self.ssdNextPollNs = 0
                /* Take the first of the two samples now, so the list fills in on the next tick. */
                self.appSampler.reset()
                _ = self.appSampler.sample()
                self.appsTick = 0
                self.apps = AppsSnapshot()
            }
        }
    }

    private func schedule(_ t: DispatchSourceTimer, displayAsleep: Bool) {
        if displayAsleep {
            t.schedule(deadline: .now() + 10, repeating: 10, leeway: .seconds(2))
        } else {
            t.schedule(deadline: .now() + 1, repeating: 1, leeway: .milliseconds(100))
        }
    }

    /* Nobody can see the numbers while the display is off, so read them every 10 s instead of every
       second. Fan and GPU limits are held by the helper and SSD totals by the drive itself. */
    func setDisplayAsleep(_ asleep: Bool) {
        ioQueue.async { [weak self] in
            guard let self, !self.isStopped, let t = self.timer else { return }
            self.isDisplayAsleep = asleep
            self.gpuWatch = GpuLimitWatch()   // its window assumes one reading per second
            self.schedule(t, displayAsleep: asleep)
            if !asleep { self.pollOnce() }
        }
    }

    func start(onInitialCheck: @escaping @Sendable (Bool, Bool) -> Void) {
        ioQueue.async { [weak self] in
            guard let self else { return }
            self.sensors = sensors_create()
            if self.sensors == nil {
                self.logger.log(.err, src: "app", "sensors_init_fail")
            }
            let connected = self.connectIfNeeded()
            let busy = self.daemonBusy
            self.pollOnce()
            onInitialCheck(connected, busy)
        }
        let t = DispatchSource.makeTimerSource(queue: ioQueue)
        schedule(t, displayAsleep: false)
        t.setEventHandler { [weak self] in
            self?.pollOnce()
        }
        timer = t
        t.resume()
    }

    func connectSoon(timeoutSeconds: Double = 3.0, completion: @escaping @Sendable (Bool, Bool) -> Void) {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        ioQueue.async { [weak self] in
            self?.attemptConnect(until: deadline, completion: completion)
        }
    }

    private func attemptConnect(until deadline: Date, completion: @escaping @Sendable (Bool, Bool) -> Void) {
        if isStopped {
            completion(false, false)
            return
        }
        if connectIfNeeded() {
            statusPollTick = 0
            pollOnce()
            completion(true, false)
            return
        }
        if daemonBusy {
            completion(false, true)
            return
        }
        if Date() >= deadline {
            completion(false, daemonBusy)
            return
        }
        ioQueue.asyncAfter(deadline: .now() + .milliseconds(100)) { [weak self] in
            self?.attemptConnect(until: deadline, completion: completion)
        }
    }

    func stop() {
        timer?.cancel()
        timer = nil
        ioQueue.sync {
            autoreleasepool {
                isStopped = true
                disconnect(sendReset: true)
                if let s = sensors {
                    sensors_destroy(s)
                    sensors = nil
                }
                readSSD()
                saveSSD()
            }
        }
    }

    /* Only while someone is looking, and every other second so the order stays readable. */
    private func sampleAppsIfVisible() {
        guard popoverVisible else { return }
        defer { appsTick += 1 }
        guard appsTick % 2 == 0, let all = appSampler.sample() else { return }
        var commands: [pid_t: String?] = [:]
        for sort in AppSort.allCases {
            apps.top[sort] = sort.top(all, AppsSnapshot.rows).map { app in
                var app = app
                if commands[app.pid] == nil { commands[app.pid] = AppUsageSampler.command(of: app.pid) }
                app.command = commands[app.pid] ?? nil
                return app
            }
        }
        apps.topWriter = all.max { $0.writeRate < $1.writeRate }.flatMap { $0.writeRate >= 1e6 ? $0 : nil }
    }

    /* macOS sometimes moves the ceiling of a GPU limit, and what sets it off is unknown. Record what
       the Mac was doing at that moment, at most once a minute. The app list needs two samples, so
       the entry is written one tick after the event. */
    private func watchGpuLimit(sample: TelemetrySample, status: DaemonStatus?, lowPowerMode: Bool) {
        let target = status.flatMap { $0.gpuCapped ? Double($0.gpuTargetMw) / 1000 : nil }
        if !isDisplayAsleep { gpuWatch.add(watts: measured(sample.gpu_power_w), targetW: target) }
        /* A lower count means a new helper, which starts from zero. */
        let overrides = status?.gpuOverrideCount
        let overridden = overrides.map { $0 > (gpuOverridesSeen ?? $0) } ?? false
        let exceeded = gpuWatch.isExceeded
        defer {
            gpuOverridesSeen = overrides
            gpuWasExceeded = exceeded
        }

        if gpuContextPending {
            gpuContextPending = false
            let list = popoverVisible ? apps.top[.load] ?? [] : AppSort.load.top(appSampler.sample() ?? [], 3)
            let top = list.prefix(3).map { "\($0.name):\(String(format: "%.1f", $0.cpuPct))%/\($0.gpuPct.map { String(format: "%.0f%%", $0) } ?? "na")" }.joined(separator: ",")
            let text = { (v: Double?) in v.map { String(format: "%.1f", $0) } ?? "na" }
            logger.log(.info, src: "app",
                       "gpu_limit_context target_w=\(text(target)) ceiling_w=\(text(Double(sample.gpu_cap_mw) / 1000)) "
                       + "avg10s_w=\(text(gpuWatch.average)) now_w=\(text(measured(sample.gpu_power_w))) exceeded=\(exceeded ? 1 : 0) "
                       + "gpu_pct=\(text(measured(sample.gpu_usage_pct))) peak_c=\(text(measured(sample.die_peak_temp_c))) "
                       + "thermal=\(sample.thermal_level) low_power=\(lowPowerMode ? 1 : 0) top_apps_cpu_gpu=\(top.isEmpty ? "na" : top)")
        }
        let now = EventLogger.nowMonotonicNs()
        if overridden || (exceeded && !gpuWasExceeded),
           gpuContextLastNs == 0 || now - gpuContextLastNs >= 60_000_000_000 {
            gpuContextLastNs = now
            gpuContextPending = true
            if !popoverVisible {
                appSampler.reset()
                _ = appSampler.sample()
            }
        }
    }

    /* Every 2 s while the popover shows a live write speed, every 60 s otherwise. */
    private func pollSSDIfDue() {
        let now = EventLogger.nowMonotonicNs()
        guard now >= ssdNextPollNs else { return }
        ssdNextPollNs = now + (popoverVisible ? 2 : 60) * 1_000_000_000
        readSSD()
    }

    private func readSSD() {
        /* The drive serves one SMART client at a time, so let go after each reading. */
        let reader = ssd_open()
        defer { ssd_close(reader) }
        var health = SsdHealth()
        guard ssd_read(reader, &health) != 0 else {
            /* The tracker keeps its last good value and catches up on the next poll. */
            ssdLastRead = nil
            ssd = SSDSnapshot(summary: ssd.summary)
            return
        }
        let now = EventLogger.nowMonotonicNs()
        var rate: Double?
        if let last = ssdLastRead, health.bytes_written >= last.bytes, now > last.ns {
            rate = Double(health.bytes_written - last.bytes) / (Double(now - last.ns) / 1e9)
        }
        ssdLastRead = (health.bytes_written, now)
        ssdTracker.record(lifetimeBytes: health.bytes_written)
        ssd = SSDSnapshot(lifetimeBytes: health.bytes_written,
                          percentUsed: Int(health.percent_used),
                          tempC: Int(health.temp_c),
                          writeRate: rate,
                          summary: ssdTracker.summary)
        if let sum = ssd.summary, sum.isOverAlert, ssdAlertLoggedDay != sum.day {
            ssdAlertLoggedDay = sum.day
            logger.log(.warn, src: "app",
                       "ssd_write_alert today_gb=\(sum.todayBytes / 1_000_000_000) limit_gb=\(sum.alertBytes / 1_000_000_000)")
        }
    }

    private func saveSSD() {
        if !ssdTracker.save() {
            logger.log(.warn, src: "app", "ssd_history_save_fail")
        }
    }

    func sendControl(_ cmd: String, completion: @escaping @Sendable (String?, DaemonStatus?, Bool, Bool) -> Void) {
        ioQueue.async { [weak self] in
            guard let self else { return }
            autoreleasepool {
                _ = self.connectIfNeeded()
                let resp = self.sendCommand(cmd)
                let ok = (resp?.hasPrefix("OK") == true)
                self.logger.log(
                    ok ? .info : .warn,
                    src: "app",
                    "control_cmd cmd=\(cmd) resp=\(resp ?? "nil")"
                )
                var status: DaemonStatus? = nil
                if self.sockFd >= 0 {
                    status = self.queryDaemonStatus()
                }
                completion(resp, status, self.sockFd >= 0, self.daemonBusy)
            }
        }
    }

    private func closeSocket() {
        if sockFd >= 0 {
            Darwin.close(sockFd)
            sockFd = -1
        }
        rxBuffer.removeAll(keepingCapacity: true)
        lastDaemonStatus = nil
        if wasConnected && !isStopped {
            wasConnected = false
            logger.log(.warn, src: "app", "daemon_disconnected")
        }
    }

    private func connectIfNeeded() -> Bool {
        if sockFd >= 0 {
            return true
        }
        if Darwin.access(kDaemonSocketPath, F_OK) != 0 {
            daemonBusy = false
            wasBusy = false
            return false
        }
        let s = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        if s < 0 {
            return false
        }
        var one: Int32 = 1
        setsockopt(s, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        var tv = timeval(tv_sec: 2, tv_usec: 0)
        setsockopt(s, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(s, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(kDaemonSocketPath.utf8CString)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        guard pathBytes.count <= maxLen else {
            Darwin.close(s)
            return false
        }
        withUnsafeMutableBytes(of: &addr.sun_path) { rawBuf in
            for i in 0..<pathBytes.count {
                rawBuf[i] = UInt8(bitPattern: pathBytes[i])
            }
        }
        let res = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                Darwin.connect(s, saPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        if res != 0 {
            Darwin.close(s)
            daemonBusy = false
            wasBusy = false
            return false
        }
        sockFd = s
        rxBuffer.removeAll(keepingCapacity: true)

        /* Probe immediately with PING to distinguish accepted lease vs ERR busy. */
        if let pong = sendCommand("PING") {
            if pong == "OK pong" {
                daemonBusy = false
                wasBusy = false
                if !wasConnected {
                    wasConnected = true
                    logger.log(.info, src: "app", "daemon_connected")
                }
                return true
            }
            if pong.contains("ERR busy") {
                daemonBusy = true
                if !wasBusy {
                    wasBusy = true
                    logger.log(.warn, src: "app", "daemon_busy")
                }
                closeSocket()
                return false
            }
        }
        closeSocket()
        return false
    }

    private func disconnect(sendReset: Bool) {
        if sockFd >= 0 {
            if sendReset {
                if let resp = sendCommand("RESET"), resp.hasPrefix("OK") {
                    drainDaemonLogs(since: lastDaemonLogSeq)
                }
            }
            closeSocket()
        }
    }

    private func writeAll(_ wire: String) -> Bool {
        guard sockFd >= 0 else { return false }
        let bytes = Array(wire.utf8)
        var offset = 0
        while offset < bytes.count {
            let n = bytes.withUnsafeBytes { rawBuf -> ssize_t in
                guard let base = rawBuf.baseAddress else { return -1 }
                return Darwin.write(sockFd, base.advanced(by: offset), bytes.count - offset)
            }
            if n < 0 {
                if errno == EINTR { continue }
                return false
            }
            if n == 0 { return false }
            offset += n
        }
        return true
    }

    private func readLine() -> String? {
        guard sockFd >= 0 else { return nil }
        var tmp = [UInt8](repeating: 0, count: 512)
        while true {
            if let nlIdx = rxBuffer.firstIndex(of: UInt8(ascii: "\n")) {
                let lineData = rxBuffer.subdata(in: 0..<nlIdx)
                rxBuffer.removeSubrange(0...nlIdx)
                return String(data: lineData, encoding: .utf8)?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if rxBuffer.count > 4096 {
                closeSocket()
                return nil
            }
            let n = Darwin.read(sockFd, &tmp, tmp.count)
            if n < 0 {
                if errno == EINTR { continue }
                closeSocket()
                return nil
            }
            if n == 0 {
                closeSocket()
                return nil
            }
            rxBuffer.append(tmp, count: n)
        }
    }

    private func sendCommand(_ command: String) -> String? {
        guard sockFd >= 0 else { return nil }
        let wire = command.hasSuffix("\n") ? command : command + "\n"
        if !writeAll(wire) {
            closeSocket()
            return nil
        }
        guard let line = readLine() else {
            return nil
        }
        if line.contains("ERR busy") {
            daemonBusy = true
            closeSocket()
        }
        return line
    }

    private func drainDaemonLogs(since: UInt64) {
        guard sockFd >= 0 else { return }
        if !writeAll("LOGS \(since)\n") {
            closeSocket()
            return
        }
        for _ in 0..<256 {
            guard let line = readLine() else { return }
            if line.hasPrefix("OK logs ") {
                let tail = line.dropFirst(8)
                if let head = UInt64(tail), head > lastDaemonLogSeq {
                    lastDaemonLogSeq = head
                }
                return
            }
            if line.hasPrefix("ERR ") {
                return
            }
            if line.hasPrefix("DROPPED ") {
                let countStr = String(line.dropFirst(8))
                logger.log(.warn, src: "daemon", "log_ring_dropped count=\(countStr)")
                continue
            }
            if line.hasPrefix("LOG ") {
                let rest = line.dropFirst(4)
                let parts = rest.split(separator: " ", maxSplits: 3, omittingEmptySubsequences: false)
                if parts.count == 4,
                   let seq = UInt64(parts[0]),
                   let epochMs = Int64(parts[1]) {
                    let level = LogLevel.parse(String(parts[2]))
                    let msg = String(parts[3])
                    if seq > lastDaemonLogSeq {
                        lastDaemonLogSeq = seq
                    }
                    logger.log(level, src: "daemon", msg, epochMs: epochMs)
                }
            }
        }
    }

    private func queryDaemonStatus() -> DaemonStatus? {
        guard let resp = sendCommand("STATUS"), resp.hasPrefix("OK ") else {
            return nil
        }
        let jsonStr = String(resp.dropFirst(3))
        guard let data = jsonStr.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        let gpuCapped = ((obj["gpu_capped"] as? NSNumber)?.intValue ?? 0) != 0
        let gpuTargetMw = Int32((obj["gpu_target_mw"] as? NSNumber)?.intValue ?? 0)
        let gpuOverrideCount = (obj["gpu_override_count"] as? NSNumber)?.uint32Value ?? 0
        let fanManual = ((obj["fan_manual"] as? NSNumber)?.intValue ?? 0) != 0
        let fanTargetRpm = Int32((obj["fan_target_rpm"] as? NSNumber)?.intValue ?? 0)
        let thermalOverride = ((obj["thermal_override"] as? NSNumber)?.intValue ?? 0) != 0
        let logSeq = (obj["log_seq"] as? NSNumber)?.uint64Value ?? 0
        let status = DaemonStatus(
            gpuCapped: gpuCapped,
            gpuTargetMw: gpuTargetMw,
            gpuOverrideCount: gpuOverrideCount,
            fanManual: fanManual,
            fanTargetRpm: fanTargetRpm,
            thermalOverride: thermalOverride,
            logSeq: logSeq
        )
        lastDaemonStatus = status
        if logSeq < lastDaemonLogSeq {
            lastDaemonLogSeq = 0
        }
        if logSeq > lastDaemonLogSeq {
            drainDaemonLogs(since: lastDaemonLogSeq)
        }
        return status
    }

    private func pollOnce() {
        autoreleasepool {
            guard let s = sensors else { return }
            /* The temperature sensors are the costly part of a sample. While nobody is looking they
               only matter during a handover, when the menu bar shows the temperature. */
            sensors_set_temp_stride(s, popoverVisible ? 1 : (lastDaemonStatus?.thermalOverride == true ? 2 : 10))
            var sample = TelemetrySample()
            guard sensors_sample(s, &sample) != 0 else {
                logger.log(.warn, src: "app", "sensors_sample_fail")
                return
            }

            let curThermal = Int(sample.thermal_level)
            if lastThermalLevel >= 0 && curThermal != lastThermalLevel {
                logger.log(
                    curThermal >= 2 ? .warn : .info,
                    src: "app",
                    "thermal_pressure_change from=\(lastThermalLevel) to=\(curThermal)"
                )
            }
            lastThermalLevel = curThermal
            pollSSDIfDue()
            sampleAppsIfVisible()

            reconnectCounter += 1
            let retryInterval = daemonBusy ? 6 : 3
            if sockFd < 0 && reconnectCounter % retryInterval == 0 {
                _ = connectIfNeeded()   // also clears "busy" once the other session is gone
            }

            var dStatus: DaemonStatus? = nil
            if sockFd >= 0 {
                let shouldQuery = popoverVisible || lastDaemonStatus == nil || (statusPollTick % 2 == 0)
                statusPollTick += 1
                if shouldQuery {
                    dStatus = queryDaemonStatus()
                } else {
                    dStatus = lastDaemonStatus
                }
            }
            logger.periodicFlushIfNeeded()

            let connected = (sockFd >= 0 && dStatus != nil)
            let overrideFlag = dStatus?.thermalOverride ?? false

            /* Whether a limit is set comes from anemokeyd's lease; whether it holds, from GpuLimitWatch. */
            let gpuCapped = dStatus?.gpuCapped ?? false
            let fanManual = dStatus?.fanManual == true || sample.fan_mode.0 > 0 || sample.fan_mode.1 > 0

            /* Without a temperature the handover means dead sensors, not heat. */
            let barState = overrideFlag && sample.die_peak_temp_c.isFinite ? 2 : ((gpuCapped || fanManual) ? 1 : 0)
            let lowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled
            watchGpuLimit(sample: sample, status: dStatus, lowPowerMode: lowPowerMode)
            let menuBar = MenuBarData(
                totalW: measuredInt(sample.total_power_w),
                cpuPct: measured(sample.cpu_usage_pct),
                gpuPct: measured(sample.gpu_usage_pct),
                diePeakC: measuredInt(sample.die_peak_temp_c),
                state: barState,
                lowPowerMode: lowPowerMode
            )
            let gpuW = measured(sample.gpu_power_w).map { $0 + (measured(sample.gpu_sram_power_w) ?? 0) }

            let update = SnapshotUpdate(
                cpuPct: measured(sample.cpu_usage_pct),
                cpuTempC: measured(sample.cpu_temp_c),
                cpuPowerW: measured(sample.cpu_power_w),
                gpuPct: measured(sample.gpu_usage_pct),
                gpuTempC: measured(sample.gpu_temp_c),
                gpuPowerW: gpuW,
                gpuOverLimitAverageW: gpuWatch.isExceeded ? gpuWatch.average : nil,
                memUsedGb: measured(sample.mem_used_gb),
                memBwGbs: measured(sample.mem_bw_gbs),
                dramPowerW: measured(sample.dram_power_w),
                cachesPowerW: measured(sample.caches_power_w),
                screenPowerW: measured(sample.screen_power_w),
                ssdPowerW: measured(sample.ssd_power_w),
                totalPowerW: measured(sample.total_power_w),
                palmTempC: measured(sample.palm_temp_c),
                diePeakTempC: measured(sample.die_peak_temp_c),
                thermalLevel: curThermal,
                lowPowerMode: lowPowerMode,
                fan0Rpm: measured(sample.fan_rpm.0),
                fan1Rpm: measured(sample.fan_rpm.1),
                fanMinRpm: sample.fan_min_rpm,
                fanMaxRpm: sample.fan_max_rpm,
                daemonConnected: connected,
                daemonBusy: daemonBusy,
                daemonStatus: dStatus,
                ssd: ssd,
                apps: apps,
                swapBytes: swapUsedBytes(),
                menuBar: menuBar
            )
            onUpdate(update)
        }
    }
}

@MainActor
final class MonitorModel: ObservableObject {
    static let maxHistoryCount = 90

    /* Consolidated read-only telemetry snapshot; mutated ONLY while the popover or window shows
       (0 objectWillChange fires/sec while closed, 1/sec while open). */
    @Published private(set) var viewState = TelemetryViewState()

    /* UI control state: ON = limit engaged, OFF = Auto */
    @Published var isUnlocking: Bool = false
    @Published var statusNote: String = ""
    @Published var gpuCapEnabled: Bool = false
    @Published var gpuSliderWatts: Double = 45
    @Published var gpuCustom: Bool = false   // the slider is open, even if it sits on a preset value
    @Published var fanHoldEnabled: Bool = false
    /* Manual starts from the last speed that was set, also after a restart. */
    private static let fanRpmKey = "manualFanRpm"
    @Published var fanSliderRpm: Double = UserDefaults.standard.object(forKey: fanRpmKey) as? Double ?? 4000

    var isEditingGpuSlider: Bool = false
    var isEditingFanSlider: Bool = false
    var onStatusBarUpdate: ((MenuBarData) -> Void)?

    let logger = EventLogger()

    private var latestViewState = TelemetryViewState()
    private(set) var isPopoverVisible: Bool = false
    private var engine: TelemetryEngine?
    private var pendingAuthProc: Process?
    private var syncedFromDaemonOnce: Bool = false
    private var pendingCommands: Int = 0
    /* Kept across launches; written only when a new day's alert has been seen. */
    private var ssdAlertSeenDay: String? = UserDefaults.standard.string(forKey: "ssdAlertSeenDay") {
        didSet { if ssdAlertSeenDay != oldValue { UserDefaults.standard.set(ssdAlertSeenDay, forKey: "ssdAlertSeenDay") } }
    }
    private var isDisplayAsleep: Bool = false

    var hasValidFanRange: Bool {
        latestViewState.hasValidFanRange
    }

    var roundedFanTargetRpm: Int {
        guard hasValidFanRange else { return Int(fanSliderRpm.rounded()) }
        let lo = Int(latestViewState.fanMinRpm.rounded(.up))
        let hi = Int(latestViewState.fanMaxRpm.rounded(.down))
        let snapped = Int((fanSliderRpm / 100.0).rounded()) * 100
        return snapped + 50 > hi ? hi : max(snapped, lo)   // the maximum is not a round number
    }

    static let customGpuChoice = "custom"

    /* One choice replaces the old toggle, preset, and slider trio. */
    var gpuChoice: String {
        guard gpuCapEnabled else { return "auto" }
        if gpuCustom { return Self.customGpuChoice }
        return kPresets.first { $0.gpuWatts == Int(gpuSliderWatts.rounded()) }?.id ?? Self.customGpuChoice
    }

    func chooseGpu(_ id: String) {
        gpuCustom = (id == Self.customGpuChoice)
        if gpuCustom {
            setIfChanged(\.gpuCapEnabled, true)
            commitControls()
        } else if let preset = kPresets.first(where: { $0.id == id }) {
            applyPreset(preset)
        }
    }

    func chooseFanManual(_ manual: Bool) {
        setIfChanged(\.fanHoldEnabled, manual)
        commitControls()
    }

    private var bundledHelperPath: String? {
        let bundled = Bundle.main.bundleURL
            .appendingPathComponent("Contents/MacOS/anemokeyd").path
        if FileManager.default.isExecutableFile(atPath: bundled) {
            return bundled
        }
        return nil
    }

    private func setIfChanged<T: Equatable>(_ keyPath: ReferenceWritableKeyPath<MonitorModel, T>, _ value: T) {
        if self[keyPath: keyPath] != value {
            self[keyPath: keyPath] = value
        }
    }

    private func publishViewStateIfVisible() {
        if isPopoverVisible && viewState != latestViewState {
            viewState = latestViewState
        }
    }

    func setPopoverVisible(_ visible: Bool) {
        isPopoverVisible = visible
        engine?.setPopoverVisible(visible)
        if visible {
            /* These are from the last time someone looked. */
            latestViewState.apps = AppsSnapshot()
            latestViewState.ssd.writeRate = nil
            viewState = latestViewState
            acknowledgeSSDAlertIfVisible()
        }
    }

    /* The charts are one reading per second, so they restart after the display has been off. */
    func setDisplayAsleep(_ asleep: Bool) {
        isDisplayAsleep = asleep
        latestViewState.history.removeAll()
        engine?.setDisplayAsleep(asleep)
    }

    /* Opening the popover shows the details, so the menu bar stops flagging that day. */
    private func acknowledgeSSDAlertIfVisible() {
        if isPopoverVisible, let sum = latestViewState.ssd.summary, sum.isOverAlert {
            ssdAlertSeenDay = sum.day
        }
    }

    func start() {
        logger.log(.info, src: "app", "app_start pid=\(getpid())")
        let eng = TelemetryEngine(logger: logger) { [weak self] update in
            DispatchQueue.main.async {
                self?.applyUpdate(update)
            }
        }
        engine = eng
        eng.start { [weak self] connected, busy in
            DispatchQueue.main.async {
                guard let self else { return }
                if !connected && !busy {
                    self.requestSessionUnlock()
                }
            }
        }
    }

    private static func hasPamTidEnabled() -> Bool {
        for path in ["/etc/pam.d/sudo_local", "/etc/pam.d/sudo"] {
            guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { continue }
            for raw in text.split(separator: "\n") {
                let line = raw.trimmingCharacters(in: .whitespaces)
                if line.isEmpty || line.hasPrefix("#") { continue }
                if line.contains("pam_tid.so") { return true }
            }
        }
        return false
    }

    private func connectAfterUnlock() {
        engine?.connectSoon(timeoutSeconds: 3.0) { [weak self] connected, busy in
            DispatchQueue.main.async {
                guard let self, self.engine != nil else { return }
                self.setIfChanged(\.isUnlocking, false)
                self.latestViewState.daemonConnected = connected
                self.latestViewState.daemonBusy = busy
                if !connected && !busy {
                    self.setIfChanged(\.statusNote, "Helper started but socket timed out")
                    self.logger.log(.warn, src: "app", "auth_timeout")
                } else if connected {
                    self.setIfChanged(\.statusNote, "")
                }
                self.publishViewStateIfVisible()
            }
        }
    }

    func requestSessionUnlock() {
        guard !latestViewState.daemonConnected, !latestViewState.daemonBusy, !isUnlocking else { return }
        guard let helperPath = bundledHelperPath else {
            setIfChanged(\.statusNote, "Session helper binary not found inside bundle")
            logger.log(.err, src: "app", "auth_fail reason=missing_helper")
            return
        }
        setIfChanged(\.isUnlocking, true)
        setIfChanged(\.statusNote, "")
        let uidArg = String(getuid())
        let pidArg = String(getpid())

        if Self.hasPamTidEnabled() {
            logger.log(.info, src: "app", "auth_start method=touchid")
            launchViaSudoTouchID(helperPath: helperPath, uidArg: uidArg, pidArg: pidArg)
        } else {
            logger.log(.info, src: "app", "auth_start method=osascript")
            launchViaOsascriptPassword(helperPath: helperPath, uidArg: uidArg, pidArg: pidArg)
        }
    }

    /* Native macOS Touch ID elevation via PTY-backed sudo (pam_tid.so in /etc/pam.d/sudo_local).
       If Touch ID falls through to password prompt (Use Password / lid closed / cancel),
       aborts the PTY cleanly and falls back to the native macOS password dialog. */
    private func launchViaSudoTouchID(helperPath: String, uidArg: String, pidArg: String) {
        let promptMarker = "__ANEMOKEY_PW__"
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/script")
        /* Ignore SIGHUP before spawning anemokeyd so closing the launcher PTY right after
           sudo exits cannot kill the helper while dyld is still loading. Positional args
           ($1/$2/$3) avoid any shell interpolation. */
        proc.arguments = [
            "-q", "-F", "/dev/null",
            "/usr/bin/sudo", "-k", "-p", promptMarker, "--",
            "/bin/sh", "-c",
            "trap '' HUP; \"$1\" --uid \"$2\" --watch-pid \"$3\" </dev/null >/dev/null 2>&1 &",
            "_", helperPath, uidArg, pidArg,
        ]
        let inPipe = Pipe()
        let outPipe = Pipe()
        proc.standardInput = inPipe
        proc.standardOutput = outPipe
        proc.standardError = outPipe

        do {
            try proc.run()
        } catch {
            logger.log(.info, src: "app", "auth_fallback reason=touchid_spawn_error")
            launchViaOsascriptPassword(helperPath: helperPath, uidArg: uidArg, pidArg: pidArg)
            return
        }
        /* Ensure parent releases child-side pipe ends so EOF arrives immediately on exit. */
        try? outPipe.fileHandleForWriting.close()
        try? inPipe.fileHandleForReading.close()
        pendingAuthProc = proc

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let outFd = outPipe.fileHandleForReading.fileDescriptor
            let markerBytes = Array(promptMarker.utf8)
            var accum = [UInt8]()
            var buf = [UInt8](repeating: 0, count: 256)
            var fellThrough = false

            while true {
                let n = Darwin.read(outFd, &buf, buf.count)
                if n > 0 {
                    accum.append(contentsOf: buf[0..<n])
                    if !fellThrough && accum.count >= markerBytes.count {
                        if String(decoding: accum, as: UTF8.self).contains(promptMarker) {
                            fellThrough = true
                            let ctrlC = Data([0x03])
                            try? inPipe.fileHandleForWriting.write(contentsOf: ctrlC)
                            try? inPipe.fileHandleForWriting.close()
                            if proc.isRunning {
                                proc.terminate()
                            }
                        }
                    }
                    if accum.count > 4096 {
                        accum.removeFirst(accum.count - 1024)
                    }
                } else if n == 0 {
                    break
                } else if errno != EINTR {
                    break
                }
            }
            try? inPipe.fileHandleForWriting.close()
            try? outPipe.fileHandleForReading.close()
            proc.waitUntilExit()
            let ok = (!fellThrough && proc.terminationStatus == 0)

            DispatchQueue.main.async {
                guard let self else { return }
                if self.pendingAuthProc === proc {
                    self.pendingAuthProc = nil
                }
                guard self.engine != nil else {
                    self.setIfChanged(\.isUnlocking, false)
                    return
                }
                if ok {
                    self.connectAfterUnlock()
                } else {
                    self.logger.log(.info, src: "app", "auth_fallback reason=\(fellThrough ? "password_prompt" : "touchid_exit_\(proc.terminationStatus)")")
                    self.launchViaOsascriptPassword(helperPath: helperPath, uidArg: uidArg, pidArg: pidArg)
                }
            }
        }
    }

    private func launchViaOsascriptPassword(helperPath: String, uidArg: String, pidArg: String) {
        let script = """
        on run argv
            set binPath to quoted form of (item 1 of argv)
            set uidArg to quoted form of (item 2 of argv)
            set pidArg to quoted form of (item 3 of argv)
            do shell script binPath & " --uid " & uidArg & " --watch-pid " & pidArg & " >/dev/null 2>&1 </dev/null &" with prompt "Anemokey needs administrator access to control fans and GPU power for this session." with administrator privileges
        end run
        """
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        proc.arguments = ["-e", script, helperPath, uidArg, pidArg]
        let errPipe = Pipe()
        proc.standardError = errPipe
        proc.standardOutput = Pipe()

        do {
            try proc.run()
        } catch {
            setIfChanged(\.isUnlocking, false)
            setIfChanged(\.statusNote, "Auth failed")
            logger.log(.warn, src: "app", "auth_fail reason=osascript_spawn_error")
            return
        }
        pendingAuthProc = proc

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            proc.waitUntilExit()
            let ok = (proc.terminationStatus == 0)
            var errMsg = ""
            if !ok {
                let data = errPipe.fileHandleForReading.readDataToEndOfFile()
                errMsg = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            }

            DispatchQueue.main.async {
                guard let self else { return }
                if self.pendingAuthProc === proc {
                    self.pendingAuthProc = nil
                }
                guard self.engine != nil else {
                    self.setIfChanged(\.isUnlocking, false)
                    return
                }
                if !ok {
                    self.setIfChanged(\.isUnlocking, false)
                    if errMsg.contains("-128") || errMsg.lowercased().contains("canceled") {
                        self.setIfChanged(\.statusNote, "")
                        self.logger.log(.info, src: "app", "auth_fail reason=canceled")
                    } else if !errMsg.isEmpty {
                        self.setIfChanged(\.statusNote, "Auth failed")
                        self.logger.log(.warn, src: "app", "auth_fail reason=osascript_error exit=\(proc.terminationStatus)")
                    } else {
                        self.logger.log(.warn, src: "app", "auth_fail reason=osascript_exit_\(proc.terminationStatus)")
                    }
                    return
                }
                self.connectAfterUnlock()
            }
        }
    }

    func stop() {
        if let proc = pendingAuthProc, proc.isRunning {
            proc.terminate()
        }
        pendingAuthProc = nil
        engine?.stop()
        engine = nil
        logger.log(.info, src: "app", "app_stop")
        logger.flushAndClose()
    }

    private func reconcileControls(from st: DaemonStatus) {
        latestViewState.thermalOverride = st.thermalOverride
        if !isEditingGpuSlider {
            setIfChanged(\.gpuCapEnabled, st.gpuCapped)
            if st.gpuCapped && st.gpuTargetMw > 0 {
                let w = min(max(Double(st.gpuTargetMw) / 1000.0, 5.0), 95.0)
                setIfChanged(\.gpuSliderWatts, w)
            }
        }
        if !isEditingFanSlider {
            setIfChanged(\.fanHoldEnabled, st.fanManual)
            if st.fanManual && st.fanTargetRpm > 0 && hasValidFanRange {
                let rpm = min(max(Double(st.fanTargetRpm), latestViewState.fanMinRpm), latestViewState.fanMaxRpm)
                setIfChanged(\.fanSliderRpm, rpm)
            }
        }
    }

    private func applyUpdate(_ u: SnapshotUpdate) {
        var next = latestViewState
        next.cpuPct = u.cpuPct
        next.cpuTempC = u.cpuTempC
        next.cpuPowerW = u.cpuPowerW
        next.gpuPct = u.gpuPct
        next.gpuTempC = u.gpuTempC
        next.gpuPowerW = u.gpuPowerW
        next.gpuOverLimitAverageW = u.gpuOverLimitAverageW
        next.memUsedGb = u.memUsedGb
        next.memBwGbs = u.memBwGbs
        next.dramPowerW = u.dramPowerW
        next.cachesPowerW = u.cachesPowerW
        next.screenPowerW = u.screenPowerW
        next.ssdPowerW = u.ssdPowerW
        next.totalPowerW = u.totalPowerW
        next.palmTempC = u.palmTempC
        next.diePeakTempC = u.diePeakTempC
        next.thermalLevel = u.thermalLevel
        next.lowPowerMode = u.lowPowerMode

        next.ssd = u.ssd
        next.apps = u.apps
        next.swapBytes = u.swapBytes
        if !isDisplayAsleep {
            next.history.append(HistorySample(
                totalW: u.totalPowerW, cpuW: u.cpuPowerW, gpuW: u.gpuPowerW, memoryW: u.dramPowerW,
                cachesW: u.cachesPowerW, screenW: u.screenPowerW, ssdW: u.ssdPowerW))
        }
        if next.history.count > Self.maxHistoryCount {
            next.history.removeFirst(next.history.count - Self.maxHistoryCount)
        }
        next.fan0Rpm = u.fan0Rpm
        next.fan1Rpm = u.fan1Rpm
        if u.fanMaxRpm > u.fanMinRpm && u.fanMinRpm > 0 {
            next.fanMinRpm = u.fanMinRpm
            next.fanMaxRpm = u.fanMaxRpm
            if !isEditingFanSlider {
                let clamped = min(max(fanSliderRpm, u.fanMinRpm), u.fanMaxRpm)
                setIfChanged(\.fanSliderRpm, clamped)
            }
        }

        let wasConnected = latestViewState.daemonConnected
        let wasBusy = latestViewState.daemonBusy
        next.daemonConnected = u.daemonConnected
        next.daemonBusy = u.daemonBusy
        latestViewState = next

        if let st = u.daemonStatus {
            latestViewState.thermalOverride = st.thermalOverride
            if pendingCommands == 0 && (!wasConnected || !syncedFromDaemonOnce || (!isEditingGpuSlider && !isEditingFanSlider)) {
                reconcileControls(from: st)
                syncedFromDaemonOnce = true
            }
        } else if !u.daemonConnected {
            syncedFromDaemonOnce = false
            latestViewState.thermalOverride = false
        }

        if u.daemonBusy {
            setIfChanged(\.statusNote, "Session busy (another Anemokey instance is connected)")
        } else if u.daemonConnected && !wasConnected {
            setIfChanged(\.statusNote, "")
        } else if wasConnected && !u.daemonConnected {
            setIfChanged(\.statusNote, "Session ended (click Unlock to resume)")
        } else if wasBusy && !u.daemonBusy && statusNote.hasPrefix("Session busy") {
            setIfChanged(\.statusNote, "")
        }

        publishViewStateIfVisible()
        acknowledgeSSDAlertIfVisible()
        var bar = u.menuBar
        bar.ssdAlert = u.ssd.summary.map { $0.isOverAlert && $0.day != ssdAlertSeenDay } ?? false
        onStatusBarUpdate?(bar)
    }

    func applyPreset(_ preset: GpuPreset) {
        if let w = preset.gpuWatts {
            setIfChanged(\.gpuCapEnabled, true)
            setIfChanged(\.gpuSliderWatts, Double(w))
        } else {
            setIfChanged(\.gpuCapEnabled, false)
        }
        commitControls()
    }

    func resetToAuto() {
        guard let engine else { return }
        setIfChanged(\.gpuCapEnabled, false)
        setIfChanged(\.fanHoldEnabled, false)
        gpuCustom = false
        pendingCommands += 1
        engine.sendControl("RESET") { [weak self] resp, st, connected, busy in
            DispatchQueue.main.async {
                guard let self else { return }
                self.pendingCommands = max(0, self.pendingCommands - 1)
                self.latestViewState.daemonConnected = connected
                self.latestViewState.daemonBusy = busy
                if let st, self.pendingCommands == 0 {
                    self.reconcileControls(from: st)
                }
                if let resp, resp.hasPrefix("OK") {
                    self.setIfChanged(\.statusNote, "")
                } else if let resp {
                    self.setIfChanged(\.statusNote, resp)
                } else {
                    self.setIfChanged(\.statusNote, busy ? "Session busy" : "Session not unlocked")
                }
                self.publishViewStateIfVisible()
            }
        }
    }

    func commitControls() {
        guard let engine else { return }
        let gpuToken = gpuCapEnabled ? "\(Int(gpuSliderWatts.rounded()) * 1000)" : "auto"
        let rpm = (fanHoldEnabled && hasValidFanRange) ? roundedFanTargetRpm : nil
        let rpmToken = rpm.map(String.init) ?? "auto"
        let cmd = "SET gpu=\(gpuToken) rpm=\(rpmToken)"

        pendingCommands += 1
        engine.sendControl(cmd) { [weak self] resp, st, connected, busy in
            DispatchQueue.main.async {
                guard let self else { return }
                self.pendingCommands = max(0, self.pendingCommands - 1)
                self.latestViewState.daemonConnected = connected
                self.latestViewState.daemonBusy = busy
                if let st, self.pendingCommands == 0 {
                    self.reconcileControls(from: st)
                }
                if let resp, resp.hasPrefix("OK") {
                    self.setIfChanged(\.statusNote, "")
                    if let rpm, UserDefaults.standard.double(forKey: Self.fanRpmKey) != Double(rpm) {
                        UserDefaults.standard.set(Double(rpm), forKey: Self.fanRpmKey)
                    }
                } else if let resp {
                    self.setIfChanged(\.statusNote, resp)
                } else {
                    self.setIfChanged(\.statusNote, busy ? "Session busy" : "Session not unlocked")
                }
                self.publishViewStateIfVisible()
            }
        }
    }
}

struct LoadSample: Equatable {
    let cpu: Double?   // percent; nil = not measured, drawn as a break
    let gpu: Double?
}

private struct MenuBarRenderKey: Equatable {
    let data: MenuBarData
    let loads: [LoadSample]
    let appearanceName: NSAppearance.Name
}

private let kMenuBarPlotSeconds = 40

/* Fill the area between the horizon (y = 0) and the load curve. One point wide per second, newest
   at the right edge. Unmeasured seconds split the curve instead of dropping it to zero. */
private func fillLoadCurve(_ values: [Double?], width: CGFloat, height: CGFloat) {
    let step = width / CGFloat(kMenuBarPlotSeconds - 1)
    let firstX = width - CGFloat(values.count - 1) * step
    var run: [NSPoint] = []
    func finishRun() {
        defer { run.removeAll() }
        guard let first = run.first, let last = run.last, run.count > 1 else { return }
        let path = NSBezierPath()
        path.move(to: NSPoint(x: first.x, y: 0))
        path.line(to: first)
        for (a, b) in zip(run, run.dropFirst()) {
            let mid = (a.x + b.x) / 2
            path.curve(to: b, controlPoint1: NSPoint(x: mid, y: a.y), controlPoint2: NSPoint(x: mid, y: b.y))
        }
        path.line(to: NSPoint(x: last.x, y: 0))
        path.close()
        path.fill()
    }
    for (i, value) in values.enumerated() {
        guard let value else { finishRun(); continue }
        run.append(NSPoint(x: firstX + CGFloat(i) * step, y: CGFloat(min(max(value, 0), 100)) / 100 * height))
    }
    finishRun()
}

/* Green, orange, then pink as load rises. Averaged over 5 seconds so a brief spike does not flash. */
private func loadColor(_ values: [Double?]) -> NSColor {
    let recent = values.suffix(5).compactMap { $0 }
    guard !recent.isEmpty else { return Ink.loadLowNS }
    switch recent.reduce(0, +) / Double(recent.count) {
    case ..<50: return Ink.loadLowNS
    case ..<80: return Ink.loadRaisedNS
    default: return Ink.loadHighNS
    }
}

/* Menu bar item: total watts stacked over the last 40 seconds of load to stay narrow, drawn about one horizon with CPU
   rising above it and GPU mirrored below. Position says which is which; colour says how
   busy it is.
   The number turns blue while a GPU limit or fan speed is held, otherwise yellow in Low Power
   Mode. It gives way to the die temperature while macOS has taken the fans because of heat, and
   to "SSD!" once a day's writes pass the alert level, until the popover is opened. */
private func makeMenuBarImage(data: MenuBarData, loads: [LoadSample], appearance: NSAppearance) -> NSImage {
    let label: String
    let color: NSColor
    if data.state == 2 {
        label = "\(data.diePeakC.map(String.init) ?? "–")°!"
        color = Ink.warningNS
    } else if data.ssdAlert {
        label = "SSD!"
        color = Ink.warningNS
    } else {
        label = "\(data.totalW.map(String.init) ?? "–")W"
        color = data.state == 1 ? Ink.heldNS : (data.lowPowerMode ? Ink.lowPowerNS : .labelColor)
    }
    let text = NSAttributedString(string: label, attributes: [
        .font: NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .semibold), .foregroundColor: color,
    ])
    let textSize = text.size()
    let half: CGFloat = 4.5, horizon: CGFloat = 5.5
    let size = NSSize(width: max(30, ceil(textSize.width)), height: 22)

    let img = NSImage(size: size, flipped: false) { _ in
        appearance.performAsCurrentDrawingAppearance {
            text.draw(at: NSPoint(x: (size.width - textSize.width) / 2, y: size.height - textSize.height + 0.5))

            NSColor.labelColor.withAlphaComponent(0.55).setFill()
            NSRect(x: 0, y: horizon - 0.25, width: size.width, height: 0.5).fill()   // the horizon stays when idle

            for (values, direction) in [(loads.map(\.cpu), CGFloat(1)), (loads.map(\.gpu), CGFloat(-1))] {
                NSGraphicsContext.saveGraphicsState()
                let t = NSAffineTransform()
                t.translateX(by: 0, yBy: horizon + direction * 0.25)
                t.scaleX(by: 1, yBy: direction)
                t.concat()
                loadColor(values).setFill()
                fillLoadCurve(values, width: size.width, height: half)
                NSGraphicsContext.restoreGraphicsState()
            }
        }
        return true
    }
    img.isTemplate = false
    return img
}

private func menuBarDescription(_ d: MenuBarData) -> String {
    let pct = { (v: Double?) in v.map { "\(Int($0.rounded()))%" } ?? "unavailable" }
    return "CPU \(pct(d.cpuPct)) above the line, GPU \(pct(d.gpuPct)) below. Total power \(d.totalW.map { "\($0) W" } ?? "unavailable")."
        + (d.lowPowerMode ? " Low Power Mode is on." : "")
}

private let kNoopSignalHandler: @convention(c) (Int32) -> Void = { _ in }

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    private var statusItem: NSStatusItem!
    private var popover: NSPopover!
    private var hostingController: NSHostingController<PopoverView>?
    private var lastMenuBarKey: MenuBarRenderKey?
    private var loads: [LoadSample] = []
    private var isDisplayAsleep: Bool = false
    private var sigTermSource: DispatchSourceSignal?
    private var sigIntSource: DispatchSourceSignal?
    private let model = MonitorModel()
    private lazy var monitorWindow = MonitorWindow(model: model) { [weak self] in
        guard let self else { return }
        self.updateVisibility(popoverOpen: self.popover.isShown)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if let bid = Bundle.main.bundleIdentifier {
            let others = NSRunningApplication.runningApplications(withBundleIdentifier: bid)
                .filter { $0.processIdentifier != getpid() }
            if !others.isEmpty {
                NSApp.terminate(nil)
                return
            }
        }
        NSApp.setActivationPolicy(.accessory)

        /* A menu bar app shows no menus, but this is what makes Command-W close the window. */
        let windowMenu = NSMenu()
        windowMenu.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        let windowItem = NSMenuItem()
        windowItem.submenu = windowMenu
        /* Likewise Command-C, for the selectable process IDs. */
        let editMenu = NSMenu()
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        let editItem = NSMenuItem()
        editItem.submenu = editMenu
        NSApp.mainMenu = NSMenu()
        NSApp.mainMenu?.addItem(windowItem)
        NSApp.mainMenu?.addItem(editItem)

        /* Install a caught no-op handler (not SIG_IGN) so execve() resets SIGTERM/SIGINT
           to SIG_DFL in child auth helpers (/usr/bin/script, osascript) while GCD signal
           sources still trigger graceful NSApp termination in this process. */
        var sa = sigaction()
        sa.__sigaction_u.__sa_handler = kNoopSignalHandler
        sigemptyset(&sa.sa_mask)
        sa.sa_flags = SA_RESTART
        _ = sigaction(SIGTERM, &sa, nil)
        _ = sigaction(SIGINT, &sa, nil)
        let termSrc = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        termSrc.setEventHandler { NSApp.terminate(nil) }
        termSrc.resume()
        sigTermSource = termSrc
        let intSrc = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
        intSrc.setEventHandler { NSApp.terminate(nil) }
        intSrc.resume()
        sigIntSource = intSrc

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let btn = statusItem.button {
            btn.title = ""
            btn.imagePosition = .imageOnly
            let placeholder = MenuBarData()
            let appearance = btn.effectiveAppearance
            lastMenuBarKey = MenuBarRenderKey(data: placeholder, loads: [], appearanceName: appearance.name)
            btn.image = makeMenuBarImage(data: placeholder, loads: [], appearance: appearance)
            btn.action = #selector(togglePopover(_:))
            btn.target = self
        }

        popover = NSPopover()
        popover.behavior = .transient
        popover.animates = true
        popover.delegate = self

        model.onStatusBarUpdate = { [weak self] data in
            guard let self, !self.isDisplayAsleep, let btn = self.statusItem.button else { return }
            let appearance = btn.effectiveAppearance
            self.loads.append(LoadSample(cpu: data.cpuPct, gpu: data.gpuPct))
            self.loads.removeFirst(max(0, self.loads.count - kMenuBarPlotSeconds))
            let key = MenuBarRenderKey(data: data, loads: self.loads, appearanceName: appearance.name)
            guard key != self.lastMenuBarKey else { return }
            self.lastMenuBarKey = key
            btn.title = ""
            btn.imagePosition = .imageOnly
            btn.image = makeMenuBarImage(data: data, loads: self.loads, appearance: appearance)
            btn.toolTip = menuBarDescription(data)
            btn.setAccessibilityLabel(menuBarDescription(data))
        }
        for (name, asleep) in [(NSWorkspace.screensDidSleepNotification, true), (NSWorkspace.screensDidWakeNotification, false)] {
            NSWorkspace.shared.notificationCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.isDisplayAsleep = asleep
                    self.loads.removeAll()
                    self.model.setDisplayAsleep(asleep)
                }
            }
        }
        model.start()
    }

    func applicationWillTerminate(_ notification: Notification) {
        sigTermSource?.cancel()
        sigTermSource = nil
        sigIntSource?.cancel()
        sigIntSource = nil
        model.stop()
    }

    func popoverDidClose(_ notification: Notification) {
        updateVisibility(popoverOpen: false)
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.popover.isShown else { return }
            self.popover.contentViewController = nil
            self.hostingController = nil
        }
    }

    private func updateVisibility(popoverOpen: Bool) {
        let visible = popoverOpen || monitorWindow.isVisible
        if visible != model.isPopoverVisible { model.setPopoverVisible(visible) }
    }

    private func moveToWindow() {
        let place = popover.contentViewController.flatMap { content in
            content.view.window?.convertToScreen(content.view.convert(content.view.bounds, to: nil))
        }
        popover.performClose(nil)
        monitorWindow.show(over: place)
    }

    /* While the window is open the menu bar item brings it forward, so there is only ever one view. */
    @objc private func togglePopover(_ sender: AnyObject?) {
        guard let btn = statusItem.button else { return }
        if monitorWindow.isOpen {
            monitorWindow.show()
        } else if popover.isShown {
            popover.performClose(sender)
        } else {
            model.setPopoverVisible(true)
            let host = NSHostingController(rootView: PopoverView(model: model, onOpenWindow: { [weak self] in self?.moveToWindow() }))
            host.sizingOptions = [.preferredContentSize]
            hostingController = host
            popover.contentViewController = host
            popover.show(relativeTo: btn.bounds, of: btn, preferredEdge: .minY)
            popover.contentViewController?.view.window?.makeKey()
        }
    }
}

@main
struct AnemokeyMain {
    static func main() {
        Darwin.signal(SIGPIPE, SIG_IGN)
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        withExtendedLifetime(delegate) {
            app.run()
        }
    }
}

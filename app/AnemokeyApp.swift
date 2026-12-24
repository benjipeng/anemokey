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
    GpuPreset(id: "7w", title: "7W", gpuWatts: 7),
    GpuPreset(id: "12w", title: "12W", gpuWatts: 12),
    GpuPreset(id: "25w", title: "25W", gpuWatts: 25),
    GpuPreset(id: "auto", title: "Auto", gpuWatts: nil),
]

struct DaemonStatus: Sendable {
    let gpuCapMw: Int32
    let gpuCapped: Bool
    let gpuTargetMw: Int32
    let gpuOverridden: Bool
    let fanManual: Bool
    let fanTargetRpm: Int32
    let thermalOverride: Bool
    let logSeq: UInt64
}

struct MenuBarData: Sendable {
    let totalW: Int
    let cpuW: Int
    let gpuW: Int
    let cpuTempC: Int
    let gpuTempC: Int
    let diePeakC: Int
    let state: Int         // 0=normal, 1=controlled, 2=thermal warning
}

struct HistorySample: Sendable, Equatable {
    let cpuW: Double
    let gpuW: Double
    let dramW: Double
    let sysW: Double
    let totalW: Double
    let diePeakC: Double
}

struct SnapshotUpdate: Sendable {
    let cpuPct: Double
    let cpuTempC: Double
    let cpuPowerW: Double
    let gpuPct: Double
    let gpuTempC: Double
    let gpuPowerW: Double
    let gpuSramPowerW: Double
    let gpuCapMw: Int32
    let gpuTargetMw: Int32
    let gpuIsCapped: Bool
    let gpuCapOverridden: Bool
    let memUsedGb: Double
    let memTotalGb: Double
    let memBwGbs: Double
    let dramPowerW: Double
    let aneBwGbs: Double
    let socPowerW: Double
    let totalPowerW: Double
    let palmTempC: Double
    let diePeakTempC: Double
    let thermalLevel: Int
    let fan0Rpm: Double
    let fan1Rpm: Double
    let fanMinRpm: Double
    let fanMaxRpm: Double
    let fanManualActive: Bool
    let daemonConnected: Bool
    let daemonBusy: Bool
    let daemonStatus: DaemonStatus?
    let menuBar: MenuBarData
}

struct TelemetryViewState: Equatable {
    var cpuPct: Double = 0
    var cpuTempC: Double = 0
    var cpuPowerW: Double = 0

    var gpuPct: Double = 0
    var gpuTempC: Double = 0
    var gpuPowerW: Double = 0
    var gpuSramPowerW: Double = 0
    var gpuCapMw: Int32 = 0
    var gpuTargetMw: Int32 = 0
    var gpuIsCapped: Bool = false
    var gpuCapOverridden: Bool = false

    var memUsedGb: Double = 0
    var memTotalGb: Double = 128
    var memBwGbs: Double = 0
    var dramPowerW: Double = 0
    var aneBwGbs: Double = 0

    var socPowerW: Double = 0
    var totalPowerW: Double = 0
    var palmTempC: Double = 0
    var diePeakTempC: Double = 0
    var thermalLevel: Int = 0

    var fan0Rpm: Double = 0
    var fan1Rpm: Double = 0
    var fanMinRpm: Double = 0
    var fanMaxRpm: Double = 0
    var fanManualActive: Bool = false

    var daemonConnected: Bool = false
    var daemonBusy: Bool = false
    var thermalOverride: Bool = false

    var history: [HistorySample] = []

    var hasValidFanRange: Bool {
        fanMaxRpm > fanMinRpm && fanMinRpm > 0
    }

    var thermalLabel: String {
        switch thermalLevel {
        case 0: return "Nominal"
        case 1: return "Fair"
        case 2: return "Serious"
        default: return "Critical"
        }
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
            if let s = self.sensors {
                sensors_set_temp_stride(s, visible ? 1 : 2)
            }
            if visible {
                self.statusPollTick = 0
            }
        }
    }

    func start(onInitialCheck: @escaping @Sendable (Bool, Bool) -> Void) {
        ioQueue.async { [weak self] in
            guard let self else { return }
            self.sensors = sensors_create()
            if let s = self.sensors {
                sensors_set_temp_stride(s, self.popoverVisible ? 1 : 2)
            } else {
                self.logger.log(.err, src: "app", "sensors_init_fail")
            }
            let connected = self.connectIfNeeded()
            let busy = self.daemonBusy
            self.pollOnce()
            onInitialCheck(connected, busy)
        }
        let t = DispatchSource.makeTimerSource(queue: ioQueue)
        t.schedule(deadline: .now() + 1.0, repeating: 1.0, leeway: .milliseconds(100))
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
            }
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
        let gpuCapMw = Int32((obj["gpu_cap_mw"] as? NSNumber)?.intValue ?? 0)
        let gpuCapped = ((obj["gpu_capped"] as? NSNumber)?.intValue ?? 0) != 0
        let gpuTargetMw = Int32((obj["gpu_target_mw"] as? NSNumber)?.intValue ?? 0)
        let gpuOverridden = ((obj["gpu_overridden"] as? NSNumber)?.intValue ?? 0) != 0
        let fanManual = ((obj["fan_manual"] as? NSNumber)?.intValue ?? 0) != 0
        let fanTargetRpm = Int32((obj["fan_target_rpm"] as? NSNumber)?.intValue ?? 0)
        let thermalOverride = ((obj["thermal_override"] as? NSNumber)?.intValue ?? 0) != 0
        let logSeq = (obj["log_seq"] as? NSNumber)?.uint64Value ?? 0
        let status = DaemonStatus(
            gpuCapMw: gpuCapMw,
            gpuCapped: gpuCapped,
            gpuTargetMw: gpuTargetMw,
            gpuOverridden: gpuOverridden,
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

            reconnectCounter += 1
            let retryInterval = daemonBusy ? 6 : 3
            if sockFd < 0 && reconnectCounter % retryInterval == 0 && Darwin.access(kDaemonSocketPath, F_OK) == 0 {
                _ = connectIfNeeded()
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

            /* Authoritative GPU cap state comes from anemokeyd's active lease; live AGX
               MaxGPUAbsolutePower is shown separately so CLPC overrides are reported honestly. */
            let gpuCapped = dStatus?.gpuCapped ?? false
            let gpuTargetMw = dStatus?.gpuTargetMw ?? 0
            let gpuOverridden = dStatus?.gpuOverridden ?? false
            let effectiveCapMw = sample.gpu_cap_mw
            let fanManual = (sample.fan_mode.0 != 0 || sample.fan_mode.1 != 0)

            let dieC = Int(sample.die_peak_temp_c.rounded())
            let totW = Int(sample.total_power_w.rounded())
            let cpuW = Int(sample.cpu_power_w.rounded())
            let gpuW = Int(sample.gpu_power_w.rounded())
            let barState = overrideFlag ? 2 : ((gpuCapped || fanManual) ? 1 : 0)

            let menuBar = MenuBarData(
                totalW: totW,
                cpuW: cpuW,
                gpuW: gpuW,
                cpuTempC: Int(sample.cpu_temp_c.rounded()),
                gpuTempC: Int(sample.gpu_temp_c.rounded()),
                diePeakC: dieC,
                state: barState
            )

            let update = SnapshotUpdate(
                cpuPct: sample.cpu_usage_pct,
                cpuTempC: sample.cpu_temp_c,
                cpuPowerW: sample.cpu_power_w,
                gpuPct: sample.gpu_usage_pct,
                gpuTempC: sample.gpu_temp_c,
                gpuPowerW: sample.gpu_power_w,
                gpuSramPowerW: sample.gpu_sram_power_w,
                gpuCapMw: effectiveCapMw,
                gpuTargetMw: gpuTargetMw,
                gpuIsCapped: gpuCapped,
                gpuCapOverridden: gpuOverridden,
                memUsedGb: sample.mem_used_gb,
                memTotalGb: sample.mem_total_gb > 0 ? sample.mem_total_gb : 128.0,
                memBwGbs: sample.mem_bw_gbs,
                dramPowerW: sample.dram_power_w,
                aneBwGbs: sample.ane_bw_gbs,
                socPowerW: sample.soc_power_w,
                totalPowerW: sample.total_power_w,
                palmTempC: sample.palm_temp_c,
                diePeakTempC: sample.die_peak_temp_c,
                thermalLevel: curThermal,
                fan0Rpm: sample.fan_rpm.0,
                fan1Rpm: sample.fan_rpm.1,
                fanMinRpm: sample.fan_min_rpm,
                fanMaxRpm: sample.fan_max_rpm,
                fanManualActive: fanManual,
                daemonConnected: connected,
                daemonBusy: daemonBusy,
                daemonStatus: dStatus,
                menuBar: menuBar
            )
            onUpdate(update)
        }
    }
}

@MainActor
final class MonitorModel: ObservableObject {
    static let maxHistoryCount = 90

    /* Consolidated read-only telemetry snapshot; mutated ONLY while popover is open
       (0 objectWillChange fires/sec while closed, 1/sec while open). */
    @Published private(set) var viewState = TelemetryViewState()

    /* UI control state: ON = limit engaged, OFF = Auto */
    @Published var isUnlocking: Bool = false
    @Published var statusNote: String = ""
    @Published var gpuCapEnabled: Bool = false
    @Published var gpuSliderWatts: Double = 45
    @Published var fanHoldEnabled: Bool = false
    @Published var fanSliderRpm: Double = 4000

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

    var hasValidFanRange: Bool {
        latestViewState.hasValidFanRange
    }

    var roundedFanTargetRpm: Int {
        guard hasValidFanRange else { return Int(fanSliderRpm.rounded()) }
        let lo = Int(latestViewState.fanMinRpm.rounded(.up))
        let hi = Int(latestViewState.fanMaxRpm.rounded(.down))
        let snapped = Int((fanSliderRpm / 100.0).rounded()) * 100
        return min(max(snapped, lo), hi)
    }

    var activePresetId: String? {
        for p in kPresets {
            let gpuMatch = (p.gpuWatts == nil && !gpuCapEnabled) ||
                           (p.gpuWatts != nil && gpuCapEnabled && Int(gpuSliderWatts.rounded()) == p.gpuWatts!)
            if gpuMatch {
                return p.id
            }
        }
        return nil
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
            viewState = latestViewState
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
        latestViewState.gpuIsCapped = st.gpuCapped
        latestViewState.gpuTargetMw = st.gpuTargetMw
        latestViewState.gpuCapOverridden = st.gpuOverridden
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
        next.gpuSramPowerW = u.gpuSramPowerW
        next.gpuCapMw = u.gpuCapMw
        next.gpuTargetMw = u.gpuTargetMw
        next.gpuIsCapped = u.gpuIsCapped
        next.gpuCapOverridden = u.gpuCapOverridden
        next.memUsedGb = u.memUsedGb
        next.memTotalGb = u.memTotalGb
        next.memBwGbs = u.memBwGbs
        next.dramPowerW = u.dramPowerW
        next.aneBwGbs = u.aneBwGbs
        next.socPowerW = u.socPowerW
        next.totalPowerW = u.totalPowerW
        next.palmTempC = u.palmTempC
        next.diePeakTempC = u.diePeakTempC
        next.thermalLevel = u.thermalLevel

        let gpuTotW = u.gpuPowerW + u.gpuSramPowerW
        let sysW = max(0.0, u.totalPowerW - u.cpuPowerW - gpuTotW - u.dramPowerW)
        next.history.append(HistorySample(
            cpuW: max(0.0, u.cpuPowerW),
            gpuW: max(0.0, gpuTotW),
            dramW: max(0.0, u.dramPowerW),
            sysW: sysW,
            totalW: max(0.0, u.totalPowerW),
            diePeakC: u.diePeakTempC
        ))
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
        next.fanManualActive = u.fanManualActive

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
        onStatusBarUpdate?(u.menuBar)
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
        let rpmToken = (fanHoldEnabled && hasValidFanRange) ? "\(roundedFanTargetRpm)" : "auto"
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

private func nicePowerCeiling(_ peak: Double, floor minVal: Double, step: Double) -> Double {
    let target = max(minVal, peak * 1.12)
    return ceil(target / step) * step
}

struct MiniHistogramView: View {
    let values: [Double]
    let minVal: Double
    let maxVal: Double
    let tint: Color
    var refValue: Double? = nil
    var refColor: Color = .accentColor
    let slots: Int = 60

    var body: some View {
        Canvas { ctx, size in
            let w = size.width
            let h = size.height
            let span = max(maxVal - minVal, 1e-6)

            /* Subtle recessed well */
            let bg = Path(roundedRect: CGRect(x: 0, y: 0, width: w, height: h), cornerRadius: 4)
            ctx.fill(bg, with: .color(Color.primary.opacity(0.045)))

            /* Optional horizontal reference cap/threshold line */
            if let ref = refValue, ref >= minVal && ref <= maxVal {
                let frac = (ref - minVal) / span
                let y = h - max(1.0, min(h - 1.0, CGFloat(frac) * (h - 3.0) + 1.5))
                var line = Path()
                line.move(to: CGPoint(x: 2, y: y))
                line.addLine(to: CGPoint(x: w - 2, y: y))
                ctx.stroke(
                    line,
                    with: .color(refColor.opacity(0.55)),
                    style: StrokeStyle(lineWidth: 0.9, dash: [3, 2])
                )
            }

            let slice = values.suffix(slots)
            guard !slice.isEmpty else { return }
            let padX: CGFloat = 2.0
            let innerW = max(1.0, w - padX * 2.0)
            let stepX = innerW / CGFloat(slots)
            let barW = max(1.2, stepX - 0.8)
            let startSlot = slots - slice.count

            for (idx, val) in slice.enumerated() {
                let norm = min(max((val - minVal) / span, 0.0), 1.0)
                let barH = max(1.5, CGFloat(norm) * (h - 3.0))
                let x = padX + CGFloat(startSlot + idx) * stepX
                let y = h - 1.5 - barH
                let isLatest = (idx == slice.count - 1)
                let rect = CGRect(x: x, y: y, width: barW, height: barH)
                ctx.fill(
                    Path(roundedRect: rect, cornerRadius: 0.8),
                    with: .color(tint.opacity(isLatest ? 1.0 : 0.72))
                )
            }
        }
        .frame(height: 22)
    }
}

struct PowerHistoryCard: View {
    let history: [HistorySample]
    let totalW: Double
    let cpuW: Double
    let gpuW: Double
    let dramW: Double
    let sysW: Double
    let gpuCapW: Double?
    private let slots = MonitorModel.maxHistoryCount

    var body: some View {
        let peakTotal = history.map(\.totalW).max() ?? totalW
        let ceilW = nicePowerCeiling(max(peakTotal, totalW), floor: 50.0, step: 25.0)

        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(String(format: "Total %.1f W", totalW))
                    .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                if history.count >= 2 {
                    Text(String(format: "max %.0fW", peakTotal))
                        .font(.system(size: 9.5, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 4)
                HStack(spacing: 5) {
                    HStack(spacing: 1) {
                        Text("C").foregroundStyle(.green)
                        Text(String(format: "%.0f", cpuW)).foregroundStyle(.secondary)
                    }
                    HStack(spacing: 1) {
                        Text("G").foregroundStyle(.purple)
                        Text(String(format: "%.0f", gpuW)).foregroundStyle(.secondary)
                    }
                    HStack(spacing: 1) {
                        Text("D").foregroundStyle(.blue)
                        Text(String(format: "%.0f", dramW)).foregroundStyle(.secondary)
                    }
                    Text(String(format: "Sys %.0f", sysW)).foregroundStyle(.secondary)
                }
                .font(.system(size: 9.5, design: .monospaced))
                .lineLimit(1)
            }

            ZStack(alignment: .topTrailing) {
                Canvas { ctx, size in
                    let w = size.width
                    let h = size.height
                    let padX: CGFloat = 2.0
                    let innerW = max(1.0, w - padX * 2.0)
                    let innerH = h - 3.0

                    let bg = Path(roundedRect: CGRect(x: 0, y: 0, width: w, height: h), cornerRadius: 5)
                    ctx.fill(bg, with: .color(Color.primary.opacity(0.045)))

                    /* Faint 50% gridline */
                    let midY = h - 1.5 - innerH * 0.5
                    var grid = Path()
                    grid.move(to: CGPoint(x: 2, y: midY))
                    grid.addLine(to: CGPoint(x: w - 2, y: midY))
                    ctx.stroke(grid, with: .color(Color.primary.opacity(0.08)), style: StrokeStyle(lineWidth: 0.6, dash: [2, 3]))

                    /* Optional GPU cap reference line */
                    if let cap = gpuCapW, cap > 0 && cap <= ceilW {
                        let y = h - 1.5 - CGFloat(cap / ceilW) * innerH
                        var capLine = Path()
                        capLine.move(to: CGPoint(x: 2, y: y))
                        capLine.addLine(to: CGPoint(x: w - 2, y: y))
                        ctx.stroke(capLine, with: .color(Color.accentColor.opacity(0.55)), style: StrokeStyle(lineWidth: 0.9, dash: [3, 2]))
                    }

                    guard !history.isEmpty else { return }
                    let slice = history.suffix(slots)
                    let stepX = innerW / CGFloat(slots)
                    let barW = max(1.5, stepX - 0.9)
                    let startSlot = slots - slice.count

                    for (idx, s) in slice.enumerated() {
                        let x = padX + CGFloat(startSlot + idx) * stepX
                        var curY = h - 1.5

                        let segs: [(Double, Color)] = [
                            (s.gpuW, .purple.opacity(0.88)),
                            (s.cpuW, .green.opacity(0.88)),
                            (s.dramW, .blue.opacity(0.82)),
                            (s.sysW, Color.primary.opacity(0.18)),
                        ]
                        for (val, col) in segs {
                            guard val > 0.05 else { continue }
                            let segH = CGFloat(min(val, ceilW) / ceilW) * innerH
                            let topY = max(1.5, curY - segH)
                            let drawH = curY - topY
                            if drawH >= 0.6 {
                                ctx.fill(Path(CGRect(x: x, y: topY, width: barW, height: drawH)), with: .color(col))
                                curY = topY
                            }
                        }
                    }
                }
                .frame(height: 40)

                Text("\(Int(ceilW))W")
                    .font(.system(size: 8.5, design: .monospaced))
                    .foregroundStyle(.tertiary)
                    .padding(.trailing, 4)
                    .padding(.top, 2)
            }
        }
        .padding(9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
    }
}

struct MetricCard: View {
    let title: String
    let primary: String
    let secondary: String
    let values: [Double]
    let minVal: Double
    let maxVal: Double
    let tint: Color
    var badge: String? = nil
    var badgeTint: Color? = nil
    var peakNote: String? = nil
    var refValue: Double? = nil
    var refColor: Color = .accentColor

    var body: some View {
        let effectiveBadgeTint = badgeTint ?? tint
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(title)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 4)
                if let peakNote {
                    Text(peakNote)
                        .font(.system(size: 9, design: .monospaced))
                        .foregroundStyle(.tertiary)
                }
                if let badge {
                    Text(badge)
                        .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(effectiveBadgeTint.opacity(0.18), in: Capsule())
                        .foregroundStyle(effectiveBadgeTint)
                }
            }
            Text(primary)
                .font(.system(size: 16.5, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.85)
            MiniHistogramView(
                values: values,
                minVal: minVal,
                maxVal: maxVal,
                tint: tint,
                refValue: refValue,
                refColor: refColor
            )
            Text(secondary)
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
        }
        .padding(9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
    }
}

struct PopoverView: View {
    @ObservedObject var model: MonitorModel

    private func thermalColor(for level: Int) -> Color {
        switch level {
        case 0: return .green
        case 1: return .yellow
        case 2: return .orange
        default: return .red
        }
    }

    var body: some View {
        let vs = model.viewState
        let thColor = thermalColor(for: vs.thermalLevel)

        VStack(alignment: .leading, spacing: 11) {
            HStack(spacing: 8) {
                Text("M5 Max")
                    .font(.system(size: 13.5, weight: .semibold))
                Text(vs.thermalLabel)
                    .font(.system(size: 10.5, weight: .medium))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(thColor.opacity(0.16), in: Capsule())
                    .foregroundStyle(thColor)
                Spacer()
                HStack(spacing: 5) {
                    Circle()
                        .fill(vs.daemonConnected ? Color.green : (vs.daemonBusy ? Color.orange : Color.secondary.opacity(0.5)))
                        .frame(width: 7, height: 7)
                    Text(vs.daemonConnected ? "Unlocked" : (vs.daemonBusy ? "Busy" : (model.isUnlocking ? "Unlocking…" : "Read-Only")))
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(.secondary)
                }
            }

            let hist60 = Array(vs.history.suffix(60))
            let cpuHist = hist60.map(\.cpuW)
            let gpuHist = hist60.map(\.gpuW)
            let dramHist = hist60.map(\.dramW)
            let tempHist = hist60.map(\.diePeakC)
            let cpuPeakW = cpuHist.max() ?? vs.cpuPowerW
            let gpuPeakW = gpuHist.max() ?? (vs.gpuPowerW + vs.gpuSramPowerW)
            let dramPeakW = dramHist.max() ?? vs.dramPowerW
            let tempPeakC = tempHist.max() ?? vs.diePeakTempC
            let targetW = Int((Double(vs.gpuTargetMw) / 1000.0).rounded())
            let liveCapW = Int((Double(vs.gpuCapMw) / 1000.0).rounded())
            let gpuCapW: Double? = (vs.gpuIsCapped && vs.gpuTargetMw > 0) ? (Double(vs.gpuTargetMw) / 1000.0) : nil
            let gpuBadge: String? = vs.gpuIsCapped
                ? (vs.gpuCapOverridden ? "CLPC \(liveCapW)W" : "\(targetW)W")
                : nil
            let gpuBadgeTint: Color? = (vs.gpuIsCapped && vs.gpuCapOverridden) ? .orange : nil

            VStack(spacing: 8) {
                HStack(spacing: 8) {
                    MetricCard(
                        title: "CPU",
                        primary: String(format: "%.0f%%", vs.cpuPct),
                        secondary: String(format: "%.0f°C · %.1fW", vs.cpuTempC, vs.cpuPowerW),
                        values: cpuHist,
                        minVal: 0.0,
                        maxVal: nicePowerCeiling(cpuPeakW, floor: 15.0, step: 15.0),
                        tint: .green,
                        peakNote: hist60.count >= 2 ? String(format: "max %.0fW", cpuPeakW) : nil
                    )
                    MetricCard(
                        title: "GPU",
                        primary: String(format: "%.0f%%", vs.gpuPct),
                        secondary: String(format: "%.0f°C · %.1fW", vs.gpuTempC, vs.gpuPowerW + vs.gpuSramPowerW),
                        values: gpuHist,
                        minVal: 0.0,
                        maxVal: nicePowerCeiling(max(gpuPeakW, gpuCapW ?? 0.0), floor: 50.0, step: 25.0),
                        tint: .purple,
                        badge: gpuBadge,
                        badgeTint: gpuBadgeTint,
                        peakNote: hist60.count >= 2 ? String(format: "max %.0fW", gpuPeakW) : nil,
                        refValue: gpuCapW
                    )
                }
                HStack(spacing: 8) {
                    MetricCard(
                        title: "Memory",
                        primary: String(format: "%.0f / %.0f GB", vs.memUsedGb, vs.memTotalGb),
                        secondary: String(format: "BW %.0f GB/s · %.1fW", vs.memBwGbs, vs.dramPowerW),
                        values: dramHist,
                        minVal: 0.0,
                        maxVal: nicePowerCeiling(dramPeakW, floor: 12.0, step: 6.0),
                        tint: .blue,
                        peakNote: hist60.count >= 2 ? String(format: "max %.1fW", dramPeakW) : nil
                    )
                    MetricCard(
                        title: "Fans & Die",
                        primary: String(format: "%.0f / %.0f", vs.fan0Rpm, vs.fan1Rpm),
                        secondary: String(format: "Peak %.0f°C · Palm %.0f°", vs.diePeakTempC, vs.palmTempC),
                        values: tempHist,
                        minVal: 35.0,
                        maxVal: 105.0,
                        tint: .teal,
                        badge: vs.fanManualActive ? "HOLD" : nil,
                        peakNote: hist60.count >= 2 ? String(format: "max %.0f°", tempPeakC) : nil,
                        refValue: 100.0,
                        refColor: .orange
                    )
                }
            }

            let gpuTotalW = vs.gpuPowerW + vs.gpuSramPowerW
            let sysOtherW = max(0.0, vs.totalPowerW - vs.cpuPowerW - gpuTotalW - vs.dramPowerW)
            PowerHistoryCard(
                history: vs.history,
                totalW: vs.totalPowerW,
                cpuW: vs.cpuPowerW,
                gpuW: gpuTotalW,
                dramW: vs.dramPowerW,
                sysW: sysOtherW,
                gpuCapW: gpuCapW
            )

            Divider()

            /* GPU Power Cap Presets + Slider */
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("GPU Cap")
                        .font(.system(size: 11.5, weight: .medium))
                    Spacer()
                    Text(model.gpuCapEnabled ? "\(Int(model.gpuSliderWatts.rounded())) W" : "Auto")
                        .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(model.gpuCapEnabled ? .primary : .secondary)
                    Toggle("GPU Cap", isOn: Binding(
                        get: { model.gpuCapEnabled },
                        set: { val in
                            model.gpuCapEnabled = val
                            model.commitControls()
                        }
                    ))
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .labelsHidden()
                    .disabled(!vs.daemonConnected)
                }

                HStack(spacing: 6) {
                    ForEach(kPresets) { p in
                        let selected = (model.activePresetId == p.id)
                        Button {
                            model.applyPreset(p)
                        } label: {
                            Text(p.title)
                                .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 6)
                                .background(
                                    selected ? Color.accentColor : Color.primary.opacity(0.06),
                                    in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                                )
                                .foregroundStyle(selected ? Color.white : Color.primary)
                        }
                        .buttonStyle(.plain)
                        .disabled(!vs.daemonConnected)
                    }
                }

                Slider(
                    value: $model.gpuSliderWatts,
                    in: 5...95,
                    step: 1,
                    onEditingChanged: { editing in
                        model.isEditingGpuSlider = editing
                        if !editing && model.gpuCapEnabled {
                            model.commitControls()
                        }
                    }
                )
                .disabled(!vs.daemonConnected || !model.gpuCapEnabled)
                .controlSize(.small)

                if vs.gpuIsCapped && vs.gpuCapOverridden {
                    Text("macOS CLPC overriding \(targetW)W cap under load (live ceiling \(liveCapW)W)")
                        .font(.system(size: 10))
                        .foregroundStyle(.orange)
                }
            }

            /* Optional Manual Fan Override */
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("Fan Override")
                        .font(.system(size: 11.5, weight: .medium))
                    Spacer()
                    Text(model.fanHoldEnabled ? "\(model.roundedFanTargetRpm) rpm" : "Auto")
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .foregroundStyle(model.fanHoldEnabled ? .primary : .secondary)
                    Toggle("Fan Override", isOn: Binding(
                        get: { model.fanHoldEnabled },
                        set: { val in
                            model.fanHoldEnabled = val
                            model.commitControls()
                        }
                    ))
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .labelsHidden()
                    .disabled(!vs.daemonConnected || !vs.hasValidFanRange)
                }

                if vs.hasValidFanRange {
                    Slider(
                        value: $model.fanSliderRpm,
                        in: vs.fanMinRpm...vs.fanMaxRpm,
                        onEditingChanged: { editing in
                            model.isEditingFanSlider = editing
                            if !editing && model.fanHoldEnabled {
                                model.fanSliderRpm = Double(model.roundedFanTargetRpm)
                                model.commitControls()
                            }
                        }
                    )
                    .disabled(!vs.daemonConnected || !model.fanHoldEnabled)
                    .controlSize(.small)
                }

                if vs.thermalOverride {
                    Text("Thermal boost active (≥100°C) · fans raised to 6k rpm")
                        .font(.system(size: 10))
                        .foregroundStyle(.orange)
                } else {
                    Text("OFF = macOS Auto · ON = manual RPM (boosts to 6k if ≥100°C)")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                }
            }

            if !vs.daemonConnected && !vs.daemonBusy {
                HStack(spacing: 6) {
                    Text(model.isUnlocking ? "Waiting for Touch ID / password…" : "Read-only session (no background daemon)")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button(model.isUnlocking ? "Unlocking…" : "Unlock") {
                        model.requestSessionUnlock()
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.mini)
                    .disabled(model.isUnlocking)
                }
                .padding(7)
                .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            }
            if !model.statusNote.isEmpty {
                Text(model.statusNote)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.orange)
            }

            Divider()

            HStack {
                Button("Reset to Auto") {
                    model.resetToAuto()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(!vs.daemonConnected)
                Spacer()
                Button("Quit") {
                    NSApp.terminate(nil)
                }
                .buttonStyle(.plain)
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
            }
        }
        .padding(14)
        .frame(width: 336)
        .fixedSize(horizontal: false, vertical: true)
    }
}

private let kMenuBarFont = NSFont.monospacedDigitSystemFont(ofSize: 9.0, weight: .semibold)

private struct MenuBarRenderKey: Equatable {
    let state: Int
    let topA: Int
    let topB: Int
    let cpuTempC: Int
    let gpuTempC: Int
    let appearanceName: NSAppearance.Name
}

/* Render ultra-compact zero-abbreviation two-line Retina status bar image:
   Row 1: Total W  CPU W (tinted accent blue when plateau/fan hold is active)
   Row 2: CPU °C  GPU °C
   Zero emoji, zero letter prefixes, zero separator dots, zero left icon clutter. */
private func makeCompactMenuBarImage(data: MenuBarData, appearance: NSAppearance) -> NSImage {
    let valFont = kMenuBarFont
    let primaryColor = NSColor.labelColor
    let accentColor = NSColor.controlAccentColor
    let warnColor = NSColor.systemOrange
    let topColor: NSColor = (data.state == 2) ? warnColor : ((data.state == 1) ? accentColor : primaryColor)

    let top = NSMutableAttributedString()
    if data.state == 2 {
        top.append(NSAttributedString(string: "\(data.diePeakC)°!", attributes: [.font: valFont, .foregroundColor: warnColor]))
    } else {
        top.append(NSAttributedString(string: "\(data.totalW)W \(data.cpuW)", attributes: [.font: valFont, .foregroundColor: topColor]))
    }

    let bot = NSMutableAttributedString()
    bot.append(NSAttributedString(string: "\(data.cpuTempC)° \(data.gpuTempC)°", attributes: [.font: valFont, .foregroundColor: primaryColor]))

    let padX: CGFloat = 2.0
    let textW = ceil(max(top.size().width, bot.size().width))
    let totalW = padX * 2.0 + textW
    let totalH: CGFloat = 22.0

    let img = NSImage(size: NSSize(width: totalW, height: totalH), flipped: false) { _ in
        appearance.performAsCurrentDrawingAppearance {
            let topX = padX + (textW - top.size().width) * 0.5
            let botX = padX + (textW - bot.size().width) * 0.5
            top.draw(at: NSPoint(x: topX, y: 10.5))
            bot.draw(at: NSPoint(x: botX, y: 0.5))
        }
        return true
    }
    img.isTemplate = false
    return img
}

private let kNoopSignalHandler: @convention(c) (Int32) -> Void = { _ in }

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    private var statusItem: NSStatusItem!
    private var popover: NSPopover!
    private var hostingController: NSHostingController<PopoverView>?
    private var lastMenuBarKey: MenuBarRenderKey?
    private var sigTermSource: DispatchSourceSignal?
    private var sigIntSource: DispatchSourceSignal?
    private let model = MonitorModel()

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
            let placeholder = MenuBarData(
                totalW: 0, cpuW: 0, gpuW: 0,
                cpuTempC: 0, gpuTempC: 0, diePeakC: 0, state: 0
            )
            let appearance = btn.effectiveAppearance
            lastMenuBarKey = MenuBarRenderKey(
                state: 0, topA: 0, topB: 0, cpuTempC: 0, gpuTempC: 0, appearanceName: appearance.name
            )
            btn.image = makeCompactMenuBarImage(data: placeholder, appearance: appearance)
            btn.action = #selector(togglePopover(_:))
            btn.target = self
        }

        popover = NSPopover()
        popover.behavior = .transient
        popover.animates = true
        popover.delegate = self

        model.onStatusBarUpdate = { [weak self] data in
            guard let self, let btn = self.statusItem.button else { return }
            let appearance = btn.effectiveAppearance
            let key = MenuBarRenderKey(
                state: data.state,
                topA: data.state == 2 ? data.diePeakC : data.totalW,
                topB: data.state == 2 ? 0 : data.cpuW,
                cpuTempC: data.cpuTempC,
                gpuTempC: data.gpuTempC,
                appearanceName: appearance.name
            )
            guard key != self.lastMenuBarKey else { return }
            self.lastMenuBarKey = key
            btn.title = ""
            btn.imagePosition = .imageOnly
            btn.image = makeCompactMenuBarImage(data: data, appearance: appearance)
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
        model.setPopoverVisible(false)
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.popover.isShown else { return }
            self.popover.contentViewController = nil
            self.hostingController = nil
        }
    }

    @objc private func togglePopover(_ sender: AnyObject?) {
        guard let btn = statusItem.button else { return }
        if popover.isShown {
            popover.performClose(sender)
        } else {
            model.setPopoverVisible(true)
            let host = NSHostingController(rootView: PopoverView(model: model))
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

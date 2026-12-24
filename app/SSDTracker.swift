import Foundation

struct SSDDay: Codable, Equatable, Sendable {
    let day: String        // local calendar day, yyyy-MM-dd
    let bytes: UInt64
    let complete: Bool     // counted from midnight to midnight
}

/* Writes that happened while Anemokey was closed across midnight. The total is exact, but it
   cannot be split by day, so it never enters the daily median. */
struct SSDGap: Codable, Equatable, Sendable {
    let from: String
    let to: String
    let bytes: UInt64
}

struct SSDSummary: Equatable, Sendable {
    var day: String
    var todayBytes: UInt64
    var countingSince: Date?   // nil when today is counted from midnight
    var days: [SSDDay]         // earlier days, oldest first
    var gap: SSDGap?
    var alertBytes: UInt64
    var isOverAlert: Bool { todayBytes > alertBytes }
}

/* Turns the drive's lifetime write counter into daily totals. The counter lives in the drive, so
   only the last value seen has to be remembered: any missed stretch is recovered by subtraction.
   Saves at most hourly, at midnight, and on quit, so the tracker adds next to no writes itself. */
final class SSDTracker {
    static let alertFloorBytes: UInt64 = 500_000_000_000
    static let alertMultiple: UInt64 = 3
    static let minDaysForMedian = 7
    static let medianWindow = 14
    static let keptDays = 60
    static let saveInterval: TimeInterval = 3600
    static let shortGap: TimeInterval = 600

    private struct Ledger: Codable {
        var host: String
        var lastBytes: UInt64
        var lastAt: Date
        var day: String
        var todayBytes: UInt64
        var fromMidnight: Bool
        var countingSince: Date
        var days: [SSDDay]
        var gap: SSDGap?
    }

    static var defaultFile: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Anemokey/ssd-writes.json")
    }

    private let file: URL
    private let host: String
    private let calendar: Calendar
    private var ledger: Ledger?
    private var recordedThisSession = false
    private var dirty = false
    private var lastSave: Date = .distantPast
    private(set) var saveCount = 0

    init(file: URL = SSDTracker.defaultFile, host: String = SSDTracker.hostID(), calendar: Calendar = .current) {
        self.file = file
        self.host = host
        self.calendar = calendar
        if let data = try? Data(contentsOf: file),
           let saved = try? JSONDecoder().decode(Ledger.self, from: data),
           saved.host == host {   // a ledger migrated from another Mac describes another drive
            ledger = saved
        }
    }

    static func hostID() -> String {
        var id = [UInt8](repeating: 0, count: 16)
        var wait = timespec(tv_sec: 1, tv_nsec: 0)
        guard gethostuuid(&id, &wait) == 0 else { return "unknown" }
        return id.map { String(format: "%02x", $0) }.joined()
    }

    func record(lifetimeBytes: UInt64, now: Date = Date()) {
        let day = dayString(now)
        guard var l = ledger, lifetimeBytes >= l.lastBytes else {
            /* First run, or the counter went backwards: start again from here, keep past days. */
            ledger = Ledger(host: host, lastBytes: lifetimeBytes, lastAt: now, day: day, todayBytes: 0,
                            fromMidnight: false, countingSince: now, days: ledger?.days ?? [], gap: nil)
            recordedThisSession = true
            dirty = true
            save(now: now)
            return
        }

        let delta = lifetimeBytes - l.lastBytes
        var rolledOver = false
        /* Travelling west can make the local day go backwards; keep counting into the later day. */
        if day <= l.day {
            l.todayBytes += delta
        } else {
            /* While the app stays open the only gap is sleep, when the Mac writes very little. */
            let watched = recordedThisSession || now.timeIntervalSince(l.lastAt) <= Self.shortGap
            let continuous = watched && isNextDay(day, after: l.day)
            l.days.append(SSDDay(day: l.day, bytes: l.todayBytes, complete: continuous && l.fromMidnight))
            l.days = Array(l.days.suffix(Self.keptDays))
            l.gap = continuous ? nil : SSDGap(from: l.day, to: day, bytes: delta)
            l.day = day
            l.todayBytes = continuous ? delta : 0
            l.fromMidnight = continuous
            l.countingSince = now
            rolledOver = true
        }
        if delta > 0 || rolledOver { dirty = true }
        l.lastBytes = lifetimeBytes
        l.lastAt = now
        ledger = l
        recordedThisSession = true
        if rolledOver || now.timeIntervalSince(lastSave) >= Self.saveInterval {
            save(now: now)
        }
    }

    var summary: SSDSummary? {
        guard let l = ledger else { return nil }
        let recent = l.days.filter(\.complete).suffix(Self.medianWindow).map(\.bytes).sorted()
        var alert = Self.alertFloorBytes
        if recent.count >= Self.minDaysForMedian {
            let mid = recent.count / 2
            let median = recent.count % 2 == 1 ? recent[mid] : (recent[mid - 1] + recent[mid]) / 2
            alert = max(alert, median * Self.alertMultiple)
        }
        return SSDSummary(day: l.day, todayBytes: l.todayBytes,
                          countingSince: l.fromMidnight ? nil : l.countingSince,
                          days: l.days, gap: l.gap, alertBytes: alert)
    }

    /* Returns false only when there was something to save and it could not be written. */
    @discardableResult
    func save(now: Date = Date()) -> Bool {
        guard dirty, let ledger else { return true }
        lastSave = now   // a failing disk is retried hourly, not on every reading
        do {
            try FileManager.default.createDirectory(
                at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
            try JSONEncoder().encode(ledger).write(to: file, options: .atomic)
        } catch {
            return false
        }
        dirty = false
        saveCount += 1
        return true
    }

    private func dayString(_ date: Date) -> String {
        let c = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }

    private func isNextDay(_ day: String, after previous: String) -> Bool {
        let p = previous.split(separator: "-").compactMap { Int($0) }
        guard p.count == 3,
              let noon = calendar.date(from: DateComponents(year: p[0], month: p[1], day: p[2], hour: 12)),
              let next = calendar.date(byAdding: .day, value: 1, to: noon) else { return false }
        return dayString(next) == day
    }
}

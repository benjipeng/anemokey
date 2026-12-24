import Darwin
import Foundation

enum LogLevel: String, Sendable {
    case info = "INFO"
    case warn = "WARN"
    case err = "ERR"

    static func parse(_ raw: String) -> LogLevel {
        switch raw.uppercased() {
        case "WARN", "WARNING":
            return .warn
        case "ERR", "ERROR":
            return .err
        default:
            return .info
        }
    }
}

/* Buffered, size-bounded, SSD-friendly rolling event logger owned by the unprivileged app.
   - Strict disk cap: 3 files (.log, .log.1, .log.2) x 256 KiB = 768 KiB max.
   - Symlink-safe: mkdir(0700) + lstat(S_ISDIR & uid) + open(O_DIRECTORY|O_NOFOLLOW) + openat(O_NOFOLLOW).
   - Low write amplification: 8 KiB RAM buffer, 60s identical-event coalescing, no 1 Hz writes, no fsync. */
final class EventLogger: @unchecked Sendable {
    static let kMaxLogFileBytes = 262_144          // 256 KiB per file (x3 = 768 KiB total max)
    static let kBufferCapacity = 8_192             // 8 KiB in-memory buffer
    static let kFlushThresholdBytes = 4_096        // Flush when buffer >= 4 KiB
    static let kPeriodicFlushNs: UInt64 = 30_000_000_000  // 30s lazy flush when dirty
    static let kDedupWindowNs: UInt64 = 60_000_000_000    // 60s identical-event coalescing

    static var defaultDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/Anemokey", isDirectory: true)
    }

    private struct DedupKey: Equatable {
        let src: String
        let level: LogLevel
        let message: String
    }

    private let directory: URL
    private let maxFileBytes: Int
    private let lock = NSLock()

    private var dirFd: Int32 = -1
    private var fileFd: Int32 = -1
    private var currentFileBytes: Int = 0
    private var buffer: Data
    private var firstDirtyNs: UInt64 = 0
    private var lastFlushNs: UInt64 = 0
    private var closed: Bool = false

    private var lastKey: DedupKey?
    private var lastWindowStartNs: UInt64 = 0
    private var lastSuppressedEpochMs: Int64 = 0
    private var suppressedCount: Int = 0

    /* Diagnostic counter for tests (number of write() syscalls issued). */
    private var _writeCount: Int = 0
    var writeCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _writeCount
    }

    init(directory: URL = EventLogger.defaultDirectory, maxFileBytes: Int = EventLogger.kMaxLogFileBytes) {
        self.directory = directory
        self.maxFileBytes = max(1024, maxFileBytes)
        self.buffer = Data(capacity: Self.kBufferCapacity)
    }

    deinit {
        flushAndClose()
    }

    static func nowMonotonicNs() -> UInt64 {
        clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
    }

    static func nowWallEpochMs() -> Int64 {
        var tv = timeval()
        if gettimeofday(&tv, nil) != 0 {
            return 0
        }
        return Int64(tv.tv_sec) * 1000 + Int64(tv.tv_usec / 1000)
    }

    func log(
        _ level: LogLevel,
        src: String = "app",
        _ message: String,
        epochMs: Int64? = nil,
        nowNs: UInt64? = nil
    ) {
        let tsMs = epochMs ?? Self.nowWallEpochMs()
        let mono = nowNs ?? Self.nowMonotonicNs()
        let cleanSrc = Self.sanitize(src)
        let cleanMsg = Self.sanitize(message)

        lock.lock()
        defer { lock.unlock() }
        guard !closed else { return }

        let key = DedupKey(src: cleanSrc, level: level, message: cleanMsg)
        if let prev = lastKey, prev == key,
           mono >= lastWindowStartNs,
           (mono - lastWindowStartNs) < Self.kDedupWindowNs {
            suppressedCount += 1
            lastSuppressedEpochMs = tsMs
            return
        }

        var urgentSummary = false
        if suppressedCount > 0, let prev = lastKey {
            appendLineLocked(
                epochMs: lastSuppressedEpochMs,
                level: prev.level,
                src: prev.src,
                message: "\(prev.message) suppressed=\(suppressedCount)",
                nowNs: mono
            )
            if prev.level == .err {
                urgentSummary = true
            }
            suppressedCount = 0
        }

        appendLineLocked(
            epochMs: tsMs,
            level: level,
            src: cleanSrc,
            message: cleanMsg,
            nowNs: mono
        )
        lastKey = key
        lastWindowStartNs = mono
        lastSuppressedEpochMs = tsMs

        /* Buffer INFO and WARN on the 30s / 4 KiB cadence; flush immediately only on ERR. */
        if level == .err || urgentSummary || buffer.count >= Self.kFlushThresholdBytes {
            flushLocked(nowNs: mono)
        }
    }

    /* Called lazily from ioQueue's existing timer; no extra timers or 1 Hz writes. */
    func periodicFlushIfNeeded(nowNs: UInt64? = nil) {
        let mono = nowNs ?? Self.nowMonotonicNs()
        lock.lock()
        defer { lock.unlock() }
        guard !closed else { return }

        if suppressedCount > 0, let prev = lastKey,
           mono >= lastWindowStartNs,
           (mono - lastWindowStartNs) >= Self.kDedupWindowNs {
            appendLineLocked(
                epochMs: lastSuppressedEpochMs,
                level: prev.level,
                src: prev.src,
                message: "\(prev.message) suppressed=\(suppressedCount)",
                nowNs: mono
            )
            suppressedCount = 0
            lastKey = nil
        }

        if !buffer.isEmpty, firstDirtyNs > 0, mono >= firstDirtyNs,
           (mono - firstDirtyNs) >= Self.kPeriodicFlushNs {
            flushLocked(nowNs: mono)
        }
    }

    func flush(nowNs: UInt64? = nil) {
        let mono = nowNs ?? Self.nowMonotonicNs()
        lock.lock()
        defer { lock.unlock() }
        guard !closed else { return }
        if suppressedCount > 0, let prev = lastKey {
            appendLineLocked(
                epochMs: lastSuppressedEpochMs,
                level: prev.level,
                src: prev.src,
                message: "\(prev.message) suppressed=\(suppressedCount)",
                nowNs: mono
            )
            suppressedCount = 0
            lastKey = nil
        }
        if !buffer.isEmpty {
            flushLocked(nowNs: mono)
        }
    }

    func flushAndClose(nowNs: UInt64? = nil) {
        let mono = nowNs ?? Self.nowMonotonicNs()
        lock.lock()
        defer { lock.unlock() }
        if !closed {
            if suppressedCount > 0, let prev = lastKey {
                appendLineLocked(
                    epochMs: lastSuppressedEpochMs,
                    level: prev.level,
                    src: prev.src,
                    message: "\(prev.message) suppressed=\(suppressedCount)",
                    nowNs: mono
                )
                suppressedCount = 0
                lastKey = nil
            }
            if !buffer.isEmpty {
                flushLocked(nowNs: mono)
            }
            closed = true
        }
        if fileFd >= 0 {
            Darwin.close(fileFd)
            fileFd = -1
        }
        if dirFd >= 0 {
            Darwin.close(dirFd)
            dirFd = -1
        }
    }

    private static func sanitize(_ s: String) -> String {
        var out = String()
        out.reserveCapacity(s.utf8.count)
        for scalar in s.unicodeScalars {
            if scalar.value < 0x20 || scalar.value == 0x7f {
                out.append(" ")
            } else {
                out.unicodeScalars.append(scalar)
            }
        }
        return out
    }

    private static func formatUtcTimestamp(_ epochMs: Int64) -> String {
        var sec = time_t(epochMs / 1000)
        var ms = Int(epochMs % 1000)
        if ms < 0 {
            ms += 1000
            sec -= 1
        }
        var tmVal = tm()
        gmtime_r(&sec, &tmVal)

        let y = max(0, min(9999, Int(tmVal.tm_year) + 1900))
        let mo = max(1, min(12, Int(tmVal.tm_mon) + 1))
        let d = max(1, min(31, Int(tmVal.tm_mday)))
        let h = max(0, min(23, Int(tmVal.tm_hour)))
        let mi = max(0, min(59, Int(tmVal.tm_min)))
        let s = max(0, min(60, Int(tmVal.tm_sec)))

        @inline(__always) func digit(_ v: Int) -> UInt8 { UInt8(48 + (v % 10)) }
        let bytes: [UInt8] = [
            digit(y / 1000), digit(y / 100), digit(y / 10), digit(y), 0x2d,
            digit(mo / 10), digit(mo), 0x2d,
            digit(d / 10), digit(d), 0x54,
            digit(h / 10), digit(h), 0x3a,
            digit(mi / 10), digit(mi), 0x3a,
            digit(s / 10), digit(s), 0x2e,
            digit(ms / 100), digit(ms / 10), digit(ms), 0x5a,
        ]
        return String(decoding: bytes, as: UTF8.self)
    }

    private func appendLineLocked(
        epochMs: Int64,
        level: LogLevel,
        src: String,
        message: String,
        nowNs: UInt64
    ) {
        if buffer.isEmpty {
            firstDirtyNs = nowNs
        }
        let ts = Self.formatUtcTimestamp(epochMs)
        let line = "\(ts) \(level.rawValue) [\(src)] \(message)\n"
        /* Cap RAM buffer at 2x capacity if disk writes persistently fail (e.g. symlink rejected). */
        if buffer.count + line.utf8.count > Self.kBufferCapacity * 2 {
            buffer.removeAll(keepingCapacity: true)
            firstDirtyNs = nowNs
        }
        buffer.append(contentsOf: line.utf8)
    }

    private func ensureDirAndFileOpenLocked() -> Bool {
        let uid = getuid()
        if dirFd < 0 {
            let dirPath = directory.path
            if Darwin.mkdir(dirPath, 0o700) != 0 && errno != EEXIST {
                return false
            }
            var lst = stat()
            guard Darwin.lstat(dirPath, &lst) == 0,
                  (lst.st_mode & S_IFMT) == S_IFDIR,
                  lst.st_uid == uid else {
                return false
            }
            let dfd = Darwin.open(dirPath, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            if dfd < 0 {
                return false
            }
            var dst = stat()
            guard Darwin.fstat(dfd, &dst) == 0,
                  (dst.st_mode & S_IFMT) == S_IFDIR,
                  dst.st_uid == uid else {
                Darwin.close(dfd)
                return false
            }
            dirFd = dfd
        }

        if fileFd < 0 {
            let fd = Darwin.openat(
                dirFd,
                "anemokey.log",
                O_WRONLY | O_CREAT | O_APPEND | O_NOFOLLOW | O_CLOEXEC,
                0o600
            )
            if fd < 0 {
                return false
            }
            var fst = stat()
            guard Darwin.fstat(fd, &fst) == 0,
                  (fst.st_mode & S_IFMT) == S_IFREG,
                  fst.st_uid == uid else {
                Darwin.close(fd)
                return false
            }
            fileFd = fd
            currentFileBytes = Int(max(0, fst.st_size))
        }
        return true
    }

    private func rotateLocked() -> Bool {
        guard dirFd >= 0 else { return false }
        if fileFd >= 0 {
            Darwin.close(fileFd)
            fileFd = -1
        }

        _ = Darwin.unlinkat(dirFd, "anemokey.log.2", 0)

        var st1 = stat()
        if Darwin.fstatat(dirFd, "anemokey.log.1", &st1, AT_SYMLINK_NOFOLLOW) == 0 {
            if (st1.st_mode & S_IFMT) == S_IFREG {
                _ = Darwin.renameat(dirFd, "anemokey.log.1", dirFd, "anemokey.log.2")
            } else {
                _ = Darwin.unlinkat(dirFd, "anemokey.log.1", 0)
            }
        }

        var st0 = stat()
        if Darwin.fstatat(dirFd, "anemokey.log", &st0, AT_SYMLINK_NOFOLLOW) == 0 {
            if (st0.st_mode & S_IFMT) == S_IFREG {
                _ = Darwin.renameat(dirFd, "anemokey.log", dirFd, "anemokey.log.1")
            } else {
                _ = Darwin.unlinkat(dirFd, "anemokey.log", 0)
            }
        }

        let fd = Darwin.openat(
            dirFd,
            "anemokey.log",
            O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW | O_CLOEXEC,
            0o600
        )
        if fd < 0 {
            return false
        }
        var fst = stat()
        let uid = getuid()
        guard Darwin.fstat(fd, &fst) == 0,
              (fst.st_mode & S_IFMT) == S_IFREG,
              fst.st_uid == uid else {
            Darwin.close(fd)
            return false
        }
        fileFd = fd
        currentFileBytes = 0
        return true
    }

    private func flushLocked(nowNs: UInt64) {
        guard !buffer.isEmpty else { return }
        guard ensureDirAndFileOpenLocked() else { return }

        if currentFileBytes > 0 && currentFileBytes + buffer.count > maxFileBytes {
            guard rotateLocked() else { return }
        }

        let total = buffer.count
        var offset = 0
        let ok = buffer.withUnsafeBytes { rawBuf -> Bool in
            guard let base = rawBuf.baseAddress else { return false }
            while offset < total {
                let n = Darwin.write(fileFd, base.advanced(by: offset), total - offset)
                if n > 0 {
                    _writeCount += 1
                    offset += n
                } else if n < 0 && errno == EINTR {
                    continue
                } else {
                    return false
                }
            }
            return true
        }

        if ok {
            currentFileBytes += offset
            buffer.removeAll(keepingCapacity: true)
            firstDirtyNs = 0
            lastFlushNs = nowNs
        } else {
            if offset > 0 {
                currentFileBytes += offset
                buffer.removeSubrange(0..<offset)
            }
            /* Re-open on next flush attempt if fd errored. */
            if fileFd >= 0 {
                Darwin.close(fileFd)
                fileFd = -1
            }
        }
    }
}

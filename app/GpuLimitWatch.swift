import Foundation

/* Decides whether the GPU limit is actually being exceeded. macOS enforces the limit on average, so
   single seconds may overshoot (20.9 W was measured under a 12 W limit that was holding fine), and
   the ceiling it reports can move while real power stays put. Only a 10 s average counts. */
struct GpuLimitWatch {
    static let window = 10
    private var target: Double?
    private var watts: [Double] = []

    /* Call once per second. targetW is nil when no limit is set. */
    mutating func add(watts w: Double?, targetW: Double?) {
        if targetW != target {
            target = targetW
            watts.removeAll()
        }
        guard targetW != nil, let w else { return }
        watts.append(w)
        watts.removeFirst(max(0, watts.count - Self.window))
    }

    /* nil until a full window has been measured since the limit was set. */
    var average: Double? {
        watts.count == Self.window ? watts.reduce(0, +) / Double(Self.window) : nil
    }

    var isExceeded: Bool {
        guard let average, let target else { return false }
        return average > target + max(1, target * 0.1)
    }
}

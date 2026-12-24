import AppKit
import SwiftUI

/* The popover answers one question first: where are the watts going? One stacked chart shows it
   over time, and the table under it is also the chart's legend, in the same top-to-bottom order.
   Colours follow the app icon's blue, amber, and teal, plus gold for the caches, pink for the
   screen, and violet for the SSD. Colours used for text are deeper. */
enum Ink {
    static let cpu = adaptive(0x2388F2, 0x3F9BFF)
    static let gpu = adaptive(0xFF8330, 0xF0762A)
    static let memory = adaptive(0x00B796, 0x0FB392)
    static let caches = adaptive(0xD9B310, 0xD0AC1F)
    static let screen = adaptive(0xE0559A, 0xE0609F)
    static let ssd = adaptive(0x7A5AF0, 0x9B82FF)
    static let rest = adaptive(0xDADDE1, 0x7A8087)
    static let warning = adaptive(0xC2410C, 0xFF9F2E)
    static let lowPower = adaptive(0x9A6A00, 0xFFD60A)
    static let warningOnGlass = adaptive(0x701E00, 0xFFCB85)
    static let lowPowerOnGlass = adaptive(0x6B4900, 0xFFD60A)

    /* The menu bar stays pastel and quiet; the popover above is where colour is loud. */
    static let loadLowNS = adaptiveNS(0x86C79C, 0xA2D9B4)
    static let loadRaisedNS = adaptiveNS(0xF0AC70, 0xF5BE8E)
    static let loadHighNS = adaptiveNS(0xEC8499, 0xF59DB0)
    static let warningNS = adaptiveNS(0xAD4F2E, 0xF4A98C)
    static let heldNS = adaptiveNS(0x4568A3, 0xA9C4F5)
    static let lowPowerNS = adaptiveNS(0x856514, 0xF3DD94)
    static let hairline = Color.primary.opacity(0.1)

    private static func adaptive(_ light: UInt32, _ dark: UInt32) -> Color {
        Color(nsColor: adaptiveNS(light, dark))
    }

    private static func adaptiveNS(_ light: UInt32, _ dark: UInt32) -> NSColor {
        NSColor(name: nil) { appearance in
            let hex = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
                           green: CGFloat((hex >> 8) & 0xFF) / 255,
                           blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
        }
    }
}

private enum Format {
    static let missing = "–"

    static func watts(_ v: Double?) -> String { v.map { String(format: "%.1f W", $0) } ?? missing }
    static func wholeWatts(_ v: Double?) -> String { v.map { String(format: "%.0f W", $0) } ?? missing }
    static func bareWatts(_ v: Double?) -> String { v.map { String(format: "%.1f", $0) } ?? missing }
    static func bareWholeWatts(_ v: Double?) -> String { v.map { String(format: "%.0f", $0) } ?? missing }
    static func percent(_ v: Double?) -> String { v.map { String(format: "%.0f%%", $0) } ?? missing }
    static func degrees(_ v: Double?) -> String { v.map { String(format: "%.0f°", $0) } ?? missing }

    static func bytes(_ v: UInt64) -> String {
        let gb = Double(v) / 1e9
        if gb < 0.1 { return String(format: "%.0f MB", gb * 1000) }
        if gb >= 1000 { return String(format: "%.1f TB", gb / 1000) }
        return String(format: gb < 10 ? "%.1f GB" : "%.0f GB", gb)
    }

    /* "No swap  6 GB/s  20 GB". Under 50 MB of swap is leftover, not pressure. */
    static func memory(usedGb: Double?, bandwidthGbs: Double?, swap: UInt64?) -> String {
        [swap.map { $0 < 50_000_000 ? "No swap" : "Swap \(memory($0))" },
         bandwidthGbs.map { String(format: "%.0f GB/s", $0) },
         usedGb.map { String(format: "%.0f GB", $0) } ?? missing]
            .compactMap { $0 }.joined(separator: "  ")
    }

    /* Memory counts in binary gigabytes, like Activity Monitor; drives count in decimal ones. */
    static func memory(_ v: UInt64) -> String { bytes(UInt64(Double(v) * 1e9 / 1_073_741_824)) }

    static func rate(_ v: Double?) -> String {
        guard let v else { return missing }
        let mb = v / 1e6
        if mb >= 1000 { return String(format: "%.1f GB/s", mb / 1000) }
        return String(format: mb < 10 ? "%.1f MB/s" : "%.0f MB/s", mb)
    }

    static func day(_ key: String) -> String {
        let p = key.split(separator: "-").compactMap { Int($0) }
        guard p.count == 3,
              let date = Calendar.current.date(from: DateComponents(year: p[0], month: p[1], day: p[2])) else { return key }
        return date.formatted(.dateTime.month(.abbreviated).day())
    }
}

/* Power over the last 90 seconds. The height of a bar is the total on a log scale, so idle and
   a burst in the same minute are both readable. Inside a bar the colours split that height by plain share:
   stacking the parts on a log scale would make whatever sits at the bottom look largest. Stable
   loads sit at the bottom so movement in the CPU and GPU is not shaken by what is underneath.
   Seconds without a total are left empty. */
private struct PowerChart: View {
    let history: [HistorySample]
    @Binding var secondsAgo: Int?

    private static let slots = MonitorModel.maxHistoryCount
    /* From 1 W up to the first step that holds the highest reading on screen. Few, fixed steps keep
       the scale from shifting every second, and a burst keeps its step until it scrolls away. */
    private struct Scale {
        let top: Double
        let marks: [Int]

        private static let steps = [Scale(top: 10, marks: [10, 3]), Scale(top: 20, marks: [20, 5]),
                                    Scale(top: 50, marks: [50, 10]), Scale(top: 100, marks: [100, 10]),
                                    Scale(top: 200, marks: [200, 20]), Scale(top: 500, marks: [500, 30])]

        static func fitting(_ peak: Double) -> Scale { steps.first { peak <= $0.top } ?? steps[steps.count - 1] }

        func fraction(_ watts: Double) -> CGFloat { CGFloat(min(1, max(0, log(watts) / log(top)))) }
    }

    var body: some View {
        let scale = Scale.fitting(history.compactMap(\.totalW).max() ?? 0)
        /* The scale has its own column, because the newest and often tallest bars are on the right. */
        HStack(spacing: 4) {
            bars(scale)
            GeometryReader { geo in
                ForEach(scale.marks, id: \.self) { mark in
                    Text("\(mark) W")
                        .font(.system(size: 9))
                        .quiet()
                        .fixedSize()
                        .frame(width: geo.size.width, alignment: .trailing)
                        .position(x: geo.size.width / 2, y: max(5, geo.size.height * (1 - scale.fraction(Double(mark)))))
                }
            }
            .frame(width: 27)
            .accessibilityHidden(true)
        }
        .frame(height: 56)
        .help("Height is total power on a log scale. Colours show each part's share of it.")
    }

    private func bars(_ scale: Scale) -> some View {
        Canvas { ctx, size in
            let step = size.width / CGFloat(Self.slots)
            let first = Self.slots - history.count

            for mark in scale.marks {
                let y = size.height * (1 - scale.fraction(Double(mark)))
                ctx.fill(Path(CGRect(x: 0, y: y, width: size.width, height: 0.5)), with: .color(.primary.opacity(0.15)))
            }

            for (i, s) in history.enumerated() {
                guard let rest = s.restW, let total = s.totalW, total > 0 else { continue }
                let parts = [(rest, Ink.rest), (s.ssdW ?? 0, Ink.ssd), (s.screenW ?? 0, Ink.screen),
                             (s.cachesW ?? 0, Ink.caches), (s.memoryW ?? 0, Ink.memory),
                             (s.gpuW ?? 0, Ink.gpu), (s.cpuW ?? 0, Ink.cpu)]
                /* Estimates can add up to more than the total. They still share its height. */
                let perWatt = max(1, size.height * scale.fraction(total)) / CGFloat(parts.reduce(0) { $0 + $1.0 })
                let x = CGFloat(first + i) * step
                let faded = secondsAgo != nil && secondsAgo != history.count - 1 - i
                var y = size.height
                for (watts, color) in parts {
                    let h = CGFloat(watts) * perWatt
                    guard h > 0.25 else { continue }
                    /* A sliver of background between layers keeps neighbours distinct without colour. */
                    let gap: CGFloat = h > 3 ? 1 : 0
                    ctx.fill(Path(CGRect(x: x, y: y - h + gap, width: step - 0.75, height: h - gap)),
                             with: .color(color.opacity(faded ? 0.35 : 1)))
                    y -= h
                }
            }
        }
        .overlay(alignment: .bottom) { Ink.hairline.frame(height: 1) }
        .overlay {
            GeometryReader { geo in
                Color.clear.contentShape(Rectangle()).onContinuousHover { phase in
                    guard case .active(let p) = phase else { secondsAgo = nil; return }
                    let slot = Int(p.x / geo.size.width * CGFloat(Self.slots))
                    let ago = Self.slots - 1 - slot
                    secondsAgo = (0..<history.count).contains(ago) ? ago : nil
                }
            }
        }
        .accessibilityElement()
        .accessibilityLabel("Power over the last 90 seconds")
        .accessibilityValue(Format.watts(history.last?.totalW))
    }
}

private struct SSDSection: View {
    let ssd: SSDSnapshot
    let topWriter: AppUse?
    @State private var hoveredDay: Int?

    private struct Bar { let label: String; let bytes: UInt64; let partial: Bool }

    private func bars(_ s: SSDSummary) -> [Bar] {
        s.days.suffix(13).map { Bar(label: Format.day($0.day), bytes: $0.bytes, partial: !$0.complete) }
            + [Bar(label: "Today", bytes: s.todayBytes, partial: false)]
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .bottom, spacing: 0) {
                figure(heading, value).frame(width: 144, alignment: .leading)
                if let s = ssd.summary, !s.days.isEmpty {
                    chart(bars(s), alert: s.alertBytes)
                } else {
                    figure("Writing now", Format.rate(ssd.writeRate))
                }
            }
            if let s = ssd.summary, s.isOverAlert {
                Notice("More than your \(Format.bytes(s.alertBytes)) alert level for one day.")
            }
            /* The writer comes and goes every few seconds. It has a line of its own that is always
               there, so nothing below it moves. */
            VStack(alignment: .leading, spacing: 1) {
                Text(activity).lineLimit(1).truncationMode(.middle)
                Text(lifetime).lineLimit(1)
                if let gap = ssd.summary?.gap {
                    Text("\(Format.bytes(gap.bytes)) of that while Anemokey was closed, \(Format.day(gap.from)) to \(Format.day(gap.to)).")
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .font(.system(size: 10))
            .monospacedDigit()
            .quiet()
        }
    }

    private func figure(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(label).font(.system(size: 11)).quiet()
            Text(value).font(.system(size: 16, weight: .medium)).monospacedDigit()
        }
        .lineLimit(1)
    }

    private var hovered: Bar? {
        guard let s = ssd.summary, let i = hoveredDay else { return nil }
        let all = bars(s)
        return all.indices.contains(i) ? all[i] : nil
    }

    private var heading: String {
        if let h = hovered { return h.partial ? "\(h.label), part of the day" : h.label }
        guard let since = ssd.summary?.countingSince else { return "SSD writes today" }
        return "SSD writes since \(since.formatted(date: .omitted, time: .shortened))"
    }

    private var value: String {
        if let h = hovered { return Format.bytes(h.bytes) }
        return ssd.summary.map { Format.bytes($0.todayBytes) } ?? Format.missing
    }

    /* Until there is a full day to chart, the write speed has its own figure above. */
    private var activity: String {
        let writer = topWriter.map { "\($0.name), \(Format.rate($0.writeRate))" }
        if let s = ssd.summary, !s.days.isEmpty {
            return "Writing \(Format.rate(ssd.writeRate)) now." + (writer.map { " Most by \($0)." } ?? "")
        }
        return writer.map { "Most by \($0)." } ?? "No app is writing much right now."
    }

    private var lifetime: String {
        guard let life = ssd.lifetimeBytes, let used = ssd.percentUsed else {
            return "SSD counters not responding. Retrying."
        }
        return "\(used)% of rated life used, \(Format.bytes(life)) in total" + (ssd.tempC.map { ", \($0)°." } ?? ".")
    }

    private func chart(_ bars: [Bar], alert: UInt64) -> some View {
        let peak = Double(bars.map(\.bytes).max() ?? 0)
        let top = max(peak, 1)
        return Canvas { ctx, size in
            let step = size.width / 14
            for (i, b) in bars.enumerated() {
                let h = max(1.5, CGFloat(Double(b.bytes) / top) * size.height)
                let rect = CGRect(x: CGFloat(14 - bars.count + i) * step, y: size.height - h, width: step - 2, height: h)
                let shape = Path(roundedRect: rect, cornerRadii: .init(topLeading: 2, topTrailing: 2))
                let color = b.bytes > alert ? Ink.warning : Ink.ssd
                /* Today is solid, earlier days lighter, partly counted days lightest. */
                ctx.fill(shape, with: .color(color.opacity(i == bars.count - 1 ? 1 : (b.partial ? 0.22 : 0.45))))
            }
            if Double(alert) <= top {
                let y = size.height - CGFloat(Double(alert) / top) * size.height
                ctx.stroke(Path { $0.move(to: CGPoint(x: 0, y: y)); $0.addLine(to: CGPoint(x: size.width, y: y)) },
                           with: .color(.secondary), style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
            }
        }
        .frame(width: 126, height: 28)
        .contentShape(Rectangle())
        .onContinuousHover { phase in
            guard case .active(let p) = phase else { hoveredDay = nil; return }
            hoveredDay = Int(p.x / 9) - (14 - bars.count)
        }
        .accessibilityElement()
        .accessibilityLabel("SSD writes by day")
        .accessibilityValue(bars.map { "\($0.label) \(Format.bytes($0.bytes))" }.joined(separator: ", "))
    }
}

/* Supporting text: the system's secondary colour, or a stronger one on glass. */
private struct Quiet: ViewModifier {
    @Environment(\.onGlass) private var onGlass
    @Environment(\.colorScheme) private var scheme

    func body(content: Content) -> some View {
        content.foregroundStyle(onGlass ? AnyShapeStyle(Color.primary.opacity(scheme == .dark ? 0.94 : 0.88))
                                        : AnyShapeStyle(.secondary))
    }
}

private extension View {
    func quiet() -> some View { modifier(Quiet()) }
}

private struct Notice: View {
    let text: String
    @Environment(\.onGlass) private var onGlass
    init(_ text: String) { self.text = text }

    var body: some View {
        Label(text, systemImage: "exclamationmark.triangle.fill")
            .font(.system(size: 10))
            .foregroundStyle(onGlass ? Ink.warningOnGlass : Ink.warning)
            .fixedSize(horizontal: false, vertical: true)
    }
}

struct PopoverView: View {
    @ObservedObject var model: MonitorModel
    var onOpenWindow: (() -> Void)?   // nil when this already is the window
    @State private var secondsAgo: Int?
    @State private var heldApps: AppsSnapshot?
    @AppStorage("appSort") private var appSort = AppSort.load
    @State private var isOverApps = false
    @Environment(\.onGlass) private var onGlass

    var body: some View {
        let vs = model.viewState

        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 7) {
                header(vs)
                /* The big number has empty space under it, so the chart moves up into it, unless a note
                   sits between the two. */
                PowerChart(history: vs.history, secondsAgo: $secondsAgo)
                    .padding(.top, hasNote(vs) ? 0 : -6)
                table(vs)
            }
            Ink.hairline.frame(height: 1)
            appList(vs.apps)
            Ink.hairline.frame(height: 1)
            SSDSection(ssd: vs.ssd, topWriter: vs.apps.topWriter)
            Ink.hairline.frame(height: 1)
            controls(vs)
            footer(vs)
        }
        .padding(.horizontal, 13)
        .padding(.vertical, 11)
        .frame(width: 296)
        .fixedSize(horizontal: false, vertical: true)
    }

    /* The second under the pointer, or nil for live values. */
    private func pointed(_ vs: TelemetryViewState) -> HistorySample? {
        guard let ago = secondsAgo, ago < vs.history.count else { return nil }
        return vs.history[vs.history.count - 1 - ago]
    }

    private func sensorsSilent(_ vs: TelemetryViewState) -> Bool {
        vs.diePeakTempC == nil && !vs.history.isEmpty
    }

    private func hasNote(_ vs: TelemetryViewState) -> Bool {
        sensorsSilent(vs) || vs.lowPowerMode || vs.thermalLevel > 0
    }

    private func header(_ vs: TelemetryViewState) -> some View {
        let past = pointed(vs)
        let total = past.map(\.totalW) ?? vs.totalPowerW
        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .lastTextBaseline, spacing: 4) {
                Text(total.map { String(format: "%.0f", $0) } ?? Format.missing)
                    .font(.system(size: 32, weight: .medium))
                    .foregroundStyle(vs.lowPowerMode && past == nil ? (onGlass ? Ink.lowPowerOnGlass : Ink.lowPower) : .primary)
                Text("watts").font(.system(size: 12)).quiet()
                Spacer()
                if past != nil {
                    Text(secondsAgo == 0 ? "Now" : "\(secondsAgo ?? 0) s ago")
                        .font(.system(size: 11)).monospacedDigit().quiet()
                } else {
                    VStack(alignment: .trailing, spacing: 2) {
                        HStack(spacing: 4) {
                            Text("Hottest").quiet()
                            Text(Format.degrees(vs.diePeakTempC)).padding(.trailing, 4)
                            Text("Palm rest").quiet()
                            Text(Format.degrees(vs.palmTempC))
                        }
                        HStack(spacing: 4) {
                            Text("Fans").quiet()
                            Text(fanSpeeds(vs))
                        }
                    }
                    .lineLimit(1)
                    .font(.system(size: 11)).monospacedDigit()
                }
            }
            if sensorsSilent(vs) {
                Notice("The temperature sensors aren't responding. Trying again every 30 seconds.")
            }
            if vs.lowPowerMode {
                Text("Low Power Mode is on, so readings run lower.")
                    .font(.system(size: 10)).quiet()
            }
            if vs.thermalLevel > 0 {
                Notice(vs.thermalLevel == 1 ? "macOS reports mild heat pressure." : "macOS is slowing this Mac to cool it down.")
            }
        }
    }

    private func table(_ vs: TelemetryViewState) -> some View {
        let past = pointed(vs)
        let live = past == nil
        return VStack(spacing: 3) {
            row(Ink.cpu, "CPU", load: Format.percent(vs.cpuPct), temp: Format.degrees(vs.cpuTempC),
                power: Format.wholeWatts(live ? vs.cpuPowerW : past?.cpuW), live: live)
                .help("Good to about 1 W. macOS lowers the clocks in Low Power Mode or when the GPU is busy, so the same work can draw far less.")
            row(Ink.gpu, "GPU", load: Format.percent(vs.gpuPct), temp: Format.degrees(vs.gpuTempC),
                power: Format.watts(live ? vs.gpuPowerW : past?.gpuW), live: live)
                .help("macOS estimates this, and the estimate runs low for some kinds of work, including running models. Use the total to judge a job.")
            row(Ink.memory, "Memory", load: Format.memory(usedGb: vs.memUsedGb, bandwidthGbs: vs.memBwGbs, swap: vs.swapBytes),
                temp: nil, power: Format.watts(live ? vs.dramPowerW : past?.memoryW), live: live)
                .help("Swap, current bandwidth (reads plus writes, approximate), and memory in use. The watts are most likely a macOS estimate and rise with bandwidth.")
            HStack(spacing: 0) {
                small(Ink.caches, "Caches", Format.bareWholeWatts(live ? vs.cachesPowerW : past?.cachesW))
                    .help("Caches, the memory controller, and the links between them: what macOS counts for moving data around the chip. Running models raises it.")
                Spacer(minLength: 4)
                small(Ink.screen, "Screen", Format.bareWatts(live ? vs.screenPowerW : past?.screenW))
                    .help("The backlight of the built-in display. It rises with brightness and with how much of the screen is light.")
                Spacer(minLength: 4)
                small(Ink.ssd, "SSD", Format.bareWatts(live ? vs.ssdPowerW : past?.ssdW))
                    .help("Close to zero when idle, about 4 W at full speed.")
                Spacer(minLength: 4)
                small(Ink.rest, "Other", Format.wholeWatts((live ? vs.history.last : past)?.restW))
                    .help("The total minus everything else here. It covers the logic board, wireless, and power conversion, plus whatever macOS leaves out when it estimates the chip. Expect a few watts at idle and up to about 8 W when the GPU is busy.")
            }
            .font(.system(size: 11))
            .padding(.top, 2)
        }
        .font(.system(size: 12))
        .monospacedDigit()
    }

    /* Always the same number of rows, so the popover does not change height as the list fills in. The list holds
       still under the pointer, because a row that moves away cannot be selected and copied. */
    private func appList(_ live: AppsSnapshot) -> some View {
        let apps = (heldApps ?? live).top[appSort] ?? []
        return VStack(spacing: 2) {
            HStack(alignment: .firstTextBaseline, spacing: 0) {
                Text(appSort == .load ? "Busiest apps" : "Apps by \(appSort == .memory ? "memory" : appSort.rawValue.uppercased())")
                    .font(.system(size: 12, weight: .medium))
                Spacer(minLength: 6)
                sortHeader("CPU", .cpu, width: 40)
                sortHeader("GPU", .gpu, width: 38)
                sortHeader("Memory", .memory, width: 52)
            }
            ForEach(apps, id: \.name) { appRow($0) }
            ForEach(min(apps.count, AppsSnapshot.rows)..<AppsSnapshot.rows, id: \.self) { i in
                Text(apps.isEmpty && i == 0 ? "Measuring…" : " ")
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .quiet()
            }
        }
        .font(.system(size: 11))
        .monospacedDigit()
        .onHover { over in
            isOverApps = over
            heldApps = over && !live.top.isEmpty ? live : nil
        }
        .onChange(of: live) {   // the pointer was already here when the first list arrived
            if isOverApps && heldApps == nil && !live.top.isEmpty { heldApps = live }
        }
    }

    /* Click a column to sort by it, and again to go back to CPU plus GPU. */
    private func sortHeader(_ title: String, _ sort: AppSort, width: CGFloat) -> some View {
        let active = appSort == sort
        return Button { appSort = active ? .load : sort } label: {
            Group {
                if active { Text(title).fontWeight(.semibold).underline() } else { Text(title).quiet() }
            }
            .frame(width: width, alignment: .trailing)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(active ? "Sort by CPU plus GPU again." : "Sort by \(title).")
        .accessibilityAddTraits(active ? .isSelected : [])
    }

    private func appRow(_ app: AppUse) -> some View {
        appColumns(cpu: String(format: "%.1f%%", app.cpuPct), gpu: Format.percent(app.gpuPct),
                   memory: Format.memory(app.memoryBytes)) {
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Text(app.name).truncationMode(.middle)
                Text(verbatim: "\(app.pid)")
                    .font(.system(size: 10))
                    .quiet()
                    .textSelection(.enabled)
                    .layoutPriority(1)
                    .accessibilityLabel("Process ID \(app.pid)")
            }
        }
        .contentShape(Rectangle())
        .help(appDetail(app))
        .contextMenu {
            if app.pid != getpid() {
                Button("Quit \(app.name)") { ProcessControl.quit(app) }
                Button("Force Quit \(app.name)…") { ProcessControl.confirmForceQuit(app) }
                Divider()
            }
            Button("Copy Process ID") { copy("\(app.pid)") }
            if let command = app.command { Button("Copy Command") { copy(command) } }
        }
    }

    private func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    private func appDetail(_ app: AppUse) -> String {
        var lines = [app.command ?? "Process \(app.pid)"]
        if app.processCount > 1 {
            lines.append("\(app.processCount) processes added together. \(app.pid) is the \(app.isApp ? "main" : "busiest") one"
                         + (app.isApp ? "." : ", and Quit ends only that one."))
        }
        return (lines + ["CPU and GPU are shares of the whole Mac."]).joined(separator: "\n\n")
    }

    private func appColumns(cpu: String, gpu: String, memory: String, @ViewBuilder name: () -> some View) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 0) {
            name()
            Spacer(minLength: 6)
            Text(cpu).frame(width: 40, alignment: .trailing)
            Text(gpu).frame(width: 38, alignment: .trailing)
            Text(memory).frame(width: 52, alignment: .trailing)
        }
        .lineLimit(1)
    }

    private func fanSpeeds(_ vs: TelemetryViewState) -> String {
        let speeds = [vs.fan0Rpm, vs.fan1Rpm].compactMap { $0 }.map { Int($0.rounded()) }
        if speeds.isEmpty { return Format.missing }
        if speeds.allSatisfy({ $0 == 0 }) { return "off" }
        return speeds.map { $0.formatted() }.joined(separator: " / ") + " rpm"
    }

    private func row(_ color: Color, _ name: String, load: String?, temp: String?, power: String, live: Bool) -> some View {
        HStack(spacing: 0) {
            RoundedRectangle(cornerRadius: 2).fill(color).frame(width: 8, height: 8).padding(.trailing, 6)
            Text(name)
            Spacer(minLength: 8)
            Group {
                /* Memory packs three figures in here, so a long one shrinks before it is cut off. */
                if let load { Text(load).font(.system(size: temp == nil ? 11 : 12)).minimumScaleFactor(0.8) }
                /* Memory has no temperature sensor; its load figures use that column too. */
                if let temp { Text(temp).frame(width: 38, alignment: .trailing) }
            }
            .quiet()
            .opacity(live ? 1 : 0.4)   // only watts are kept in the history
            Text(power).frame(width: 48, alignment: .trailing)
        }
        .lineLimit(1)
        .accessibilityElement(children: .combine)
    }

    /* The minor consumers share one line, with the unit once at its end. */
    private func small(_ color: Color, _ name: String, _ power: String) -> some View {
        HStack(spacing: 4) {
            RoundedRectangle(cornerRadius: 2).fill(color).frame(width: 7, height: 7)
            Text(name).quiet()
            Text(power)
        }
        .lineLimit(1)
        .fixedSize()
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private func controls(_ vs: TelemetryViewState) -> some View {
        if vs.daemonConnected {
            VStack(alignment: .leading, spacing: 7) {
                /* Each control is one line: choices, or once a value of your own is set, its slider. */
                HStack(spacing: 8) {
                    Text("GPU limit").fixedSize()
                    if model.gpuChoice == MonitorModel.customGpuChoice {
                        Slider(value: $model.gpuSliderWatts, in: 5...95) { editing in
                            model.isEditingGpuSlider = editing
                            if !editing { model.commitControls() }
                        }
                        .controlSize(.small)
                        .accessibilityLabel("GPU limit in watts")
                        sliderValue("\(Int(model.gpuSliderWatts.rounded())) W", width: 34)
                        Button("Auto") { model.chooseGpu("auto") }
                            .controlSize(.small)
                            .help("Remove the limit.")
                    } else {
                        Picker("GPU limit", selection: Binding(get: { model.gpuChoice }, set: { model.chooseGpu($0) })) {
                            ForEach(kPresets) { p in Text(p.gpuWatts.map { "\($0)" } ?? p.title).tag(p.id) }
                            Text("Custom").tag(MonitorModel.customGpuChoice)
                        }
                        .pickerStyle(.segmented)
                        .controlSize(.small)
                        .labelsHidden()
                        .frame(width: 204)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                        .help("Average GPU power in watts.")
                    }
                }
                .lineLimit(1)
                .frame(height: 20)   // the same height either way, so switching moves nothing
                if let average = vs.gpuOverLimitAverageW {
                    Notice("Limit not holding: the GPU has averaged \(Int(average.rounded())) W for 10 seconds.")
                }

                HStack(spacing: 8) {
                    Text("Fans")
                    if model.fanHoldEnabled && vs.hasValidFanRange {
                        Slider(value: $model.fanSliderRpm, in: vs.fanMinRpm...vs.fanMaxRpm) { editing in
                            model.isEditingFanSlider = editing
                            if !editing {
                                model.fanSliderRpm = Double(model.roundedFanTargetRpm)
                                model.commitControls()
                            }
                        }
                        .controlSize(.small)
                        .accessibilityLabel("Fan speed in rpm")
                        .help("If the chip runs hot and macOS wants more, it takes over.")
                        sliderValue("\(model.roundedFanTargetRpm.formatted()) rpm", width: 60)
                        Button("Auto") { model.chooseFanManual(false) }
                            .controlSize(.small)
                            .help("Give the fans back to macOS.")
                    } else {
                        Spacer(minLength: 0)
                        Picker("Fans", selection: Binding(get: { model.fanHoldEnabled }, set: { model.chooseFanManual($0) })) {
                            Text("Auto").tag(false)
                            Text("Manual").tag(true)
                        }
                        .pickerStyle(.segmented)
                        .controlSize(.small)
                        .labelsHidden()
                        .fixedSize()
                        .disabled(!vs.hasValidFanRange)
                    }
                }
                .frame(height: 20)
                if model.fanHoldEnabled && vs.thermalOverride {
                    Notice(vs.diePeakTempC == nil
                           ? "The temperature sensors aren't responding, so macOS has the fans. Your speed returns when they do."
                           : "The chip is hot, so macOS has the fans. Your speed returns once macOS wants less.")
                }
            }
            .font(.system(size: 12))
        } else if !vs.daemonBusy {
            Button(model.isUnlocking ? "Waiting for Touch ID or password…" : "Unlock fan and GPU controls") {
                model.requestSessionUnlock()
            }
            .controlSize(.regular)
            .frame(maxWidth: .infinity)
            .disabled(model.isUnlocking)
        }
    }

    private func sliderValue(_ text: String, width: CGFloat) -> some View {
        Text(text).monospacedDigit().quiet().fixedSize().frame(width: width, alignment: .trailing)
    }

    private func footer(_ vs: TelemetryViewState) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            if !model.statusNote.isEmpty { Notice(model.statusNote) }
            HStack {
                if vs.daemonConnected && (model.gpuCapEnabled || model.fanHoldEnabled) {
                    Button("Reset to Auto") { model.resetToAuto() }.controlSize(.small)
                }
                if let onOpenWindow {
                    Button("Open in window", action: onOpenWindow)
                        .buttonStyle(.plain)
                        .font(.system(size: 11))
                        .quiet()
                        .help("Keep this open in a window you can move.")
                }
                Spacer()
                Button("Quit Anemokey") { NSApp.terminate(nil) }
                    .buttonStyle(.plain)
                    .font(.system(size: 11))
                    .quiet()
            }
        }
    }
}

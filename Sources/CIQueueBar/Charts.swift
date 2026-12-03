import SwiftUI
import Charts

// MARK: - Hover model

struct HoverRow: Identifiable {
    let id = UUID()
    let color: Color
    let label: String
    let value: String
    var detail: String? = nil
}

enum HoverContent {
    /// Queue chart: queued / running jobs at that moment.
    case queue(Bin, Bucket)
    /// Any series chart: one row per series.
    case rows(title: String, rows: [HoverRow], footer: String?)
}

final class HoverModel: ObservableObject {
    @Published var info: HoverInfo?
}

struct HoverInfo {
    let chart: String
    let date: Date
    let showDay: Bool
    /// Cursor position in the panel's coordinate space.
    let point: CGPoint
    let content: HoverContent
}

let seriesPalette: [Color] = [.blue, .green, .orange, .purple, .pink, .teal, .yellow, .red, .mint, .indigo, .brown, .cyan]

func axisFormat(_ period: Period) -> Date.FormatStyle {
    period.seconds > 86400 ? .dateTime.month(.abbreviated).day() : .dateTime.hour().minute()
}

/// Time axis. Drops a label that sits so close to the right edge it would be cut off.
func timeAxis(_ period: Period, end: Date) -> some AxisContent {
    AxisMarks(values: .automatic(desiredCount: 5)) { value in
        AxisGridLine()
        if let d = value.as(Date.self), end.timeIntervalSince(d) > period.seconds * 0.06 {
            AxisValueLabel(format: axisFormat(period)).font(.s(10))
        }
    }
}

/// Lays items out in `count` columns, filling each column top to bottom.
struct Columns<Item, Content: View>: View {
    let items: [Item]
    let count: Int
    let spacing: CGFloat
    @ViewBuilder let content: (Item) -> Content

    var body: some View {
        let n = max(1, count)
        let perColumn = Int((Double(items.count) / Double(n)).rounded(.up))
        HStack(alignment: .top, spacing: 10 * UIScale) {
            ForEach(0..<n, id: \.self) { c in
                VStack(alignment: .leading, spacing: spacing) {
                    ForEach(Array(items.enumerated()).filter { $0.offset / max(1, perColumn) == c }, id: \.offset) { content($0.element) }
                }
                .frame(maxWidth: .infinity, alignment: .topLeading)
            }
        }
    }
}

/// Transparent layer over a chart's plot that tracks the cursor and publishes a hover card.
struct ChartHoverLayer: View {
    let proxy: ChartProxy
    let chart: String
    let period: Period
    let store: Store
    /// Snap a cursor time to the nearest data time.
    let snap: (Date) -> Date?
    let content: (Date) -> HoverContent?

    var body: some View {
        GeometryReader { geo in
            let origin = geo.frame(in: .named("panel")).origin
            let plotX = proxy.plotFrame.map { geo[$0].origin.x } ?? 0
            let hover = store.hover
            ZStack(alignment: .topLeading) {
                HoverRule(model: hover, chart: chart, proxy: proxy, plotX: plotX)
                Rectangle().fill(Color.clear).contentShape(Rectangle())
                    .onContinuousHover { phase in
                        switch phase {
                        case .active(let p):
                            guard let d: Date = proxy.value(atX: p.x - plotX), let t = snap(d) else { return }
                            let point = CGPoint(x: origin.x + p.x, y: origin.y + p.y)
                            // Same data point: just move the card, don't rebuild its contents.
                            if let cur = hover.info, cur.chart == chart, cur.date == t {
                                if abs(cur.point.x - point.x) + abs(cur.point.y - point.y) >= 2 {
                                    hover.info = HoverInfo(chart: chart, date: t, showDay: cur.showDay, point: point, content: cur.content)
                                }
                                return
                            }
                            guard let c = content(t) else { return }
                            hover.info = HoverInfo(chart: chart, date: t, showDay: period.seconds > 86400, point: point, content: c)
                        case .ended:
                            if hover.info?.chart == chart { hover.info = nil }
                        }
                    }
            }
                .onAppear {
                    // Snapshot mode: pin a hover card.
                    guard let pin = store.pinnedHover, pin.chart == chart, let t = snap(pin.date), let c = content(t),
                          let x = proxy.position(forX: t) else { return }
                    hover.info = HoverInfo(chart: chart, date: t, showDay: period.seconds > 86400,
                                            point: CGPoint(x: origin.x + plotX + x, y: origin.y + 20 * UIScale), content: c)
                }
        }
    }
}

/// Vertical line at the hovered time; the only part of a chart that redraws while the mouse moves.
struct HoverRule: View {
    @ObservedObject var model: HoverModel
    let chart: String
    let proxy: ChartProxy
    let plotX: CGFloat

    var body: some View {
        GeometryReader { geo in
            if let h = model.info, h.chart == chart, let x = proxy.position(forX: h.date),
               let plot = proxy.plotFrame.map({ geo[$0] }) {
                Rectangle().fill(Color.primary.opacity(0.5))
                    .frame(width: 1, height: plot.height)
                    .offset(x: plotX + x, y: plot.minY)
            }
        }
        .allowsHitTesting(false)
    }
}

func nearestDate(_ dates: [Date], _ d: Date) -> Date? {
    dates.min { abs($0.timeIntervalSince(d)) < abs($1.timeIntervalSince(d)) }
}

// MARK: - Hover card

struct HoverCard: View {
    let info: HoverInfo
    private let maxJobs = 12

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            switch info.content {
            case .queue(let bin, let bucket):
                header(bucket.rawValue)
                queue(bin)
            case .rows(let title, let rows, let footer):
                header(title)
                if rows.isEmpty { Text("Nothing").foregroundStyle(.secondary) }
                ForEach(rows) { r in
                    HStack(alignment: .firstTextBaseline, spacing: 4 * UIScale) {
                        Circle().fill(r.color).frame(width: 5 * UIScale, height: 5 * UIScale)
                        VStack(alignment: .leading, spacing: 0) {
                            Text(r.label).fontWeight(.semibold).lineLimit(1).truncationMode(.middle)
                            if let d = r.detail { Text(d).foregroundStyle(.secondary).lineLimit(2).truncationMode(.middle) }
                        }
                        Spacer(minLength: 4)
                        Text(r.value).fontWeight(.semibold).monospacedDigit()
                    }
                }
                if let footer { Text(footer).foregroundStyle(.secondary).padding(.top, 2) }
            }
        }
        .font(.s(10))
        .padding(4 * UIScale)
        .background(RoundedRectangle(cornerRadius: 7).fill(Color(nsColor: .windowBackgroundColor)).shadow(color: .black.opacity(0.5), radius: 8))
        .overlay(RoundedRectangle(cornerRadius: 7).stroke(Color.primary.opacity(0.18)))
    }

    private func header(_ title: String) -> some View {
        HStack {
            Text(info.date.formatted(info.showDay ? .dateTime.month(.abbreviated).day().hour().minute() : .dateTime.hour().minute()))
                .font(.s(11, .bold))
            Spacer()
            Text(title).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private func queue(_ bin: Bin) -> some View {
        if let j = bin.jobs {
            jobs("\(j.q.count) queued", .orange, j.q, limit: maxJobs)
            jobs("\(j.run.count) running", .blue, j.run, limit: max(3, maxJobs - j.q.count))
            if j.q.isEmpty && j.run.isEmpty { Text("Nothing queued or running").foregroundStyle(.secondary) }
        } else {
            Text("\(Int(bin.queued)) queued · \(Int(bin.running)) running").foregroundStyle(.secondary)
            Text("Job details weren't recorded for this time").foregroundStyle(.tertiary)
        }
    }

    @ViewBuilder private func jobs(_ title: String, _ color: Color, _ refs: [JobRef], limit: Int) -> some View {
        if !refs.isEmpty {
            Text(title).font(.s(10, .semibold)).foregroundStyle(color).padding(.top, 3)
            let shown = Array(refs.prefix(limit))
            // project · branch, then each workflow / job under it
            let groups = Dictionary(grouping: shown) { "\($0.r) · \($0.br ?? "?")" }
            let order = shown.map { "\($0.r) · \($0.br ?? "?")" }.reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
            ForEach(order, id: \.self) { key in
                VStack(alignment: .leading, spacing: 0) {
                    Text(key).fontWeight(.semibold).lineLimit(1).truncationMode(.middle)
                    ForEach(Array((groups[key] ?? []).enumerated()), id: \.offset) { _, r in
                        Text("\(r.w) / \(r.n)").foregroundStyle(.secondary).lineLimit(1).padding(.leading, 8)
                    }
                    if let t = (groups[key] ?? []).compactMap(\.t).first {
                        Text("T3: \(t)").foregroundStyle(.purple).lineLimit(1).padding(.leading, 8)
                    }
                }
            }
            if refs.count > shown.count { Text("+\(refs.count - shown.count) more").foregroundStyle(.tertiary) }
        }
    }
}

// MARK: - Queue chart

/// Queued (orange area) and running (blue line) over the chosen period. Hover for the jobs at that moment.
struct HistoryChart: View {
    let bins: [Bin]
    let period: Period
    let bucket: Bucket
    let store: Store

    private var id: String { "queue-\(bucket.key)" }
    private var domain: ClosedRange<Date> { Date().addingTimeInterval(-period.seconds)...Date() }

    var body: some View {
        if bins.isEmpty {
            Text("No history for this period yet").font(.s(10)).foregroundStyle(.tertiary)
                .frame(maxWidth: .infinity, minHeight: 30)
        } else {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 10) {
                    legend(.orange, "queued", peak: bins.map(\.queued).max() ?? 0)
                    legend(.blue, "running", peak: bins.map(\.running).max() ?? 0)
                    Spacer()
                    Text("hover for jobs").foregroundStyle(.tertiary)
                }
                Chart {
                    ForEach(bins) { b in
                        AreaMark(x: .value("Time", b.date), y: .value("Queued", b.queued))
                            .foregroundStyle(Color.orange.opacity(0.45))
                            .interpolationMethod(.stepCenter)
                        LineMark(x: .value("Time", b.date), y: .value("Jobs", b.running), series: .value("s", "running"))
                            .foregroundStyle(Color.blue)
                            .interpolationMethod(.stepCenter)
                            .lineStyle(StrokeStyle(lineWidth: 1.5))
                    }
                }
                .chartXScale(domain: domain)
                .chartXAxis { timeAxis(period, end: domain.upperBound) }
                .chartYAxis { AxisMarks(position: .trailing, values: .automatic(desiredCount: 3)) { AxisGridLine(); AxisValueLabel().font(.s(10)) } }
                .chartOverlay { proxy in
                    ChartHoverLayer(proxy: proxy, chart: id, period: period, store: store,
                                    snap: { nearestDate(bins.map(\.date), $0) },
                                    content: { t in bins.first { $0.date == t }.map { .queue($0, bucket) } })
                }
                .frame(height: 70 * UIScale)
            }
            .font(.s(10))
        }
    }

    private func legend(_ c: Color, _ name: String, peak: Double) -> some View {
        HStack(spacing: 3) {
            RoundedRectangle(cornerRadius: 2).fill(c).frame(width: 8 * UIScale, height: 8 * UIScale)
            Text("\(name) · peak \(Int(peak))").foregroundStyle(.secondary)
        }
    }
}

// MARK: - Stacked CPU chart

/// This Mac's cores: no CPU chart goes above it.
let hostCoreCount = Double(ProcessInfo.processInfo.activeProcessorCount)
/// Harrison's laptop (Ryzen 5 7535U): used until the laptop reports its own count.
let laptopCoreCount = 12.0

/// Scales each moment's series down proportionally when their total is over this Mac's cores. The Linux VM
/// measures its own CPU time, which over-reports when the Mac is oversubscribed (its paused vCPUs still look busy),
/// and `ps` reports a decaying average on the Mac side, so a raw total can read above what the Mac has.
func capToHost(_ points: [RunnerCPUPoint], cap: Double = hostCoreCount) -> [RunnerCPUPoint] {
    let totals = Dictionary(grouping: points, by: \.date).mapValues { $0.reduce(0) { $0 + $1.cores } }
    return points.map { p in
        let t = totals[p.date] ?? 0
        guard t > cap else { return p }
        return RunnerCPUPoint(date: p.date, runner: p.runner, label: p.label, cores: p.cores * cap / t, detail: p.detail)
    }
}

/// Stacked CPU cores per series (runner, repo, branch…) over the period. Hover lists each series at that moment.
struct StackedCPUChart: View {
    let id: String
    let title: String
    let points: [RunnerCPUPoint]
    let period: Period
    let store: Store

    /// Cores of the machine the series run on (this Mac by default).
    let cap: Double

    /// "cores", or "%" for a percentage series such as GPU load.
    let unit: String

    init(id: String, title: String, points: [RunnerCPUPoint], period: Period, store: Store, cap: Double = hostCoreCount,
         unit: String = "cores") {
        self.id = id; self.title = title; self.points = capToHost(points, cap: cap); self.period = period; self.store = store
        self.cap = cap; self.unit = unit
    }

    private func fmt(_ v: Double) -> String { unit == "%" ? String(format: "%.0f%%", v) : cores(v) }

    /// 5, 10 or 20… rounded up from the peak, never above the machine's cores.
    private func yMax(_ peak: Double) -> Double {
        let nice = [5.0, 10, 20, 40, 80, 100].first { $0 >= peak * 1.02 } ?? peak
        return min(nice, cap)
    }

    private var labels: [String] { points.map(\.label).reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } } }
    private func color(_ label: String) -> Color {
        label == "other" ? .gray : seriesPalette[(labels.firstIndex(of: label) ?? 0) % seriesPalette.count]
    }

    var body: some View {
        let dates = Array(Set(points.map(\.date))).sorted()
        if dates.count >= 2 {
            let byDate = Dictionary(grouping: points, by: \.date)
            let peak = byDate.values.map { $0.reduce(0) { $0 + $1.cores } }.max() ?? 0
            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    Text("\(title) · peak \(unit == "%" ? "" : "total ")\(fmt(peak))").foregroundStyle(.secondary)
                    Spacer()
                    Text("hover for details").foregroundStyle(.tertiary)
                }
                Chart {
                    ForEach(points) { p in
                        AreaMark(x: .value("Time", p.date), y: .value("Cores", p.cores), stacking: .standard)
                            .foregroundStyle(by: .value("Series", p.label))
                            .interpolationMethod(.monotone)
                    }
                }
                .chartForegroundStyleScale(domain: labels, range: labels.map(color))
                .chartLegend(.hidden)
                .chartXScale(domain: Date().addingTimeInterval(-period.seconds)...Date())
                .chartXAxis { timeAxis(period, end: Date()) }
                .chartYScale(domain: 0...yMax(peak))
                .chartYAxis { AxisMarks(position: .trailing, values: .automatic(desiredCount: 3)) { AxisGridLine(); AxisValueLabel().font(.s(10)) } }
                .chartOverlay { proxy in
                    ChartHoverLayer(proxy: proxy, chart: id, period: period, store: store,
                                    snap: { nearestDate(dates, $0) },
                                    content: { t in
                                        let at = (byDate[t] ?? []).filter { $0.cores >= 0.01 }.sorted { $0.cores > $1.cores }
                                        let total = at.reduce(0) { $0 + $1.cores }
                                        return .rows(title: title,
                                                     rows: at.map { HoverRow(color: color($0.label), label: $0.runner,
                                                                             value: fmt($0.cores), detail: $0.detail) },
                                                     footer: at.isEmpty ? "Nothing recorded" : unit == "%" ? nil : "Total \(cores(total)) cores")
                                    })
                }
                .frame(height: 100 * UIScale)
                FlowLayout(spacing: 4 * UIScale) {
                    ForEach(labels, id: \.self) { l in
                        HStack(spacing: 2 * UIScale) {
                            Circle().fill(color(l)).frame(width: 6 * UIScale, height: 6 * UIScale)
                            Text(l).lineLimit(1)
                        }
                    }
                }
            }
            .font(.s(10))
        } else {
            Text("\(title): collecting (one point per minute)").font(.s(10)).foregroundStyle(.tertiary)
        }
    }
}

// MARK: - CPU section

/// What's using CPU: live jobs ranked by cores, plus history and a ranking by repo / branch / workflow / job.
struct CPUSection: View {
    @ObservedObject var store: Store

    var body: some View {
        let running = store.snapshot.jobs.filter(\.isRunning)
            .compactMap { j -> (Job, Double)? in j.runnerName.flatMap { store.cpu[$0] }.map { (j, $0) } }
            .sorted { $0.1 > $1.1 }
        let total = store.cpu.values.reduce(0, +)
        let maxNow = max(running.first?.1 ?? 1, 0.1)
        let byGroup = store.history.cpuByGroup(store.cpuGroup, period: store.period)
        let maxCH = max(byGroup.ranking.first?.coreHours ?? 1, 0.001)

        VStack(alignment: .leading, spacing: 4 * UIScale) {
            HStack(alignment: .firstTextBaseline) {
                Label("CPU", systemImage: "cpu").font(.s(13, .bold))
                Text("by").foregroundStyle(.secondary)
                Segmented(value: $store.cpuGroup)
                Spacer()
                Text("now \(cores(total)) cores on self-hosted runners").font(.s(11).monospacedDigit()).foregroundStyle(.green)
            }
            .font(.s(11))

            Text("Right now").font(.s(11, .semibold)).foregroundStyle(.secondary)
            if running.isEmpty {
                Text("No running jobs on self-hosted runners").font(.s(11)).foregroundStyle(.tertiary)
            }
            // Wide panel: jobs in columns so the CPU card doesn't leave the right side empty.
            Columns(items: Array(running.prefix(6)), count: running.count > 1 ? store.columns : 1, spacing: 4 * UIScale) { item in
                let (j, c) = item
                HStack(spacing: 5 * UIScale) {
                    bar(c / maxNow, .green).frame(width: 60 * UIScale)
                    Text(cores(c)).font(.s(12, .bold).monospacedDigit()).foregroundStyle(.green).frame(width: 28 * UIScale, alignment: .trailing)
                    VStack(alignment: .leading, spacing: 0) {
                        HStack(spacing: 3 * UIScale) {
                            Text("\(j.repoShort) · \(j.branch ?? "?")").font(.s(11, .semibold)).lineLimit(1)
                            PriorityBadge(priority: store.priorities.effective(j))
                        }
                        Text("\(j.workflow) / \(j.name) · \(j.runnerName ?? "")").font(.s(10)).foregroundStyle(.secondary).lineLimit(1)
                        if let t = j.t3 { T3Button(link: t) }
                    }
                    Spacer()
                }
                .contentShape(Rectangle())
                .onTapGesture { debugLog("tap: hover job \(j.url?.absoluteString ?? "-")"); if let u = j.url { NSWorkspace.shared.open(u) } }
                .priorityMenu(j, store)
            }

            StackedCPUChart(id: "cpu-group", title: "CPU cores by \(store.cpuGroup.rawValue.lowercased())",
                            points: byGroup.points, period: store.period, store: store)

            if !byGroup.ranking.isEmpty {
                Text("Top \(store.cpuGroup.plural), \(store.period.rawValue) (core-hours)")
                    .font(.s(11, .semibold)).foregroundStyle(.secondary).padding(.top, 2)
                Columns(items: byGroup.ranking, count: byGroup.ranking.count > 1 ? store.columns : 1, spacing: 4 * UIScale) { g in
                    HStack(spacing: 5 * UIScale) {
                        bar(g.coreHours / maxCH, .orange).frame(width: 60 * UIScale)
                        Text(String(format: g.coreHours < 10 ? "%.2f" : "%.0f", g.coreHours))
                            .font(.s(11, .bold).monospacedDigit()).frame(width: 34 * UIScale, alignment: .trailing)
                        Text(g.name).font(.s(11)).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Text("peak \(cores(g.peak))").font(.s(10).monospacedDigit()).foregroundStyle(.secondary)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(5 * UIScale)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.04)))
    }

    private func bar(_ fraction: Double, _ color: Color) -> some View {
        GeometryReader { g in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.1))
                Capsule().fill(color).frame(width: max(2, g.size.width * min(1, fraction)))
            }
        }
        .frame(height: 5 * UIScale)
    }
}

// MARK: - Harrison's laptop

/// "offline" / "3.2 of 12 cores" in the laptop section's header.
struct LaptopStatusText: View {
    @ObservedObject var store: Store

    var body: some View {
        if let l = store.laptop {
            Text("laptop \(cores(l.busy)) of \(Int(l.cpus)) cores · \(Int((100 * l.busy / l.cpus).rounded()))%")
                .font(.s(11).monospacedDigit()).foregroundStyle(.teal)
        } else {
            Text("laptop offline" + (store.laptopSeen.map { " · last seen \($0.formatted(.dateTime.month(.abbreviated).day().hour().minute()))" } ?? ""))
                .font(.s(11)).foregroundStyle(.secondary)
        }
    }
}

/// Whole-laptop CPU over the period: CI jobs (runner services) stacked under everything else Harrison does.
struct LaptopChart: View {
    let runners: [String]
    let store: Store

    var body: some View {
        let points = store.history.laptopCPU(runners: runners, period: store.period)
        if points.isEmpty {
            Text("Laptop CPU: no readings yet (the laptop is read over ssh while it is on)")
                .font(.s(10)).foregroundStyle(.tertiary)
        } else {
            StackedCPUChart(id: "cpu-laptop", title: "Laptop CPU cores, CI vs other use", points: points, period: store.period,
                            store: store, cap: store.laptop?.cpus ?? laptopCoreCount)
        }
    }
}

/// Harrison's laptop's memory, laid out like iStat Menus' memory panel: pressure and memory rings, the breakdown,
/// and swap.
struct LaptopMemoryView: View {
    let memory: LaptopMemory

    private var parts: [(label: String, bytes: Double, color: Color)] {
        [("Apps", memory.apps, .orange), ("Kernel", memory.kernel, .blue), ("Shared", memory.shared, .pink)]
    }

    var body: some View {
        let m = memory
        HStack(alignment: .top, spacing: 14 * UIScale) {
            HStack(spacing: 10 * UIScale) {
                Ring(fraction: min(1, m.pressure / 100), segments: [(min(1, m.pressure / 100), m.pressure >= 10 ? .red : .orange)],
                     value: String(format: "%.0f%%", m.pressure), label: "PRESSURE")
                Ring(fraction: m.usedFraction, segments: parts.map { ($0.bytes / max(1, m.total), $0.color) },
                     value: String(format: "%.0f%%", 100 * m.usedFraction), label: "MEMORY")
            }
            VStack(alignment: .leading, spacing: 3) {
                ForEach(Array((parts + [("Cache", m.cache, Color.gray), ("Free", m.free, Color.secondary.opacity(0.4))]).enumerated()), id: \.offset) { _, p in
                    row(dot: p.color, p.label, p.bytes)
                }
                Text("SWAP \(gb(m.swapUsed)) of \(gb(m.swapTotal))").font(.s(10).monospacedDigit()).foregroundStyle(.orange).padding(.top, 4)
                GeometryReader { g in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.primary.opacity(0.1))
                        Capsule().fill(Color.orange).frame(width: g.size.width * (m.swapTotal > 0 ? min(1, m.swapUsed / m.swapTotal) : 0))
                    }
                }
                .frame(height: 5 * UIScale)
            }
            .frame(minWidth: 120 * UIScale)
        }
        .padding(.vertical, 4)
    }

    private func row(dot: Color?, _ label: String, _ bytes: Double) -> some View {
        HStack(spacing: 5) {
            if let dot { Circle().fill(dot).frame(width: 7, height: 7) }
            Text(label).font(.s(11)).lineLimit(1)
            Spacer(minLength: 8)
            Text(gb(bytes)).font(.s(11).monospacedDigit()).foregroundStyle(.secondary)
        }
    }

    private func gb(_ bytes: Double) -> String {
        bytes >= 1e9 ? String(format: "%.1f GB", bytes / 1e9) : String(format: "%.0f MB", bytes / 1e6)
    }
}

/// A ring like iStat's: coloured segments around a dark track, the value and a label in the middle.
private struct Ring: View {
    let fraction: Double
    let segments: [(Double, Color)]
    let value: String
    let label: String

    var body: some View {
        let size = 64 * UIScale
        ZStack {
            Circle().stroke(Color.primary.opacity(0.12), lineWidth: 6 * UIScale)
            ForEach(Array(starts.enumerated()), id: \.offset) { i, start in
                Circle()
                    .trim(from: start, to: min(1, start + segments[i].0))
                    .stroke(segments[i].1, style: StrokeStyle(lineWidth: 6 * UIScale, lineCap: .butt))
                    .rotationEffect(.degrees(-90))
            }
            VStack(spacing: 0) {
                Text(value).font(.s(15, .bold).monospacedDigit())
                Text(label).font(.s(7, .semibold)).foregroundStyle(.secondary)
            }
        }
        .frame(width: size, height: size)
    }

    private var starts: [Double] {
        var at = 0.0
        return segments.map { s in defer { at += s.0 }; return at }
    }
}

/// Fan % = RPM / the fastest the laptop's fan has been seen spinning (its fan level reads 255 even when stopped, so
/// there's no direct %). Starts at 4500 RPM, a guess for this ThinkPad, until the fan has run faster.
func laptopFanMaxRPM() -> Int { max(4500, UserDefaults.standard.integer(forKey: "laptopFanMaxRPM")) }

/// What the rest of the laptop (screen, SSD, Wi-Fi, RAM…) draws besides the CPU+GPU chip, W. Learned while the laptop
/// runs on battery, where the battery's discharge is the whole laptop's draw: a running average of discharge minus
/// the chip's. 4 W, a guess, until then.
func laptopRestWatts() -> Double {
    let v = UserDefaults.standard.double(forKey: "laptopRestWatts")
    return v > 0 ? v : 4
}

@MainActor func learnLaptopRestWatts(_ s: LaptopSensors) {
    guard !s.onAC, s.watts < -1, let chip = s.apuWatts else { return }
    let rest = min(30, max(0.5, -s.watts - chip))
    let old = UserDefaults.standard.double(forKey: "laptopRestWatts")
    UserDefaults.standard.set(old > 0 ? old * 0.9 + rest * 0.1 : rest, forKey: "laptopRestWatts")
    UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: "laptopRestWattsAt")
}

/// The laptop's power draw: measured from the battery while unplugged, else the chip's draw plus the learned rest.
func laptopDrawWatts(_ s: LaptopSensors) -> (watts: Double, measured: Bool)? {
    if !s.onAC, s.watts < 0 { return (-s.watts, true) }
    guard let chip = s.apuWatts else { return nil }
    return (chip + laptopRestWatts(), false)
}

/// Battery, power draw, CPU temperature, fan and GPU of Harrison's laptop, in one line of the panel; hover any of
/// them for the detail.
struct LaptopSensorsRow: View {
    let sensors: LaptopSensors

    var body: some View {
        let s = sensors
        HStack(spacing: 16 * UIScale) {
            item(s.onAC ? "battery.100percent.bolt" : battery(s.battery),
                 "\(s.battery)%", !s.onAC && s.battery < 20 ? .red : .primary, note: s.onAC ? "plugged in" : "on battery")
                .help(batteryHelp(s))
            if let d = laptopDrawWatts(s) {
                item("bolt", String(format: "%@%.0f W", d.measured ? "" : "≈", d.watts), .primary, note: "using")
                    .help(powerHelp(s, d))
            }
            if let t = s.tempC {
                item("thermometer.medium", String(format: "%.0f °C", t), t >= 90 ? .red : t >= 75 ? .orange : .primary, note: "CPU")
                    .help(s.temps.map { String(format: "%@  %.0f °C", $0.name, $0.c) }.joined(separator: "\n"))
            }
            if let rpm = s.fanRPM {
                let max = laptopFanMaxRPM()
                item("fan", String(format: "%.0f%%", min(100, 100 * Double(rpm) / Double(max))), .primary, note: "\(rpm) RPM")
                    .help("Fan \(rpm) RPM, mode \(s.fanLevel ?? "?")\n100% = \(max) RPM, the fastest it has been seen"
                          + (max == 4500 ? " (a guess until the fan runs faster)" : ""))
            }
            if let g = s.gpuBusy {
                item("cpu", String(format: "%.0f%%", g), g >= 80 ? .orange : .primary, note: "GPU").help(gpuHelp(s))
            }
            Spacer(minLength: 0)
        }
    }

    private func item(_ symbol: String, _ value: String, _ color: Color, note: String? = nil) -> some View {
        HStack(spacing: 4) {
            Image(systemName: symbol).foregroundStyle(color)
            Text(value).font(.s(12, .semibold).monospacedDigit()).foregroundStyle(color)
            if let note { Text(note).font(.s(10)).foregroundStyle(.secondary) }
        }
        .contentShape(Rectangle())
    }

    private func batteryHelp(_ s: LaptopSensors) -> String {
        var lines = ["Battery \(s.battery)%, \(s.status.lowercased())"]
        if let now = s.energyNow, let full = s.energyFull { lines.append(String(format: "%.1f of %.1f Wh", now, full)) }
        if let full = s.energyFull, let design = s.energyDesign, design > 0 {
            lines.append(String(format: "Health %.0f%% (holds %.1f Wh, %.1f Wh when new)", 100 * full / design, full, design))
        }
        if let c = s.cycles { lines.append("\(c) charge cycles") }
        if let v = s.volts { lines.append(String(format: "%.2f V", v)) }
        if let l = s.chargeLimit, l < 100 { lines.append("Charges to \(l)%") }
        if s.watts < -0.5, let now = s.energyNow {
            lines.append("About \(hm(now / -s.watts)) left at this rate")
        } else if s.watts > 0.5, let now = s.energyNow, let full = s.energyFull {
            lines.append("About \(hm(max(0, full - now) / s.watts)) to full")
        }
        if s.onAC && s.status == "Not charging" { lines.append("Plugged in and held where it is (ThinkPad waits until it drops a little before charging)") }
        return lines.joined(separator: "\n")
    }

    private func powerHelp(_ s: LaptopSensors, _ d: (watts: Double, measured: Bool)) -> String {
        var lines: [String] = []
        let chip = s.apuWatts
        if d.measured {
            lines.append(String(format: "Laptop using %.1f W, measured from the battery", d.watts))
            if let chip {
                lines.append(String(format: "  CPU + GPU chip  %.1f W", chip))
                lines.append(String(format: "  Rest of the laptop (screen, SSD, Wi-Fi, RAM…)  %.1f W", max(0, d.watts - chip)))
            }
        } else {
            let rest = laptopRestWatts()
            let learned = UserDefaults.standard.double(forKey: "laptopRestWattsAt")
            lines.append(String(format: "Laptop using about %.1f W", d.watts))
            if let chip { lines.append(String(format: "  CPU + GPU chip  %.1f W (measured)", chip)) }
            lines.append(String(format: "  Rest of the laptop (screen, SSD, Wi-Fi, RAM…)  ≈%.1f W ", rest)
                         + (learned > 0 ? "(learned on battery, last \(Date(timeIntervalSince1970: learned).formatted(.dateTime.month(.abbreviated).day().hour().minute())))"
                                        : "(a guess until it has run on battery)"))
            if s.watts > 0.1 { lines.append(String(format: "  Charging the battery  %.1f W", s.watts)) }
            lines.append(String(format: "From the charger ≈%.1f W", d.watts + max(0, s.watts)))
            lines.append("Plugged in, there's no meter for the whole laptop, only for the chip.")
        }
        return lines.joined(separator: "\n")
    }

    private func gpuHelp(_ s: LaptopSensors) -> String {
        var lines = [String(format: "GPU (Radeon 660M, built into the CPU chip) %.0f%% busy", s.gpuBusy ?? 0)]
        if let u = s.vramUsed, let t = s.vramTotal, t > 0 {
            lines.append(String(format: "Video memory %.2f of %.1f GB (taken from RAM)", u / 1e9, t / 1e9))
        }
        if let mhz = s.gpuMHz { lines.append(String(format: "Clock %.0f MHz", mhz)) }
        if let t = s.gpuTemp { lines.append(String(format: "%.0f °C", t)) }
        if let w = s.apuWatts { lines.append(String(format: "Chip (CPU + GPU) drawing %.1f W", w)) }
        return lines.joined(separator: "\n")
    }

    private func hm(_ hours: Double) -> String {
        let m = Int((hours * 60).rounded())
        return m >= 60 ? "\(m / 60) h \(m % 60) min" : "\(m) min"
    }

    private func battery(_ pct: Int) -> String {
        switch pct {
        case ..<13: return "battery.0percent"
        case ..<38: return "battery.25percent"
        case ..<63: return "battery.50percent"
        case ..<88: return "battery.75percent"
        default: return "battery.100percent"
        }
    }
}

/// Harrison's laptop's top 5 programs by CPU (over the last 10 s) and by memory, like iStat's process lists.
struct LaptopProcessesView: View {
    let sensors: LaptopSensors

    var body: some View {
        HStack(alignment: .top, spacing: 20 * UIScale) {
            column("TOP CPU", sensors.topCPU.map { ($0.name, cores($0.cores) + " cores") },
                   empty: "measuring (needs two readings)")
            column("TOP MEMORY", (sensors.memory?.top ?? []).map { ($0.name, gb($0.bytes)) }, empty: "—")
        }
    }

    private func column(_ title: String, _ rows: [(String, String)], empty: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.s(10, .bold)).foregroundStyle(.orange)
            if rows.isEmpty { Text(empty).font(.s(11)).foregroundStyle(.tertiary) }
            ForEach(Array(rows.enumerated()), id: \.offset) { _, r in
                HStack {
                    Text(r.0).font(.s(11)).lineLimit(1)
                    Spacer(minLength: 8)
                    Text(r.1).font(.s(11).monospacedDigit()).foregroundStyle(.secondary)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func gb(_ bytes: Double) -> String {
        bytes >= 1e9 ? String(format: "%.1f GB", bytes / 1e9) : String(format: "%.0f MB", bytes / 1e6)
    }
}

/// Harrison's laptop's GPU load over the period.
struct LaptopGPUChart: View {
    @ObservedObject var store: Store

    var body: some View {
        let points = store.history.laptopGPU(period: store.period)
        if points.isEmpty {
            Text("Laptop GPU load: collecting (one point per minute)").font(.s(10)).foregroundStyle(.tertiary)
        } else {
            StackedCPUChart(id: "gpu-laptop", title: "Laptop GPU load", points: points, period: store.period,
                            store: store, cap: 100, unit: "%")
        }
    }
}

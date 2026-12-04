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
    /// A readout's detail (battery, power, temperature…): a title, then sections of label / value rows.
    case table(title: String, symbol: String, sections: [InfoSection], chart: ReadoutChart? = nil)
}

extension HoverContent {
    var isTable: Bool { if case .table = self { return true } else { return false } }
}

/// A titled group of rows in a `.table` hover card.
struct InfoSection {
    var title: String? = nil
    var rows: [InfoRow]
    /// Small print under the rows.
    var note: String? = nil
}

struct InfoRow {
    let label: String
    let value: String
    var color: Color? = nil
    /// Indented under the row above (a part of it).
    var indent = false
    /// A total: bold, with a rule above.
    var total = false
}

extension View {
    /// Shows a `.table` hover card (in the panel's hover layer) while the pointer is over this view.
    func infoHover(_ id: String, store: Store, _ content: @escaping () -> HoverContent) -> some View {
        overlay(GeometryReader { geo in
            let origin = geo.frame(in: .named("panel")).origin
            Color.clear.contentShape(Rectangle()).onContinuousHover { phase in
                let hover = store.hover
                switch phase {
                case .active(let p):
                    hover.sourceHovered = true
                    // The card stays where it opened, so the pointer can move onto it.
                    if hover.info?.chart == id { return }
                    hover.cardHovered = false
                    hover.info = HoverInfo(chart: id, date: Date(), showDay: false,
                                           point: CGPoint(x: origin.x + p.x, y: origin.y + p.y), content: content())
                case .ended:
                    hover.sourceHovered = false
                    hover.hideSoon(id)
                }
            }
            .onAppear {
                // Snapshot mode (--hover <id> 0): pin this card.
                guard store.pinnedHover?.chart == id else { return }
                store.hover.info = HoverInfo(chart: id, date: Date(), showDay: false,
                                             point: CGPoint(x: origin.x + 10, y: origin.y + geo.size.height), content: content())
            }
        })
    }
}

final class HoverModel: ObservableObject {
    @Published var info: HoverInfo?
    /// Range of the charts in readout cards (battery, power…), chosen with the card's own buttons.
    @Published var readoutPeriod: Period = .h1
    /// The pointer is over the readout that opened the card, or over the card itself. A readout card stays open while
    /// either is true, so the pointer can move onto the card and use its range buttons.
    var sourceHovered = false
    var cardHovered = false

    /// Closes the card `id` shortly after the pointer has left both the readout and the card.
    func hideSoon(_ id: String) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            guard let self, !self.sourceHovered, !self.cardHovered, self.info?.chart == id else { return }
            self.info = nil
        }
    }
}

/// A chart of one laptop reading over time, shown in its readout card.
struct ReadoutChart {
    let color: Color
    /// Top of the y axis; nil scales to the data.
    let cap: Double?
    let format: (Double) -> String
    let series: (Period) -> [(date: Date, value: Double)]
}

struct HoverInfo {
    let chart: String
    let date: Date
    let showDay: Bool
    /// Cursor position in the panel's coordinate space.
    let point: CGPoint
    let content: HoverContent
}

/// Each runner's colour, fixed by its place among its group's runners in name order (1 blue, 2 green, 3 orange…), so
/// the per-runner chart, the runner pills and the jobs on that runner always match.
func runnerColors(_ names: [String]) -> [String: Color] {
    let sorted = names.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    return Dictionary(uniqueKeysWithValues: sorted.enumerated().map { ($1, seriesPalette[$0 % seriesPalette.count]) })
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
    /// For readout cards' range buttons.
    var model: HoverModel? = nil
    private let maxJobs = 12

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            switch info.content {
            case .queue(let bin, let bucket):
                header(bucket.rawValue)
                queue(bin)
            case .table(let title, let symbol, let sections, let chart):
                table(title, symbol, sections)
                if let chart, let model { ReadoutChartView(chart: chart, model: model).padding(.top, 6) }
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

    @ViewBuilder private func table(_ title: String, _ symbol: String, _ sections: [InfoSection]) -> some View {
        HStack(spacing: 5) {
            Image(systemName: symbol).foregroundStyle(.secondary)
            Text(title).font(.s(12, .bold))
        }
        .padding(.bottom, 2)
        ForEach(Array(sections.enumerated()), id: \.offset) { i, sec in
            VStack(alignment: .leading, spacing: 2) {
                if let t = sec.title {
                    Text(t.uppercased()).font(.s(9, .bold)).foregroundStyle(.orange).padding(.top, i == 0 ? 0 : 5)
                } else if i > 0 {
                    Divider().padding(.vertical, 3)
                }
                Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 2) {
                    ForEach(Array(sec.rows.enumerated()), id: \.offset) { _, r in
                        if r.total { Divider().gridCellUnsizedAxes(.horizontal) }
                        GridRow {
                            HStack(spacing: 4) {
                                if let c = r.color { Circle().fill(c).frame(width: 6, height: 6) }
                                Text(r.label).foregroundStyle(r.indent ? .secondary : .primary).lineLimit(1)
                            }
                            .padding(.leading, r.indent ? 10 : 0)
                            Text(r.value).monospacedDigit().fontWeight(r.total ? .bold : .semibold)
                                .gridColumnAlignment(.trailing)
                                .frame(maxWidth: .infinity, alignment: .trailing)
                        }
                    }
                }
                if let n = sec.note {
                    Text(n).font(.s(9)).foregroundStyle(.tertiary).fixedSize(horizontal: false, vertical: true).padding(.top, 2)
                }
            }
        }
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

    /// Fixed colours per series' runner (see runnerColors), so a runner matches its jobs and pill; else by order.
    let runnerColor: [String: Color]

    init(id: String, title: String, points: [RunnerCPUPoint], period: Period, store: Store, cap: Double = hostCoreCount,
         unit: String = "cores", runnerColor: [String: Color] = [:]) {
        self.id = id; self.title = title; self.points = capToHost(points, cap: cap); self.period = period; self.store = store
        self.cap = cap; self.unit = unit; self.runnerColor = runnerColor
    }

    private func fmt(_ v: Double) -> String { unit == "%" ? String(format: "%.0f%%", v) : cores(v) }

    /// 5, 10 or 20… rounded up from the peak, never above the machine's cores.
    private func yMax(_ peak: Double) -> Double {
        let nice = [5.0, 10, 20, 40, 80, 100].first { $0 >= peak * 1.02 } ?? peak
        return min(nice, cap)
    }

    private var labels: [String] { points.map(\.label).reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } } }
    private func color(_ label: String) -> Color {
        if label == "other" || label == "Other use" { return .gray }
        if let r = points.first(where: { $0.label == label })?.runner, let c = runnerColor[r] { return c }
        return seriesPalette[(labels.firstIndex(of: label) ?? 0) % seriesPalette.count]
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
                .onTapGesture { if let u = j.url { NSWorkspace.shared.open(u) } }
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
    let v = RestWatts.value ?? UserDefaults.standard.double(forKey: "laptopRestWatts")
    return v > 0 ? v : 4
}

/// The learned value lives in memory (updated every 10 s on battery) and goes to UserDefaults at most every 10 minutes.
enum RestWatts {
    nonisolated(unsafe) static var value: Double?
    nonisolated(unsafe) static var learnedAt: Double?
    nonisolated(unsafe) static var saved = Date.distantPast
}

func laptopRestWattsLearnedAt() -> Double { RestWatts.learnedAt ?? UserDefaults.standard.double(forKey: "laptopRestWattsAt") }

@MainActor func learnLaptopRestWatts(_ s: LaptopSensors) {
    guard !s.onAC, s.watts < -1, let chip = s.apuWatts else { return }
    let rest = min(30, max(0.5, -s.watts - chip))
    let old = RestWatts.value ?? UserDefaults.standard.double(forKey: "laptopRestWatts")
    RestWatts.value = old > 0 ? old * 0.9 + rest * 0.1 : rest
    RestWatts.learnedAt = Date().timeIntervalSince1970
    if Date().timeIntervalSince(RestWatts.saved) >= 600 { saveLaptopRestWatts() }
}

@MainActor func saveLaptopRestWatts() {
    guard let v = RestWatts.value, let at = RestWatts.learnedAt else { return }
    UserDefaults.standard.set(v, forKey: "laptopRestWatts")
    UserDefaults.standard.set(at, forKey: "laptopRestWattsAt")
    RestWatts.saved = Date()
}

/// The laptop's power draw: measured from the battery while unplugged, else the chip's draw plus the learned rest.
func laptopDrawWatts(_ s: LaptopSensors) -> (watts: Double, measured: Bool)? {
    if !s.onAC, s.watts < 0 { return (-s.watts, true) }
    guard let chip = s.apuWatts else { return nil }
    return (chip + laptopRestWatts(), false)
}

/// Battery, power draw, CPU temperature, fan and GPU of Harrison's laptop, in one line of the panel; hover any of
/// them for a table of detail.
struct LaptopSensorsRow: View {
    let sensors: LaptopSensors
    let store: Store

    var body: some View {
        let s = sensors
        HStack(spacing: 16 * UIScale) {
            item(s.onAC ? "battery.100percent.bolt" : battery(s.battery),
                 "\(s.battery)%", !s.onAC && s.battery < 20 ? .red : .primary, note: s.onAC ? "plugged in" : "on battery")
                .infoHover("laptop-battery", store: store) { batteryCard(s) }
            if let d = laptopDrawWatts(s) {
                item("bolt", String(format: "%@%.0f W", d.measured ? "" : "≈", d.watts), .primary, note: "using")
                    .infoHover("laptop-power", store: store) { powerCard(s, d) }
            }
            if let t = s.tempC {
                item("thermometer.medium", String(format: "%.0f °C", t), tempColor(t) ?? .primary, note: "CPU")
                    .infoHover("laptop-temp", store: store) { tempCard(s) }
            }
            if let rpm = s.fanRPM {
                item("fan", String(format: "%.0f%%", fanPct(rpm)), .primary, note: "\(rpm) RPM")
                    .infoHover("laptop-fan", store: store) { fanCard(s, rpm) }
            }
            if let g = s.gpuBusy {
                item("cpu", String(format: "%.0f%%", g), g >= 80 ? .orange : .primary, note: "GPU")
                    .infoHover("laptop-gpu", store: store) { gpuCard(s) }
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
    }

    private func w(_ v: Double) -> String { String(format: "%.1f W", v) }
    private func tempColor(_ t: Double) -> Color? { t >= 90 ? .red : t >= 75 ? .orange : nil }
    private func fanPct(_ rpm: Int) -> Double { min(100, 100 * Double(rpm) / Double(laptopFanMaxRPM())) }

    private func batteryCard(_ s: LaptopSensors) -> HoverContent {
        var now: [InfoRow] = [InfoRow(label: "Charge", value: "\(s.battery)%", color: !s.onAC && s.battery < 20 ? .red : .green),
                              InfoRow(label: "State", value: s.status + (s.onAC ? ", plugged in" : ""))]
        if let e = s.energyNow, let f = s.energyFull { now.append(InfoRow(label: "Energy", value: String(format: "%.1f of %.1f Wh", e, f))) }
        if s.watts < -0.5, let e = s.energyNow {
            now.append(InfoRow(label: "Time left", value: hm(e / -s.watts)))
        } else if s.watts > 0.5, let e = s.energyNow, let f = s.energyFull {
            now.append(InfoRow(label: "Time to full", value: hm(max(0, f - e) / s.watts)))
        }
        if abs(s.watts) > 0.05 { now.append(InfoRow(label: s.watts > 0 ? "Charging at" : "Draining at", value: w(abs(s.watts)))) }
        var health: [InfoRow] = []
        if let f = s.energyFull, let d = s.energyDesign, d > 0 {
            health.append(InfoRow(label: "Health", value: String(format: "%.0f%%", 100 * f / d)))
            health.append(InfoRow(label: "Holds", value: String(format: "%.1f Wh", f)))
            health.append(InfoRow(label: "When new", value: String(format: "%.1f Wh", d), indent: true))
        }
        if let c = s.cycles { health.append(InfoRow(label: "Charge cycles", value: "\(c)")) }
        if let v = s.volts { health.append(InfoRow(label: "Voltage", value: String(format: "%.2f V", v))) }
        if let l = s.chargeLimit { health.append(InfoRow(label: "Charges to", value: "\(l)%")) }
        let note = s.onAC && s.status == "Not charging"
            ? "Plugged in and holding: the ThinkPad waits until the charge drops a little before topping it up." : nil
        return .table(title: "Battery", symbol: "battery.100percent", sections: [
            InfoSection(title: "Now", rows: now, note: note), InfoSection(title: "Battery health", rows: health)],
                      chart: readout(\.lb, .green, cap: 100) { String(format: "%.0f%%", $0) })
    }

    /// Two views of the same power: what the laptop uses (chip + rest), and where it comes from (wall, battery),
    /// plus whatever the wall sends into the battery on top.
    private func powerCard(_ s: LaptopSensors, _ d: (watts: Double, measured: Bool)) -> HoverContent {
        let approx = d.measured ? "" : "≈"
        var using: [InfoRow] = []
        let chip = s.apuWatts
        if let chip { using.append(InfoRow(label: "CPU + GPU chip", value: w(chip), color: .orange)) }
        let rest = d.measured ? max(0, d.watts - (chip ?? 0)) : laptopRestWatts()
        using.append(InfoRow(label: "Rest of laptop", value: approx + w(rest), color: .blue))
        using.append(InfoRow(label: "Laptop total", value: approx + w(d.watts), total: true))

        // s.watts: + into the battery, − out of it. Plugged in, the wall covers the laptop plus any charging, minus
        // whatever the battery adds when the laptop wants more than the charger gives.
        let fromBattery = max(0, -s.watts), intoBattery = max(0, s.watts)
        let fromWall = s.onAC ? max(0, d.watts - fromBattery) : 0
        var source: [InfoRow] = [
            InfoRow(label: "Wall", value: s.onAC ? approx + w(fromWall) : "unplugged", color: s.onAC ? .green : nil),
            InfoRow(label: "Battery", value: fromBattery > 0.05 ? w(fromBattery) : "0 W", color: fromBattery > 0.05 ? .yellow : nil),
        ]
        if intoBattery > 0.05 {
            source.append(InfoRow(label: "Wall, charging the battery", value: w(intoBattery), color: .green))
            source.append(InfoRow(label: "Wall total", value: approx + w(fromWall + intoBattery), total: true))
        }
        let sourceNote: String = !s.onAC ? "Unplugged: the battery powers everything, and its drain is measured."
            : fromBattery > 0.05 ? "Plugged in but the laptop wants more than the charger gives, so the battery tops it up."
            : intoBattery > 0.05 ? "Plugged in: the wall powers the laptop and charges the battery."
            : "Plugged in: the wall powers the laptop; the battery is full enough and resting."

        let learned = laptopRestWattsLearnedAt()
        let usingNote = "Rest of laptop: screen, SSD, Wi-Fi, RAM and the rest of the board. "
            + (d.measured ? "Measured from the battery, which powers the whole laptop while it's unplugged."
               : "Plugged in, only the chip has a power meter, so the rest is "
                 + (learned > 0 ? "learned from the battery while it's unplugged (last \(Date(timeIntervalSince1970: learned).formatted(.dateTime.month(.abbreviated).day().hour().minute())))."
                                : "a 4 W guess until it has run on battery."))
        return .table(title: "Power", symbol: "bolt", sections: [
            InfoSection(title: "Laptop is using", rows: using, note: usingNote),
            InfoSection(title: "Coming from", rows: source, note: sourceNote)],
                      chart: readout(\.lw, .yellow, cap: nil) { String(format: "%.0f W", $0) })
    }

    private func tempCard(_ s: LaptopSensors) -> HoverContent {
        let rows = s.temps.map { InfoRow(label: $0.name, value: String(format: "%.0f °C", $0.c), color: tempColor($0.c)) }
        return .table(title: "Temperatures", symbol: "thermometer.medium", sections: [
            InfoSection(rows: rows, note: "CPU (Tctl) is the chip's own sensor; orange from 75 °C, red from 90 °C.")],
                      chart: readout(\.lt, .orange, cap: 100) { String(format: "%.0f °C", $0) })
    }

    private func fanCard(_ s: LaptopSensors, _ rpm: Int) -> HoverContent {
        let max = laptopFanMaxRPM()
        return .table(title: "Fan", symbol: "fan", sections: [InfoSection(rows: [
            InfoRow(label: "Speed", value: "\(rpm) RPM"),
            InfoRow(label: "Of fastest seen", value: String(format: "%.0f%%", fanPct(rpm))),
            InfoRow(label: "Fastest seen", value: "\(max) RPM", indent: true),
            InfoRow(label: "Mode", value: s.fanLevel ?? "?"),
        ], note: max == 4500 ? "4500 RPM is a guess until the fan has run faster." : nil)],
                      chart: readout(\.lf, .teal, cap: 100) { String(format: "%.0f%%", $0) })
    }

    private func gpuCard(_ s: LaptopSensors) -> HoverContent {
        var rows = [InfoRow(label: "Load", value: String(format: "%.0f%%", s.gpuBusy ?? 0))]
        if let u = s.vramUsed, let t = s.vramTotal, t > 0 {
            rows.append(InfoRow(label: "Video memory", value: String(format: "%.2f of %.1f GB", u / 1e9, t / 1e9)))
        }
        if let m = s.gpuMHz { rows.append(InfoRow(label: "Clock", value: String(format: "%.0f MHz", m))) }
        if let t = s.gpuTemp { rows.append(InfoRow(label: "Temperature", value: String(format: "%.0f °C", t), color: tempColor(t))) }
        if let a = s.apuWatts { rows.append(InfoRow(label: "Chip power (CPU + GPU)", value: w(a))) }
        return .table(title: "GPU · Radeon 660M", symbol: "cpu", sections: [
            InfoSection(rows: rows, note: "Built into the CPU chip; its video memory is taken from RAM.")],
                      chart: readout(\.g, .purple, cap: 100) { String(format: "%.0f%%", $0) })
    }

    /// The history chart for one reading (recorded with each history sample).
    private func readout(_ key: KeyPath<Sample, Double?>, _ color: Color, cap: Double?,
                         format: @escaping (Double) -> String) -> ReadoutChart {
        let history = store.history
        return ReadoutChart(color: color, cap: cap, format: format) { history.laptopSeries(key, period: $0) }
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

/// Harrison's laptop's top programs by CPU (last 10 s, % of the whole laptop, so they add up to its total) and by
/// memory, like iStat's process lists. Processes with the same name are summed (×N).
struct LaptopProcessesView: View {
    let sensors: LaptopSensors
    let cpus: Double

    var body: some View {
        ProcessesView(topCPU: sensors.topCPU, topMem: sensors.memory?.top ?? [], cpus: cpus)
    }
}

/// Top programs by CPU (% of the whole machine) and by memory, two columns like iStat Menus.
struct ProcessesView: View {
    let topCPU: [(name: String, cores: Double, count: Int)]
    let topMem: [(name: String, bytes: Double, count: Int)]
    let cpus: Double

    var body: some View {
        HStack(alignment: .top, spacing: 20 * UIScale) {
            column("TOP CPU", topCPU.map { ($0.name, $0.count, String(format: "%.1f%%", 100 * $0.cores / max(1, cpus))) },
                   empty: "measuring (needs two readings)")
            column("TOP MEMORY", topMem.map { ($0.name, $0.count, gb($0.bytes)) }, empty: "—")
        }
    }

    private func column(_ title: String, _ rows: [(String, Int, String)], empty: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.s(10, .bold)).foregroundStyle(.orange)
            if rows.isEmpty { Text(empty).font(.s(11)).foregroundStyle(.tertiary) }
            ForEach(Array(rows.enumerated()), id: \.offset) { _, r in
                HStack(spacing: 4) {
                    Text(r.0).font(.s(11)).lineLimit(1)
                    if r.1 > 1 { Text("×\(r.1)").font(.s(10).monospacedDigit()).foregroundStyle(.tertiary) }
                    Spacer(minLength: 8)
                    Text(r.2).font(.s(11).monospacedDigit()).foregroundStyle(.secondary)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func gb(_ bytes: Double) -> String {
        bytes >= 1e9 ? String(format: "%.1f GB", bytes / 1e9) : String(format: "%.0f MB", bytes / 1e6)
    }
}


/// A readout card's chart: range buttons, then the reading over that range with low / average / peak.
struct ReadoutChartView: View {
    let chart: ReadoutChart
    @ObservedObject var model: HoverModel

    var body: some View {
        let period = model.readoutPeriod
        let points = chart.series(period)
        let values = points.map(\.value)
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 2) {
                Text("HISTORY").font(.s(9, .bold)).foregroundStyle(.orange)
                Spacer()
                ForEach(Period.allCases) { p in
                    let on = p == period
                    Button { model.readoutPeriod = p } label: {
                        Text(p.rawValue).font(.s(9, on ? .bold : .regular))
                            .padding(.horizontal, 4).padding(.vertical, 1)
                            .background(RoundedRectangle(cornerRadius: 3).fill(on ? Color.accentColor.opacity(0.85) : .clear))
                            .foregroundStyle(on ? Color.white : Color.secondary)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .focusable(false)
                }
            }
            if points.count < 2 {
                Text("Collecting (one point per minute; recorded since Dec 3)").font(.s(9)).foregroundStyle(.tertiary)
                    .frame(maxWidth: .infinity, minHeight: 60)
            } else {
                let top = chart.cap ?? max(1, (values.max() ?? 1) * 1.15)
                Chart(points, id: \.date) { p in
                    AreaMark(x: .value("Time", p.date), y: .value("Value", p.value))
                        .foregroundStyle(chart.color.opacity(0.35).gradient)
                        .interpolationMethod(.monotone)
                    LineMark(x: .value("Time", p.date), y: .value("Value", p.value))
                        .foregroundStyle(chart.color)
                        .interpolationMethod(.monotone)
                }
                .chartYScale(domain: 0...top)
                .chartXScale(domain: Date().addingTimeInterval(-period.seconds)...Date())
                .chartXAxis { timeAxis(period, end: Date()) }
                .chartYAxis {
                    AxisMarks(position: .trailing, values: .automatic(desiredCount: 3)) { v in
                        AxisGridLine()
                        AxisValueLabel { if let d = v.as(Double.self) { Text(chart.format(d)).font(.s(9)) } }
                    }
                }
                .frame(height: 80 * UIScale)
                HStack(spacing: 10) {
                    stat("Low", values.min() ?? 0)
                    stat("Avg", values.reduce(0, +) / Double(values.count))
                    stat("Peak", values.max() ?? 0)
                }
            }
        }
    }

    private func stat(_ label: String, _ v: Double) -> some View {
        HStack(spacing: 3) {
            Text(label).foregroundStyle(.secondary)
            Text(chart.format(v)).monospacedDigit().fontWeight(.semibold)
        }
        .font(.s(9))
    }
}

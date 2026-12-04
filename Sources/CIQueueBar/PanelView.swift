import SwiftUI
import Charts

final class Store: ObservableObject {
    @Published var snapshot = Snapshot()
    @Published var error: String?
    @Published var updated: Date?
    @Published var refreshing = false
    /// Runner name -> CPU cores in use.
    @Published var cpu: [String: Double] = [:]
    /// Harrison's laptop right now: cores busy of its total; nil when unreachable (off, asleep) or not yet measured.
    @Published var laptop: (busy: Double, cpus: Double)?
    /// This Mac as a whole (every process): cores busy and the top programs; nil until two readings exist.
    @Published var mac: MacUsage?
    /// Harrison's laptop's battery, charge rate, CPU temperature and fan; nil when unreachable.
    @Published var laptopSensors: LaptopSensors?
    /// When the laptop last answered.
    @Published var laptopSeen: Date?
    /// Bumped whenever history changes so charts redraw.
    @Published var historyVersion = 0
    @Published var maxHeight: CGFloat = 900
    /// Section columns (2 when the screen is wide enough; config "columns" overrides).
    @Published var columns = 2
    /// Hover card shown over the whole panel. Its own object, so a mouse move redraws only the card and hover lines.
    let hover = HoverModel()
    /// Snapshot mode only: show the hover card for this chart id at this time.
    var pinnedHover: (chart: String, date: Date)?
    @Published var cpuGroup: CPUGroup = CPUGroup(rawValue: UserDefaults.standard.string(forKey: "cpuGroup") ?? "") ?? .repo {
        didSet { if persist { UserDefaults.standard.set(cpuGroup.rawValue, forKey: "cpuGroup") } }
    }
    @Published var period: Period = Period(rawValue: UserDefaults.standard.string(forKey: "period") ?? "") ?? .h6 {
        didSet { if persist { UserDefaults.standard.set(period.rawValue, forKey: "period") } }
    }
    let history = HistoryStore()
    /// Successful job durations, for the running jobs' progress estimates.
    let durations = Durations()

    /// Fraction of the machine's cores busy right now: the laptop's whole CPU, or this Mac's CI runners (its own and the
    /// Linux VM's) for the Mac and VM, the same measure the stored runs use.
    func loadNow(_ bucket: Bucket) -> Double? {
        switch bucket {
        case .harrison: return laptop.map { $0.busy / max(1, $0.cpus) }
        case .mac, .linux:
            return cpu.filter { !Bucket.isHarrison(name: $0.key) }.values.reduce(0, +) / hostCoreCount
        default: return nil
        }
    }

    func estimate(_ job: Job) -> Estimate? {
        let bucket = Bucket.classify(job.labels, runners: snapshot.runners, runnerName: job.runnerName)
        return durations.estimate(key: jobKey(repo: job.repo, workflow: job.workflow, name: job.name),
                                  bucket: bucket.key, loadNow: loadNow(bucket))
    }
    /// Snapshot mode turns this off so its settings don't change the app's.
    var persist = true
    /// CPU priorities chosen by right-clicking a job.
    @Published var priorities = Priorities.load()
    /// Called after a priority change so it applies right away instead of at the next sample.
    var onPriorityChange: () -> Void = {}

    func setPriority(job: Job, _ p: Priority) {
        priorities.set(job: job, p)
        if persist { priorities.save() }
        debugLog("priority: job \(job.id) \(job.repoShort)/\(job.name) -> \(p.label)")
        onPriorityChange()
    }

    func setPriority(repo: String, _ p: Priority) {
        priorities.set(repo: repo, p)
        if persist { priorities.save() }
        debugLog("priority: repo \(repo) -> \(p.label)")
        onPriorityChange()
    }

    func cpu(for runners: [Runner]) -> Double {
        runners.reduce(0) { $0 + (cpu[$1.name] ?? 0) }
    }
}

private struct CardHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

private struct HeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

/// Text and layout scale (config "textScale", default 1.5).
var UIScale: CGFloat = 1.5

extension Font {
    /// System font scaled by UIScale.
    static func s(_ size: CGFloat, _ weight: Font.Weight = .regular) -> Font { .system(size: size * UIScale, weight: weight) }
}

func cores(_ c: Double) -> String { c < 10 ? String(format: "%.1f", c) : String(format: "%.0f", c) }

struct PanelView: View {
    @ObservedObject var store: Store
    var scrolls = true
    var onRefresh: () -> Void = {}
    var onConfig: () -> Void = {}
    var onQuit: () -> Void = {}
    @State private var contentHeight: CGFloat = 200

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if scrolls {
                // Grow to fit; only scroll when taller than the screen allows.
                ScrollView {
                    content.background(GeometryReader { Color.clear.preference(key: HeightKey.self, value: $0.size.height) })
                }
                .frame(height: min(contentHeight, store.maxHeight))
                .onPreferenceChange(HeightKey.self) { contentHeight = $0 }
            } else {
                content
            }
            Divider()
            footer
        }
        .frame(width: columnWidth * CGFloat(store.columns) + 7 * UIScale * CGFloat(store.columns - 1) + 14 * UIScale)
        .coordinateSpace(name: "panel")
        .overlay(alignment: .topLeading) { HoverOverlay(model: store.hover) }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Text("CI Queue").font(.s(14, .bold))
            Segmented(value: $store.period)
            Spacer()
            ForEach(visibleGroups) { g in
                HStack(spacing: 4) {
                    Image(systemName: g.bucket.symbol)
                    Text("\(g.queued.count)").foregroundStyle(g.queued.isEmpty ? Color.secondary : Color.orange)
                    Text("/")
                        .foregroundStyle(.tertiary)
                    Text("\(g.running.count)").foregroundStyle(g.running.isEmpty ? Color.secondary : Color.blue)
                }
                .font(.s(11, .semibold).monospacedDigit())
                .help("\(g.bucket.rawValue): queued / running")
            }
        }
        .padding(.horizontal, 7 * UIScale).padding(.vertical, 5 * UIScale)
    }

    @ViewBuilder private var content: some View {
        VStack(alignment: .leading, spacing: 7 * UIScale) {
            if let e = store.error {
                Label(e, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange).font(.s(12))
            }
            if store.updated == nil {
                HStack { ProgressView().controlSize(.small); Text("Loading…").foregroundStyle(.secondary) }
            } else if visibleGroups.isEmpty {
                Text("No queued or running jobs").foregroundStyle(.secondary)
            }
            // CPU spans the full width; the runner types sit side by side below it.
            if !store.snapshot.runners.isEmpty { CPUSection(store: store) }
            // Two columns: Bryan's Mac (its own runners and the Linux VM) on the left, Harrison's laptop and any cloud
            // runners on the right. One column: everything in order.
            if store.columns >= 2 {
                HStack(alignment: .top, spacing: 7 * UIScale) {
                    VStack(spacing: 7 * UIScale) {
                        MacSection(store: store)
                        sections(visibleGroups.filter { $0.bucket == .mac || $0.bucket == .linux })
                    }
                    .frame(maxWidth: .infinity, alignment: .top)
                    sections(visibleGroups.filter { $0.bucket != .mac && $0.bucket != .linux })
                }
            } else {
                MacSection(store: store)
                sections(visibleGroups)
            }
        }
        .padding(7 * UIScale)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func sections(_ groups: [BucketGroup]) -> some View {
        VStack(spacing: 7 * UIScale) {
            ForEach(groups) { g in
                BucketSection(group: g, store: store, bins: store.history.bins(bucket: g.bucket, period: store.period))
            }
        }
        .frame(maxWidth: .infinity, alignment: .top)
    }

    private func iconButton(_ symbol: String, _ help: String, _ action: @escaping () -> Void) -> some View {
        Image(systemName: symbol)
            .font(.s(12))
            .contentShape(Rectangle())
            .onTapGesture(perform: action)
            .help(help)
    }

    /// Live groups plus any runner type that had jobs during the chosen period.
    private var visibleGroups: [BucketGroup] {
        let live = store.snapshot.groups
        return Bucket.allCases.compactMap { b in
            if let g = live.first(where: { $0.bucket == b }) { return g }
            let busy = store.history.bins(bucket: b, period: store.period).contains { $0.queued > 0 || $0.running > 0 }
            return busy ? BucketGroup(bucket: b, queued: [], running: [], runners: []) : nil
        }
    }

    private var footer: some View {
        HStack(spacing: 12) {
            if let u = store.updated {
                Text("Updated \(u.formatted(date: .omitted, time: .standard))")
            }
            Text("\(store.snapshot.repoCount) repos")
            if let r = store.snapshot.rateRemaining, let l = store.snapshot.rateLimit {
                Text("API \(r)/\(l)")
            }
            Spacer()
            if store.refreshing { ProgressView().controlSize(.mini) }
            iconButton("arrow.clockwise", "Refresh now", onRefresh)
            iconButton("gearshape", "Open config folder", onConfig)
            iconButton("power", "Quit", onQuit)
        }
        .font(.s(11)).foregroundStyle(.secondary)
        .padding(.horizontal, 7 * UIScale).padding(.vertical, 4 * UIScale)
    }
}

struct BucketSection: View {
    let group: BucketGroup
    @ObservedObject var store: Store
    let bins: [Bin]

    var body: some View {
        let groupCPU = store.cpu(for: group.runners)
        let colors = runnerColors(group.runners.map(\.name))
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Label(group.bucket.rawValue, systemImage: group.bucket.symbol).font(.s(13, .bold))
                Spacer()
                if group.bucket == .harrison { LaptopStatusText(store: store) }
                if !group.runners.isEmpty && groupCPU > 0.05 {
                    Text("CPU \(cores(groupCPU)) cores").font(.s(11).monospacedDigit()).foregroundStyle(.green)
                }
                Text("\(group.queued.count) queued · \(group.running.count) running")
                    .font(.s(11).monospacedDigit()).foregroundStyle(.secondary)
                if let w = group.longestWait {
                    Text("oldest wait \(shortDuration(w))")
                        .font(.s(11).monospacedDigit())
                        .foregroundStyle(w > 600 ? .red : .orange)
                }
            }
            HistoryChart(bins: bins, period: store.period, bucket: group.bucket, store: store)
            if group.bucket == .harrison, let s = store.laptopSensors {
                LaptopSensorsRow(sensors: s, store: store)
                if let m = s.memory { LaptopMemoryView(memory: m) }
                LaptopProcessesView(sensors: s, cpus: store.laptop?.cpus ?? laptopCoreCount)
            }
            if !group.runners.isEmpty {
                let names = group.runners.map(\.name)
                if group.bucket == .harrison {
                    // One chart for the laptop: each runner's cores, with everything else Harrison runs stacked on top
                    // (whole-laptop CPU minus the runners).
                    let whole = store.history.laptopCPU(runners: names, period: store.period)
                    let skip = laptopDropouts(whole, online: store.laptop != nil)
                    let other = whole.filter { $0.label == "Other use" && !skip.contains($0.date) }
                    StackedCPUChart(id: "cpu-\(group.bucket.key)", title: "Laptop CPU cores, per runner and other use",
                                    points: store.history.runnerCPU(runners: names, period: store.period)
                                        .filter { !skip.contains($0.date) } + other,
                                    period: store.period, store: store, cap: store.laptop?.cpus ?? laptopCoreCount,
                                    runnerColor: colors)
                } else {
                    StackedCPUChart(id: "cpu-\(group.bucket.key)", title: "CPU cores per runner",
                                    points: store.history.runnerCPU(runners: names, period: store.period),
                                    period: store.period, store: store, cap: hostCoreCount, runnerColor: colors)
                }
            }
            if !group.runners.isEmpty { RunnerStrip(runners: group.runners, cpu: store.cpu, colors: colors) }
            ForEach(group.queued) { JobRow(job: $0, cpu: nil, store: store) }
            ForEach(group.running) {
                JobRow(job: $0, cpu: $0.runnerName.flatMap { store.cpu[$0] }, store: store,
                       runnerColor: $0.runnerName.flatMap { colors[$0] })
            }
            if group.queued.isEmpty && group.running.isEmpty {
                Text("Idle").font(.s(11)).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(5 * UIScale)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.04)))
    }
}

struct RunnerStrip: View {
    let runners: [Runner]
    let cpu: [String: Double]
    /// Each runner's chart colour (runnerColors).
    var colors: [String: Color] = [:]

    var body: some View {
        let online = runners.filter(\.online)
        let busy = online.filter(\.busy)
        VStack(alignment: .leading, spacing: 4) {
            Text("Runners: \(busy.count) busy · \(online.count - busy.count) idle · \(runners.count - online.count) offline")
                .font(.s(11)).foregroundStyle(.secondary)
            FlowLayout(spacing: 4) {
                ForEach(runners) { r in
                    HStack(spacing: 3) {
                        // The runner's chart colour: filled while busy, a ring while idle, grey when offline.
                        let c = colors[r.name] ?? .blue
                        Group {
                            if !r.online { Circle().fill(Color.gray) }
                            else if r.busy { Circle().fill(c) }
                            else { Circle().strokeBorder(c, lineWidth: 1.5) }
                        }
                        .frame(width: 7 * UIScale, height: 7 * UIScale)
                        Text(r.name).font(.s(10).monospaced())
                        if let c = cpu[r.name], c >= 0.05 {
                            Text(cores(c)).font(.s(10, .semibold).monospacedDigit()).foregroundStyle(.green)
                        }
                    }
                    .padding(.horizontal, 5).padding(.vertical, 2)
                    .background(Capsule().fill(Color.primary.opacity(0.06)))
                }
            }
        }
    }
}

struct JobRow: View {
    let job: Job
    let cpu: Double?
    @ObservedObject var store: Store
    /// The chart colour of the runner it's on (running jobs), so a job matches its runner's band in the chart.
    var runnerColor: Color? = nil

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
                Image(systemName: job.isRunning ? "play.circle.fill" : "hourglass.circle.fill")
                    .foregroundStyle(job.isRunning ? (runnerColor ?? Color.blue) : Color.orange)
                    .font(.s(15))
                VStack(alignment: .leading, spacing: 2) {
                    HStack(alignment: .firstTextBaseline) {
                        Text(job.name).font(.s(12, .semibold)).lineLimit(1)
                        PriorityBadge(priority: store.priorities.effective(job))
                        Spacer(minLength: 6)
                        if let c = cpu {
                            Text("CPU \(cores(c))").font(.s(11).monospacedDigit()).foregroundStyle(.green)
                                .help("CPU cores used by this job's processes")
                        }
                        Text(timing).font(.s(11).monospacedDigit())
                            .foregroundStyle(job.isRunning ? Color.blue : Color.orange)
                    }
                    Text(line2).font(.s(11)).foregroundStyle(.secondary).lineLimit(1)
                    if let l3 = line3 {
                        Text(l3).font(.s(11)).foregroundStyle(.tertiary).lineLimit(1)
                    }
                    if let t = job.t3 { T3Button(link: t) }
                    if job.isRunning { progress }
                }
            }
            .contentShape(Rectangle())
            .onTapGesture { if let u = job.url { NSWorkspace.shared.open(u) } }
            .priorityMenu(job, store)
        .help(job.labels.joined(separator: ", "))
    }

    /// Progress by time, not steps (one step, such as the end-to-end tests, can be most of a job): time so far
    /// against the typical length of this job's recent successful runs, adjusted for how busy the machine is now. With
    /// no history yet, just the current step and no bar.
    @ViewBuilder private var progress: some View {
        let step = job.steps.flatMap { p in p.current.map { "step \(min(p.done + 1, p.total))/\(p.total): \(tidyStep($0))" } }
        if let e = store.estimate(job), let start = job.startedAt {
            let elapsed = Date().timeIntervalSince(start)
            let over = elapsed > e.expected
            let fraction = min(over ? 1 : 0.97, elapsed / max(1, e.expected))
            HStack(spacing: 6) {
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.primary.opacity(0.12))
                    Capsule().fill(over ? Color.orange : (runnerColor ?? Color.blue))
                        .frame(width: 90 * UIScale * CGFloat(fraction))
                }
                .frame(width: 90 * UIScale, height: 4 * UIScale)
                Text(over ? "+\(shortDuration(elapsed - e.expected)) over typical" : "~\(shortDuration(e.expected - elapsed)) left")
                    .font(.s(10, .semibold).monospacedDigit()).foregroundStyle(over ? Color.orange : Color.secondary)
                if let step { Text("· " + step).font(.s(10)).foregroundStyle(.tertiary).lineLimit(1) }
            }
            .help(estimateHelp(e, elapsed: elapsed))
        } else if let step {
            Text(step + " · no timing history yet").font(.s(10)).foregroundStyle(.tertiary).lineLimit(1)
        }
    }

    private func estimateHelp(_ e: Estimate, elapsed: Double) -> String {
        var lines = ["Typical \(shortDuration(e.typical)): median of the last \(e.runs) successful runs"
                     + (e.sameMachine ? " on this kind of machine" : " (any machine; too few on this one)")]
        if let u = e.usualLoad, let n = e.loadNow {
            lines.append(String(format: "Machine %.0f%% busy now vs %.0f%% during those runs: ×%.2f", 100 * n, 100 * u, e.factor))
        }
        lines.append("Expected \(shortDuration(e.expected)), running \(shortDuration(elapsed))")
        return lines.joined(separator: "\n")
    }

    private var timing: String {
        if job.isRunning, let s = job.startedAt { return "running \(shortDuration(Date().timeIntervalSince(s)))" }
        if let c = job.createdAt { return "\(job.status == "queued" ? "queued" : job.status) \(shortDuration(Date().timeIntervalSince(c)))" }
        return job.status
    }

    private var line2: String {
        var parts = [job.repoShort, job.workflow + (job.runNumber.map { " #\($0)" } ?? "")]
        if let a = job.runAttempt, a > 1 { parts.append("attempt \(a)") }
        if let b = job.branch { parts.append(b) }
        if let r = job.runnerName { parts.append("on \(r)") } else { parts.append("[\(job.labels.joined(separator: ", "))]") }
        return parts.joined(separator: " · ")
    }

    private var line3: String? {
        var parts: [String] = []
        if let a = job.actor { parts.append(a) }
        if let e = job.event { parts.append(e) }
        if let c = job.commitTitle { parts.append("“\(c)”") }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

/// "T3 thread title" link; clicking opens the thread in T3 Code.
struct T3Button: View {
    let link: T3Link

    var body: some View {
        HStack(spacing: 3 * UIScale) {
            Image(systemName: "bubble.left.and.text.bubble.right.fill")
            Text("T3: \(link.title)").lineLimit(1).truncationMode(.tail)
            Text("· \(link.via)").foregroundStyle(.secondary)
        }
        .font(.s(11, .medium))
        .foregroundStyle(Color.purple)
        .contentShape(Rectangle())
        .onTapGesture { NSWorkspace.shared.open(link.url) }
        .help("Open this T3 Code thread")
    }
}

/// Time slices where a laptop reading was missed (its ssh check timed out, usually under heavy load) rather than the
/// laptop being away: runs of at most two unanswered slices with an answered one on both sides, or at the end while the
/// laptop answers now. They're left out of the chart instead of drawn as zero; longer gaps (asleep, off) stay empty.
func laptopDropouts(_ points: [RunnerCPUPoint], online: Bool) -> Set<Date> {
    let slices = points.filter { $0.label == "CI jobs" }.sorted { $0.date < $1.date }
    var out = Set<Date>()
    var i = 0
    while i < slices.count {
        guard slices[i].detail != nil else { i += 1; continue }
        var j = i
        while j < slices.count, slices[j].detail != nil { j += 1 }
        let before = i > 0, after = j < slices.count
        if j - i <= 2 && before && (after || online) { slices[i..<j].forEach { out.insert($0.date) } }
        i = j
    }
    return out
}

/// Width of one section column.
let columnWidth: CGFloat = 540 * UIScale


/// Simple wrapping layout for runner pills.
struct FlowLayout: Layout {
    var spacing: CGFloat = 4

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? 560 * UIScale
        var x: CGFloat = 0, y: CGFloat = 0, rowH: CGFloat = 0
        for s in subviews {
            let sz = s.sizeThatFits(.unspecified)
            if x + sz.width > width, x > 0 { x = 0; y += rowH + spacing; rowH = 0 }
            x += sz.width + spacing; rowH = max(rowH, sz.height)
        }
        return CGSize(width: width, height: y + rowH)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, rowH: CGFloat = 0
        for s in subviews {
            let sz = s.sizeThatFits(.unspecified)
            if x + sz.width > bounds.maxX, x > bounds.minX { x = bounds.minX; y += rowH + spacing; rowH = 0 }
            s.place(at: CGPoint(x: x, y: y), proposal: .unspecified)
            x += sz.width + spacing; rowH = max(rowH, sz.height)
        }
    }
}

/// "Run actions/checkout@93cb6efe…" -> "Run actions/checkout@93cb6ef"
func tidyStep(_ s: String) -> String {
    s.replacingOccurrences(of: "@([0-9a-f]{7})[0-9a-f]{33}", with: "@$1", options: .regularExpression)
}

/// Small segmented control drawn with plain views (renders in snapshots too).
struct Segmented<T: Hashable & Identifiable & CaseIterable & RawRepresentable>: View where T.RawValue == String, T.AllCases: RandomAccessCollection {
    @Binding var value: T

    var body: some View {
        HStack(spacing: 0) {
            ForEach(T.allCases) { p in
                Text(p.rawValue)
                    .font(.s(10, .semibold))
                    .padding(.horizontal, 4 * UIScale).padding(.vertical, 1.5 * UIScale)
                    .background(RoundedRectangle(cornerRadius: 5).fill(p == value ? Color.accentColor.opacity(0.85) : .clear))
                    .foregroundStyle(p == value ? Color.white : Color.secondary)
                    .contentShape(Rectangle())
                    .onTapGesture { value = p }
            }
        }
        .padding(2)
        .background(RoundedRectangle(cornerRadius: 7).fill(Color.primary.opacity(0.08)))
    }
}

/// The hover card, positioned next to the cursor and kept inside the panel.
struct HoverOverlay: View {
    @ObservedObject var model: HoverModel
    @State private var cardHeight: CGFloat = 200

    var body: some View {
        GeometryReader { root in
            if let h = model.info {
                // Readout tables are short label / value pairs: narrower, so values sit near their labels.
                let w: CGFloat = (h.content.isTable ? 270 : 360) * UIScale
                let x = h.point.x + w + 16 > root.size.width ? max(4, h.point.x - w - 12) : h.point.x + 14
                let y = min(max(4, h.point.y + 12), max(4, root.size.height - cardHeight - 4))
                HoverCard(info: h, model: model)
                    .frame(width: w, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .background(GeometryReader { Color.clear.preference(key: CardHeightKey.self, value: $0.size.height) })
                    // Readout cards take the pointer (their range buttons); chart cards follow it and let it through.
                    .onHover { inside in
                        guard h.content.isTable else { return }
                        model.cardHovered = inside
                        if !inside { model.hideSoon(h.chart) }
                    }
                    .offset(x: x, y: y)
                    .allowsHitTesting(h.content.isTable)
            }
        }
        .onPreferenceChange(CardHeightKey.self) { cardHeight = $0 }
    }
}

/// This Mac as a whole: CI (its own runners and the Linux VM's) against everything else, and the top programs.
/// Panel only; the menu bar item keeps showing CI CPU.
struct MacSection: View {
    @ObservedObject var store: Store

    var body: some View {
        let runners = store.snapshot.runners
        let mac = runners.filter { Bucket.forRunner($0) == .mac }.map(\.name)
        let vm = runners.filter { Bucket.forRunner($0) == .linux }.map(\.name)
        let ci = store.cpu(for: runners.filter { Bucket.forRunner($0) == .mac || Bucket.forRunner($0) == .linux })
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Label("This Mac", systemImage: "cpu").font(.s(13, .bold))
                Spacer()
                if let m = store.mac {
                    Text("\(cores(m.busy)) of \(Int(m.cpus)) cores · \(Int((100 * m.busy / m.cpus).rounded()))%")
                        .font(.s(11).monospacedDigit()).foregroundStyle(.teal)
                    Text("CI \(cores(min(ci, m.busy))) · other \(cores(max(0, m.busy - ci)))")
                        .font(.s(11).monospacedDigit()).foregroundStyle(.secondary)
                } else {
                    Text("measuring…").font(.s(11)).foregroundStyle(.secondary)
                }
            }
            StackedCPUChart(id: "cpu-thismac", title: "Mac CPU cores: CI and other use",
                            points: store.history.macCPU(groups: [("Mac runners", mac), ("Linux VM runners", vm)],
                                                         period: store.period),
                            period: store.period, store: store, cap: hostCoreCount,
                            runnerColor: ["Mac runners": .blue, "Linux VM runners": .green, "Other use": .gray])
            if let m = store.mac {
                ProcessesView(topCPU: m.topCPU, topMem: m.topMem, cpus: m.cpus)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(5 * UIScale)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.04)))
    }
}

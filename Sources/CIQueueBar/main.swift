import AppKit
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    /// One menu bar item: this Mac's CI graph and status, then Harrison's laptop's (when config `laptopHost` is set).
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let client = GitHubClient()
    /// latest.json: the panel's live state for the remote iPhone view.
    private let liveWriter = LiveStateWriter()
    private let sampler = CPUSampler()
    private let applier = PriorityApplier()
    private let store = Store()
    private let popover = NSPopover()
    private var timers: [Timer] = []
    private var outsideClickMonitor: Any?
    /// CPU samples accumulated between history records, so each record holds the mean.
    private var cpuSum: [String: Double] = [:]
    private var cpuCount = 0
    /// Last 30 CPU samples (10 s apart) split into Mac / Linux cores, for the menu bar graph.
    private var cpuTrail: [(mac: Double, linux: Double)] = []
    private let hostCores = Double(ProcessInfo.processInfo.activeProcessorCount)
    /// Laptop samples accumulated between history records (cores busy overall), like cpuSum.
    private var macSum = 0.0
    private var macCount = 0
    private var laptopSum = 0.0
    private var laptopCount = 0
    /// Laptop GPU load (%) accumulated between history records.
    private var gpuSum = 0.0
    private var gpuCount = 0
    /// Laptop readouts (battery, power, temperature, fan) accumulated between history records: sum and count.
    private var readoutSums: [String: (sum: Double, n: Int)] = [:]
    /// Last 30 laptop samples: CI cores and total busy cores; nil when it didn't answer.
    private var laptopTrail: [(ci: Double, total: Double)?] = []
    private var escMonitor: Any?
    /// When the panel last started closing. A click on the menu bar item while the panel is open closes the
    /// (transient) panel on mouse-down, before the item's action runs on mouse-up; the action then sees it closed.
    private var lastClose = Date.distantPast
    /// Fastest the laptop's fan has been seen spinning: 100% for its fan % (see laptopFanMaxRPM()).
    private var fanMaxRPM = laptopFanMaxRPM()

    func applicationWillTerminate(_ notification: Notification) {
        client.saveETags(force: true)
        saveLaptopRestWatts()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem.button?.title = "CI …"
        statusItem.button?.target = self
        statusItem.button?.action = #selector(toggle(_:))
        store.laptopSeen = store.history.laptopLastSeen()
        popover.behavior = .transient
        popover.animates = false   // open and close instantly
        popover.delegate = self
        let host = NSHostingController(rootView: PanelView(
            store: store,
            onRefresh: { [weak self] in self?.refresh() },
            onConfig: { [weak self] in self?.openConfig() },
            onQuit: { NSApp.terminate(nil) }))
        host.sizingOptions = [.preferredContentSize]
        popover.contentViewController = host
        store.onPriorityChange = { [weak self] in
            guard let self else { return }
            self.applyPriorities()
            self.liveWriter.write(self.store)
        }
        refresh()
        sampleCPU()
        let interval = max(15, Config.load().refreshSeconds ?? 60)
        timers.append(Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        })
        timers.append(Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.sampleCPU() }
        })
    }

    @objc private func toggle(_ sender: NSStatusBarButton) {
        let b = sender
        if popover.isShown { popover.performClose(nil); return }
        // The panel was open and this same click closed it: leave it closed rather than showing it again.
        if Date().timeIntervalSince(lastClose) < 0.5 { lastClose = .distantPast; return }
        // Room for header + footer + popover chrome; content grows up to the rest.
        let screen = b.window?.screen ?? NSScreen.main
        store.maxHeight = max(300, (screen?.visibleFrame.height ?? 900) - 130)
        let fitsTwo = (screen?.visibleFrame.width ?? 1600) >= columnWidth * 2 + 60 * UIScale
        store.columns = Config.load().columns.map { min(2, max(1, $0)) } ?? (fitsTwo ? 2 : 1)
        popover.show(relativeTo: b.bounds, of: b, preferredEdge: .minY)
        // Take keyboard focus (you just clicked us) so Esc reaches the panel; focus goes back on close.
        NSApp.activate(ignoringOtherApps: true)
        popover.contentViewController?.view.window?.makeKey()
        removeMonitors()
        escMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
            if e.keyCode == 53 { self?.popover.performClose(nil); return nil }   // Esc
            return e
        }
        // Clicks in other apps don't reach a transient popover of an inactive app; close on any of them.
        // Ignore clicks that land on the panel or the menu bar item (they belong to us).
        outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] _ in
            let at = NSEvent.mouseLocation
            Task { @MainActor in
                guard let self, self.popover.isShown else { return }
                let panel = self.popover.contentViewController?.view.window?.frame ?? .zero
                let item = self.statusItem.button?.window?.frame ?? .zero
                if panel.contains(at) || item.contains(at) {
                    return
                }
                self.popover.performClose(nil)
            }
        }
        if let u = store.updated, Date().timeIntervalSince(u) > 20 { refresh() }
        sampleCPU()
    }

    nonisolated func popoverWillClose(_ notification: Notification) {
        MainActor.assumeIsolated { lastClose = Date() }
    }

    nonisolated func popoverDidClose(_ notification: Notification) {
        Task { @MainActor in
            // Reopened meanwhile (e.g. a click on the menu bar item closes then reopens): keep its monitors and focus.
            if popover.isShown { return }
            removeMonitors()
            // Give focus back to whatever app was in front before the click.
            if NSApp.isActive { NSApp.hide(nil) }
        }
    }

    private func removeMonitors() {
        if let m = outsideClickMonitor { NSEvent.removeMonitor(m); outsideClickMonitor = nil }
        if let m = escMonitor { NSEvent.removeMonitor(m); escMonitor = nil }
    }

    func refresh() {
        guard !store.refreshing else { return }
        store.refreshing = true
        Task {
            do {
                let config = Config.load()
                let s = try await client.snapshot(config: config)
                store.snapshot = s
                store.error = nil
                if store.priorities.prune(live: Set(s.jobs.map(\.id))) { store.priorities.save() }
                recordSample()
                await recordDurations(s)
                if store.history.samples.count <= 1 {
                    let older = await client.backfill(config: config, runners: s.runners)
                    store.history.merge(older)
                    store.historyVersion += 1
                }
            } catch {
                store.error = error.localizedDescription
            }
            store.updated = Date()
            store.refreshing = false
            updateTitle()
            liveWriter.write(store)
        }
    }

    /// Timing history for the progress estimates: successful jobs seen finishing in this refresh (free), plus, for
    /// one running job's workflow with under 3 runs on record, its last 6 successful runs from GitHub (once per 6 h).
    private func recordDurations(_ s: Snapshot) async {
        var found = client.drainFinished()
        if let j = s.jobs.first(where: { $0.isRunning && store.durations.needsBackfill(
            jobKey(repo: $0.repo, workflow: $0.workflow, name: $0.name), repo: $0.repo, workflow: $0.workflow) }) {
            store.durations.markBackfilled(repo: j.repo, workflow: j.workflow)
            found += await client.successfulJobs(repo: j.repo, workflow: j.workflow)
        }
        guard !found.isEmpty else { return }
        store.durations.add(found.map { f in
            let bucket = Bucket.classify(f.labels, runners: s.runners, runnerName: f.runnerName)
            return RunTime(id: f.id, k: jobKey(repo: f.repo, workflow: f.workflow, name: f.name), b: bucket.key,
                           d: f.completed.timeIntervalSince(f.started), at: f.completed.timeIntervalSince1970,
                           load: loadDuring(f.started, f.completed, bucket))
        })
    }

    /// How busy a machine was over a time span, from the CPU history (same measure as Store.loadNow).
    private func loadDuring(_ start: Date, _ end: Date, _ bucket: Bucket) -> Double? {
        let a = start.timeIntervalSince1970, b = end.timeIntervalSince1970 + 60
        let samples = store.history.samples.filter { $0.t >= a && $0.t <= b }
        switch bucket {
        case .harrison:
            let h = samples.compactMap(\.h)
            return h.isEmpty ? nil : h.reduce(0, +) / Double(h.count) / laptopCoreCount
        case .mac, .linux:
            let c = samples.compactMap(\.c).map { $0.filter { !Bucket.isHarrison(name: $0.key) }.values.reduce(0, +) }
            return c.isEmpty ? nil : c.reduce(0, +) / Double(c.count) / hostCoreCount
        default: return nil
        }
    }

    private func sampleCPU() {
        let config = Config.load()
        let hosts = config.sshCpuHosts ?? []
        let sampler = sampler
        Task.detached {
            let raw = sampler.sample(sshHosts: hosts, laptopHost: config.laptopHost)
            let laptop = sampler.lastLaptop()
            let sensors = sampler.lastLaptopSensors()
            let mac = sampler.lastMac()
            // Never record more than a machine's cores in total (see capToHost): this Mac's for the Mac and the
            // Linux VM, the laptop's own for its runners.
            let isLaptop: (String) -> Bool = { Bucket.isHarrison(name: $0) }
            func capped(_ d: [String: Double], _ cap: Double) -> [String: Double] {
                let sum = d.values.reduce(0, +)
                return sum > cap ? d.mapValues { $0 * cap / sum } : d
            }
            let c = capped(raw.filter { !isLaptop($0.key) }, hostCoreCount)
                .merging(capped(raw.filter { isLaptop($0.key) }, laptop?.cpus ?? laptopCoreCount)) { a, _ in a }
            await MainActor.run {
                self.store.cpu = c
                for (k, v) in c { self.cpuSum[k, default: 0] += v }
                self.cpuCount += 1
                self.store.laptop = laptop
                self.store.laptopSensors = sensors
                self.store.mac = mac
                if let m = mac { self.macSum += m.busy; self.macCount += 1 }
                if let g = sensors?.gpuBusy { self.gpuSum += g; self.gpuCount += 1 }
                if let s = sensors {
                    let readings: [(String, Double?)] = [
                        ("lb", Double(s.battery)), ("lw", laptopDrawWatts(s)?.watts), ("lt", s.tempC),
                        ("lf", s.fanRPM.map { min(100, 100 * Double($0) / Double(laptopFanMaxRPM())) })]
                    for (k, v) in readings {
                        guard let v else { continue }
                        self.readoutSums[k, default: (0, 0)].sum += v
                        self.readoutSums[k, default: (0, 0)].n += 1
                    }
                }
                if let s = sensors { learnLaptopRestWatts(s) }
                if let rpm = sensors?.fanRPM, rpm > self.fanMaxRPM {
                    self.fanMaxRPM = rpm
                    UserDefaults.standard.set(rpm, forKey: "laptopFanMaxRPM")
                }
                if laptop != nil { self.store.laptopSeen = Date(); self.laptopSum += laptop!.busy; self.laptopCount += 1 }
                self.pushTrail(c, laptop: laptop)
                self.updateTitle()
                self.applyPriorities()
            }
        }
    }

    /// Pushes the chosen CPU priorities onto the running jobs' processes (Mac) or runner services (Linux VM).
    private func applyPriorities() {
        let (pids, nice) = sampler.lastLocal()
        var mac: [String: Priority] = [:]
        var linux: [String: (job: Int, repo: String, priority: Priority, unit: String)] = [:]
        let runners = Dictionary(store.snapshot.runners.map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })
        for j in store.snapshot.jobs where j.isRunning {
            guard let rn = j.runnerName else { continue }
            let p = store.priorities.effective(j)
            if let r = runners[rn], Bucket.forRunner(r) == .linux {
                linux[rn] = (j.id, j.repo, p, "actions.runner.\(r.owner).\(rn).service")
            } else if pids[rn] != nil {
                mac[rn] = p
            }
        }
        let host = Config.load().vmHost
        let applier = applier
        Task.detached { applier.apply(mac: mac, macPids: pids, nice: nice, linux: linux, sshHost: host) }
    }

    private func recordSample() {
        let n = Double(max(cpuCount, 1))
        let mean = cpuCount > 0 ? cpuSum.mapValues { $0 / n } : store.cpu
        cpuSum = [:]; cpuCount = 0
        var b: [String: [Double]] = [:]
        let groups = store.snapshot.groups
        for bucket in Bucket.allCases {
            let g = groups.first { $0.bucket == bucket }
            let cpu = (g?.runners.isEmpty ?? true) ? -1 : g!.runners.reduce(0) { $0 + (mean[$1.name] ?? 0) }
            b[bucket.key] = [Double(g?.queued.count ?? 0), Double(g?.running.count ?? 0), cpu]
        }
        var refs: [String: JobRefs] = [:]
        for g in groups {
            func ref(_ j: Job) -> JobRef { JobRef(r: j.repoShort, br: j.branch, w: j.workflow, n: j.name, t: j.t3?.title) }
            refs[g.bucket.key] = JobRefs(q: g.queued.map(ref), run: g.running.map(ref))
        }
        // Attribute each runner's CPU to the job it's running.
        let usage: [JobCPU] = groups.flatMap(\.running).compactMap { j in
            guard let rn = j.runnerName, let c = mean[rn], c >= 0.02 else { return nil }
            return JobCPU(r: j.repoShort, br: j.branch, w: j.workflow, n: j.name, rn: rn, c: c, t: j.t3?.title)
        }
        let laptop = laptopCount > 0 ? laptopSum / Double(laptopCount) : nil
        laptopSum = 0; laptopCount = 0
        let macMean = macCount > 0 ? macSum / Double(macCount) : nil
        macSum = 0; macCount = 0
        let gpu = gpuCount > 0 ? gpuSum / Double(gpuCount) : nil
        gpuSum = 0; gpuCount = 0
        var sample = Sample(t: Date().timeIntervalSince1970, b: b, c: mean.filter { $0.value >= 0.05 }, j: refs, u: usage,
                            h: laptop, g: gpu)
        let avg = readoutSums.compactMapValues { $0.n > 0 ? $0.sum / Double($0.n) : nil }
        sample.m = macMean
        sample.lb = avg["lb"]; sample.lw = avg["lw"]; sample.lt = avg["lt"]; sample.lf = avg["lf"]
        readoutSums = [:]
        store.history.append(sample)
        store.historyVersion += 1
    }

    private func pushTrail(_ c: [String: Double], laptop: (busy: Double, cpus: Double)?) {
        var mac = 0.0, linux = 0.0, ci = 0.0
        let runners = Dictionary(store.snapshot.runners.map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })
        for (name, v) in c {
            if Bucket.isHarrison(name: name) { ci += v; continue }   // the laptop has its own graph
            let isLinux = runners[name].map { Bucket.forRunner($0) == .linux } ?? name.lowercased().contains("linux")
            if isLinux { linux += v } else { mac += v }
        }
        cpuTrail.append((mac, linux))
        if cpuTrail.count > 30 { cpuTrail.removeFirst(cpuTrail.count - 30) }
        laptopTrail.append(laptop.map { (min(ci, $0.busy), $0.busy) })
        if laptopTrail.count > 30 { laptopTrail.removeFirst(laptopTrail.count - 30) }
    }

    /// Menu bar: this Mac's CPU graph, "CI CPU % of this Mac" and queue counts, then Harrison's laptop's graph and
    /// CPU %, e.g. [▁▃▇] Mac 35%  Mac 2▶  BS 1⏳   [▁▂▅] Harrison 37% 1▶. The graphs sit inline as text attachments.
    private func updateTitle() {
        guard let button = statusItem.button else { return }
        let font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        let title = NSMutableAttributedString()
        func text(_ s: String, dim: Bool = false) {
            title.append(NSAttributedString(string: s, attributes: [.font: font, .foregroundColor:
                dim ? NSColor.secondaryLabelColor.withAlphaComponent(0.6) : NSColor.labelColor]))
        }
        func graph(_ img: NSImage) {
            let a = NSTextAttachment()
            a.image = img
            a.bounds = NSRect(x: 0, y: (font.capHeight - img.size.height) / 2, width: img.size.width, height: img.size.height)
            title.append(NSAttributedString(attachment: a))
        }

        // This Mac: VM CI (green) under the Mac's own runners (blue).
        let active = store.snapshot.groups.filter { $0.bucket != .harrison && (!$0.queued.isEmpty || !$0.running.isEmpty) }
        let now = cpuTrail.last.map { $0.mac + $0.linux } ?? 0
        var parts: [String] = []
        if !cpuTrail.isEmpty { parts.append(String(format: "%.0f%%", 100 * now / max(1, hostCores))) }
        if store.error != nil && store.snapshot.jobs.isEmpty {
            parts.append("CI ⚠︎")
        } else if active.isEmpty {
            parts.append(cpuTrail.isEmpty ? "CI ✓" : "✓")
        } else {
            parts += active.map { g in
                var s = g.bucket.short + " "
                if !g.queued.isEmpty { s += "\(g.queued.count)⏳" }
                if !g.running.isEmpty { s += "\(g.running.count)▶" }
                return s
            }
        }
        if !cpuTrail.isEmpty { graph(cpuGraph()) }
        text(" Mac " + parts.joined(separator: "  "))
        var tip = String(format: "Mac: CI %.1f cores (Mac runners %.1f, Linux VM %.1f) of %.0f", now,
                         cpuTrail.last?.mac ?? 0, cpuTrail.last?.linux ?? 0, hostCores)

        // Harrison's laptop: CI (green) under the rest of his use (orange), full height = its CPUs; dim when unreachable.
        if Config.load().laptopHost != nil {
            let cpus = store.laptop?.cpus ?? laptopCoreCount
            let live = laptopTrail.last ?? nil
            let trail = Array(repeating: nil, count: max(0, 30 - laptopTrail.count)) + laptopTrail.suffix(30)
            text("   ")
            graph(barGraph(trail.map { $0.map { (low: $0.ci, high: $0.total - $0.ci) } }, cap: cpus,
                           low: .systemGreen, high: .systemOrange, dim: live == nil))
            var t = " Harrison " + (live.map { String(format: "%.0f%%", 100 * $0.total / cpus) } ?? "—")
            if let g = store.snapshot.groups.first(where: { $0.bucket == .harrison }), !g.queued.isEmpty || !g.running.isEmpty {
                t += " " + (g.queued.isEmpty ? "" : "\(g.queued.count)⏳") + (g.running.isEmpty ? "" : "\(g.running.count)▶")
            }
            text(t, dim: live == nil)
            tip += "\n" + (store.laptop.map { String(format: "Harrison's laptop: %.1f of %.0f cores busy (CI %.1f)", $0.busy, $0.cpus, live?.ci ?? 0) }
                ?? "Harrison's laptop: unreachable (off or asleep)")
            // Battery, charge rate, CPU temperature, fan and memory: in the tooltip here, in full in the panel.
            if let s = store.laptopSensors {
                tip += String(format: "\nBattery %d%%, %@%@", s.battery, s.status.lowercased(), s.onAC ? ", plugged in" : ", on battery")
                if let d = laptopDrawWatts(s) { tip += String(format: "\nUsing %@%.0f W", d.measured ? "" : "≈", d.watts) }
                if let g = s.gpuBusy { tip += String(format: "\nGPU %.0f%%", g) }
                if let t = s.tempC { tip += String(format: "\nCPU %.0f °C", t) }
                if let m = s.memory {
                    tip += String(format: "\nMemory %.1f of %.1f GB used, pressure %.0f%%, swap %.1f of %.1f GB",
                                  (m.total - m.available) / 1e9, m.total / 1e9, m.pressure, m.swapUsed / 1e9, m.swapTotal / 1e9)
                }
                if let rpm = s.fanRPM { tip += "\nFan \(rpm) RPM (100% = \(fanMaxRPM) RPM, the fastest seen)" }
            }
        }
        button.image = nil
        button.attributedTitle = title
        button.toolTip = tip
    }

    /// Bar graph of the last 5 minutes: `low` stacked under `high`, full height = `cap` cores; nil bars are empty.
    private func barGraph(_ trail: [(low: Double, high: Double)?], cap: Double, low: NSColor, high: NSColor, dim: Bool) -> NSImage {
        let bars = 30, barW: CGFloat = 1.5, h: CGFloat = 16
        let size = NSSize(width: CGFloat(bars) * barW + 2, height: h)
        let img = NSImage(size: size, flipped: false) { rect in
            NSColor.labelColor.withAlphaComponent(dim ? 0.06 : 0.12).setFill()
            NSBezierPath(roundedRect: rect, xRadius: 2, yRadius: 2).fill()
            for (i, v) in trail.enumerated() {
                guard let v else { continue }
                let x = 1 + CGFloat(i) * barW
                let lh = CGFloat(min(1, v.low / cap)) * (h - 2)
                let hh = CGFloat(min(1, (v.low + v.high) / cap)) * (h - 2) - lh
                low.withAlphaComponent(dim ? 0.4 : 1).setFill()
                NSRect(x: x, y: 1, width: barW, height: lh).fill()
                high.withAlphaComponent(dim ? 0.4 : 1).setFill()
                NSRect(x: x, y: 1 + lh, width: barW, height: max(0, hh)).fill()
            }
            return true
        }
        img.isTemplate = false
        return img
    }

    /// iStat-style bar graph of the last 5 minutes: Linux (green) stacked under Mac (blue), full height = all cores.
    private func cpuGraph() -> NSImage {
        let trail = Array(repeating: nil, count: max(0, 30 - cpuTrail.count)) + cpuTrail.suffix(30).map { Optional((low: $0.linux, high: $0.mac)) }
        return barGraph(trail, cap: max(1, hostCores), low: .systemGreen, high: .systemBlue, dim: false)
    }

    private func openConfig() {
        try? FileManager.default.createDirectory(at: Config.directory, withIntermediateDirectories: true)
        NSWorkspace.shared.open(Config.directory)
    }
}

/// `CIQueueBar --snapshot out.png [--period 1H|6H|1D|7D|30D]` renders the panel with live data to a PNG and exits.
@MainActor
func renderSnapshot(to path: String, period: Period?, group: CPUGroup?, hover: (String, Date)?) async {
    let store = Store()
    store.persist = false
    if let group { store.cpuGroup = group }
    store.pinnedHover = hover
    if let period { store.period = period }
    let config = Config.load()
    let sampler = CPUSampler()
    _ = sampler.sample(sshHosts: config.sshCpuHosts ?? [], laptopHost: config.laptopHost)   // prime Linux CPU deltas
    do { store.snapshot = try await GitHubClient().snapshot(config: config) } catch { store.error = error.localizedDescription }
    try? await Task.sleep(nanoseconds: 2_000_000_000)
    store.cpu = sampler.sample(sshHosts: config.sshCpuHosts ?? [], laptopHost: config.laptopHost)
    store.laptop = sampler.lastLaptop()
    store.laptopSensors = sampler.lastLaptopSensors()
    store.mac = sampler.lastMac()
    store.laptopSeen = store.laptop != nil ? Date() : store.history.laptopLastSeen()
    store.updated = Date()
    let view = PanelView(store: store, scrolls: false)
        .background(Color(nsColor: .windowBackgroundColor))
        .environment(\.colorScheme, .dark)
    let r = ImageRenderer(content: view)
    r.scale = 2
    guard let img = r.cgImage else { print("render failed"); exit(1) }
    let rep = NSBitmapImageRep(cgImage: img)
    try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
    print("wrote \(path)")
    exit(0)
}

MainActor.assumeIsolated {
    UIScale = CGFloat(min(4, max(0.5, Config.load().textScale ?? 1.5)))
    let args = CommandLine.arguments
    let app = NSApplication.shared
    // --match owner/repo branch [pr...]: print the T3 thread a run would link to.
    if let i = args.firstIndex(of: "--match"), i + 2 < args.count {
        let idx = T3Index()
        idx.refresh(dbPath: Config.load().t3StateDb)
        let link = idx.link(repo: args[i + 1], branch: args[i + 2], prNumbers: args.dropFirst(i + 3).compactMap { Int($0) })
        print(link.map { "\($0.title) [\($0.via)] \($0.url)" } ?? "no match")
        exit(0)
    }
    // --cpu: print cores per local runner (job processes plus the simulator it drives), sampled once.
    if args.contains("--cpu") {
        for (name, c) in CPUSampler().sample(sshHosts: []).sorted(by: { $0.key < $1.key }) {
            print(name, String(format: "%.2f", c))
        }
        exit(0)
    }
    // --priority <runner> <normal|low> [owner/repo]: apply a priority to one runner's current job once
    // (diagnostics; the app does this every 10 s from the panel's choices).
    if let i = args.firstIndex(of: "--priority"), i + 2 < args.count,
       let p = Priority.allCases.first(where: { $0.label.lowercased() == args[i + 2].lowercased() }) {
        let runner = args[i + 1], repo = i + 3 < args.count ? args[i + 3] : ""
        let sampler = CPUSampler(), applier = PriorityApplier()
        _ = sampler.sample(sshHosts: [])
        let (pids, nice) = sampler.lastLocal()
        if runner.contains("linux") {
            let host = Config.load().vmHost
            let unit = "actions.runner.electro-and-co.\(runner).service"
            // Job id -1 so a Normal here restores the hook default even though this process never changed it.
            applier.apply(mac: [:], macPids: [:], nice: nice,
                          linux: [runner: (job: -1, repo: repo, priority: p == .normal ? .low : p, unit: unit)], sshHost: host)
            if p == .normal {
                applier.apply(mac: [:], macPids: [:], nice: nice,
                              linux: [runner: (job: -2, repo: repo, priority: .normal, unit: unit)], sshHost: host)
            }
        } else {
            applier.apply(mac: [runner: p], macPids: [runner: pids[runner] ?? []], nice: nice, linux: [:], sshHost: nil)
            print("\(pids[runner]?.count ?? 0) processes")
        }
        exit(0)
    }
    if let i = args.firstIndex(of: "--snapshot"), i + 1 < args.count {
        let period = args.firstIndex(of: "--period").flatMap { $0 + 1 < args.count ? Period(rawValue: args[$0 + 1]) : nil }
        app.setActivationPolicy(.prohibited)
        // --hover <chart id> <unix time>: show that chart's hover card at that moment.
        // Chart ids: queue-<bucket>, cpu-<bucket>, cpu-group (bucket: mac, linux, blacksmith, github, other).
        let hover: (String, Date)? = args.firstIndex(of: "--hover").flatMap { i in
            guard i + 2 < args.count, let t = Double(args[i + 2]) else { return nil }
            return (args[i + 1], Date(timeIntervalSince1970: t))
        }
        let group = args.firstIndex(of: "--group").flatMap { $0 + 1 < args.count ? CPUGroup(rawValue: args[$0 + 1]) : nil }
        Task { await renderSnapshot(to: args[i + 1], period: period, group: group, hover: hover) }
        app.run()
    } else {
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.run()
    }
}

/// Appends a timestamped line to ~/Library/Logs/CIQueueBar.log (trimmed at 1 MB) for diagnosing panel behaviour.
func debugLog(_ message: String) {
    let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/CIQueueBar.log")
    let line = "\(ISO8601DateFormatter().string(from: Date())) \(message)\n"
    if let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
       (attrs[.size] as? Int ?? 0) > 256_000 { try? FileManager.default.removeItem(at: url) }
    if let h = try? FileHandle(forWritingTo: url) {
        h.seekToEndOfFile(); h.write(Data(line.utf8)); try? h.close()
    } else {
        try? Data(line.utf8).write(to: url)
    }
}

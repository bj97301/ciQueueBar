import AppKit
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let client = GitHubClient()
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
    private var escMonitor: Any?

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem.button?.title = "CI …"
        statusItem.button?.target = self
        statusItem.button?.action = #selector(toggle)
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
        store.onPriorityChange = { [weak self] in self?.applyPriorities() }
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

    @objc private func toggle() {
        guard let b = statusItem.button else { return }
        debugLog("toggle: shown \(popover.isShown), app active \(NSApp.isActive)")
        if popover.isShown { popover.performClose(nil); return }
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
                    debugLog("outside-click monitor: click at \(at) is inside panel \(panel) / item \(item); ignored")
                    return
                }
                debugLog("outside-click monitor: click at \(at) outside panel \(panel); front app \(NSWorkspace.shared.frontmostApplication?.localizedName ?? "?"); closing")
                self.popover.performClose(nil)
            }
        }
        if let u = store.updated, Date().timeIntervalSince(u) > 20 { refresh() }
        sampleCPU()
    }

    nonisolated func popoverShouldClose(_ popover: NSPopover) -> Bool {
        let stack = Thread.callStackSymbols.prefix(14).map { "    " + $0 }.joined(separator: "\n")
        let event = MainActor.assumeIsolated { NSApp.currentEvent.map { "\($0.type.rawValue) win \($0.windowNumber) at \(NSEvent.mouseLocation)" } ?? "none" }
        debugLog("popoverShouldClose; app active \(MainActor.assumeIsolated { NSApp.isActive }); event \(event)\n\(stack)")
        return true
    }

    nonisolated func popoverDidClose(_ notification: Notification) {
        Task { @MainActor in
            debugLog("popoverDidClose; app active \(NSApp.isActive), reshown \(popover.isShown)")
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
        }
    }

    private func sampleCPU() {
        let hosts = Config.load().sshCpuHosts ?? []
        let sampler = sampler
        Task.detached {
            let raw = sampler.sample(sshHosts: hosts)
            // Never record more than this Mac's cores in total (see capToHost).
            let sum = raw.values.reduce(0, +)
            let c = sum > hostCoreCount ? raw.mapValues { $0 * hostCoreCount / sum } : raw
            await MainActor.run {
                self.store.cpu = c
                for (k, v) in c { self.cpuSum[k, default: 0] += v }
                self.cpuCount += 1
                self.pushTrail(c)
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
        let host = Config.load().sshCpuHosts?.first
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
        store.history.append(Sample(t: Date().timeIntervalSince1970, b: b, c: mean.filter { $0.value >= 0.05 }, j: refs, u: usage))
        store.historyVersion += 1
    }

    private func pushTrail(_ c: [String: Double]) {
        var mac = 0.0, linux = 0.0
        let runners = Dictionary(store.snapshot.runners.map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })
        for (name, v) in c {
            let isLinux = runners[name].map { Bucket.forRunner($0) == .linux } ?? name.lowercased().contains("linux")
            if isLinux { linux += v } else { mac += v }
        }
        cpuTrail.append((mac, linux))
        if cpuTrail.count > 30 { cpuTrail.removeFirst(cpuTrail.count - 30) }
    }

    /// Menu bar: CPU graph + "CI CPU % of this Mac" + queue counts, e.g. [▁▃▇] 35%  Mac 2▶  BS 1⏳
    private func updateTitle() {
        guard let button = statusItem.button else { return }
        let active = store.snapshot.groups.filter { !$0.queued.isEmpty || !$0.running.isEmpty }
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
        button.attributedTitle = NSAttributedString(
            string: " " + parts.joined(separator: "  "),
            attributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular)])
        button.image = cpuTrail.isEmpty ? nil : cpuGraph()
        button.imagePosition = .imageLeft
        button.toolTip = String(format: "CI CPU: %.1f cores (Mac %.1f, Linux %.1f) of %.0f", now,
                                cpuTrail.last?.mac ?? 0, cpuTrail.last?.linux ?? 0, hostCores)
    }

    /// iStat-style bar graph of the last 5 minutes: Linux (green) stacked under Mac (blue), full height = all cores.
    private func cpuGraph() -> NSImage {
        let bars = 30, barW: CGFloat = 1.5, h: CGFloat = 16
        let size = NSSize(width: CGFloat(bars) * barW + 2, height: h)
        let trail = Array(repeating: (mac: 0.0, linux: 0.0), count: max(0, bars - cpuTrail.count)) + cpuTrail.suffix(bars)
        let cap = max(1, hostCores)
        let img = NSImage(size: size, flipped: false) { rect in
            NSColor.labelColor.withAlphaComponent(0.12).setFill()
            NSBezierPath(roundedRect: rect, xRadius: 2, yRadius: 2).fill()
            for (i, v) in trail.enumerated() {
                let x = 1 + CGFloat(i) * barW
                let lh = CGFloat(min(1, v.linux / cap)) * (h - 2)
                let mh = CGFloat(min(1, (v.linux + v.mac) / cap)) * (h - 2) - lh
                NSColor.systemGreen.setFill()
                NSRect(x: x, y: 1, width: barW, height: lh).fill()
                NSColor.systemBlue.setFill()
                NSRect(x: x, y: 1 + lh, width: barW, height: max(0, mh)).fill()
            }
            return true
        }
        img.isTemplate = false
        return img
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
    _ = sampler.sample(sshHosts: config.sshCpuHosts ?? [])   // prime Linux CPU deltas
    do { store.snapshot = try await GitHubClient().snapshot(config: config) } catch { store.error = error.localizedDescription }
    try? await Task.sleep(nanoseconds: 2_000_000_000)
    store.cpu = sampler.sample(sshHosts: config.sshCpuHosts ?? [])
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
            let host = Config.load().sshCpuHosts?.first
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
       (attrs[.size] as? Int ?? 0) > 1_000_000 { try? FileManager.default.removeItem(at: url) }
    if let h = try? FileHandle(forWritingTo: url) {
        h.seekToEndOfFile(); h.write(Data(line.utf8)); try? h.close()
    } else {
        try? Data(line.utf8).write(to: url)
    }
}

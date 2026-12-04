import Foundation

/// The expanded panel's live state, written to ~/Library/Application Support/CIQueueBar/latest.json for read-only
/// consumers (the remote iPhone view). Written atomically after each refresh, and only when something other than
/// `updatedAt` changed, so an idle night writes nothing. CPU values are rounded to 0.1 core to avoid churn.
/// Times are unix seconds; sizes are GB. history.jsonl is separate and unchanged.
struct LiveState: Codable, Equatable {
    var schema = 1
    var updatedAt: Double
    var reposCount: Int
    var apiRemaining: Int?
    var apiLimit: Int?
    var macCores: Double
    var error: String?
    /// Group keys in panel order; every key is present in `groups`, empty or not.
    var groupOrder: [String]
    var groups: [String: Group]
    /// Running jobs on self-hosted runners, most CPU first (the CPU card's "Right now" list).
    var topJobs: [JobState]
    var laptop: Laptop?
    /// This Mac as a whole (every process); absent until two readings exist.
    var mac: Mac?

    struct Mac: Codable, Equatable {
        var totalCpuCores: Double
        /// This Mac's own runners plus the Linux VM's runners.
        var ciCpuCores: Double
        var otherCpuCores: Double
        var totalCoresCount: Double
        var topCpu: [TopCPU]
        var topMem: [TopMem]
    }

    struct Group: Codable, Equatable {
        var title: String
        var queuedCount: Int
        var runningCount: Int
        /// Sum of this group's runners' CPU; nil for groups with no self-hosted runners (Blacksmith, GitHub).
        var cpuCores: Double?
        /// Longest wait among queued jobs, seconds at write time (recompute from jobs[].createdAt for a live clock).
        var oldestWaitSec: Double?
        var runners: [RunnerState]
        /// Queued jobs (oldest first), then running jobs (longest running first).
        var jobs: [JobState]
    }

    struct RunnerState: Codable, Equatable {
        var name: String
        var status: String          // busy | idle | offline
        var cpuCores: Double?
    }

    struct JobState: Codable, Equatable {
        var id: Int
        var status: String          // queued | running
        var rawStatus: String       // GitHub's: queued | waiting | pending | in_progress
        var group: String
        var name: String
        var repo: String            // short name, e.g. electroRP
        var repoFull: String        // owner/repo
        var workflow: String
        var runNumber: Int?
        var runAttempt: Int?
        var branch: String?
        var actor: String?
        var event: String?
        var commitTitle: String?
        var runner: String?
        var labels: [String]
        var cpuCores: Double?
        var createdAt: Double?
        var startedAt: Double?
        /// "step N/M: name" in the panel is stepIndex/stepCount: stepName (stepIndex is 1-based, the current step).
        var stepIndex: Int?
        var stepCount: Int?
        var stepName: String?
        var prNumber: Int?
        var prNumbers: [Int]
        var threadTitle: String?
        var threadUrl: String?
        /// How the T3 thread was matched: "PR #N" or "branch".
        var threadVia: String?
        var lowPriority: Bool
        var htmlUrl: String?
        /// Typical length of this job (s), adjusted for current load; drives the panel's "~Xm left" bar.
        var expectedSec: Double?
    }

    struct Laptop: Codable, Equatable {
        var online: Bool
        var lastSeenAt: Double?
        var totalCpuCores: Double?
        var ciCpuCores: Double?
        var totalCoresCount: Double
        var gpuPct: Double?
        var batteryPct: Int?
        var batteryStatus: String?  // Charging | Discharging | Not charging | Full
        var batteryCharging: Bool?
        var onAC: Bool?
        var batteryHealthPct: Double?
        var batteryCycles: Int?
        var batteryTimeRemainingMin: Double?
        var batteryTimeToFullMin: Double?
        /// The laptop's power draw: measured from the battery when unplugged, else chip + learned rest (wattsMeasured false).
        var watts: Double?
        var wattsMeasured: Bool?
        var tempC: Double?
        var fanPct: Double?
        var fanRpm: Int?
        var mem: Memory?
        var topCpu: [TopCPU]
        var topMem: [TopMem]
    }

    struct Memory: Codable, Equatable {
        var usedPct: Double
        /// PSI "some avg10", % (the panel's PRESSURE ring).
        var pressure: Double
        var psiAvg10: Double
        var appsGB: Double
        var kernelGB: Double
        var sharedGB: Double
        var cacheGB: Double
        var freeGB: Double
        var totalGB: Double
        var swapUsedGB: Double
        var swapTotalGB: Double
    }

    struct TopCPU: Codable, Equatable { var name: String; var pct: Double; var count: Int }
    struct TopMem: Codable, Equatable { var name: String; var gb: Double; var count: Int }
}

private func r1(_ v: Double) -> Double { (v * 10).rounded() / 10 }
private func r2(_ v: Double) -> Double { (v * 100).rounded() / 100 }

extension LiveState {
    @MainActor static func build(_ store: Store) -> LiveState {
        let s = store.snapshot
        let groups = s.groups
        // A runner runs one job; when GitHub still lists an older one as running there, its CPU goes to the newest.
        var current: [String: Job] = [:]
        for j in s.jobs where j.isRunning {
            guard let rn = j.runnerName else { continue }
            if let c = current[rn], (c.startedAt ?? .distantPast) >= (j.startedAt ?? .distantPast) { continue }
            current[rn] = j
        }
        func job(_ j: Job, _ bucket: Bucket) -> JobState {
            let cpu = j.runnerName.flatMap { current[$0]?.id == j.id ? store.cpu[$0] : nil }.map(r1)
            let step = j.steps
            return JobState(
                id: j.id, status: j.isRunning ? "running" : "queued", rawStatus: j.status, group: bucket.key,
                name: j.name, repo: j.repoShort, repoFull: j.repo, workflow: j.workflow,
                runNumber: j.runNumber, runAttempt: j.runAttempt, branch: j.branch, actor: j.actor, event: j.event,
                commitTitle: j.commitTitle, runner: j.runnerName, labels: j.labels, cpuCores: cpu,
                createdAt: j.createdAt?.timeIntervalSince1970, startedAt: j.startedAt?.timeIntervalSince1970,
                stepIndex: step.flatMap { $0.current == nil ? nil : min($0.done + 1, $0.total) },
                stepCount: step?.total, stepName: step?.current.map(tidyStep),
                prNumber: j.prNumbers.first, prNumbers: j.prNumbers,
                threadTitle: j.t3?.title, threadUrl: j.t3?.url.absoluteString, threadVia: j.t3?.via,
                lowPriority: store.priorities.effective(j) == .low, htmlUrl: j.url?.absoluteString,
                expectedSec: j.isRunning ? store.estimate(j).map { r1($0.expected) } : nil)
        }
        var out: [String: Group] = [:]
        for b in Bucket.allCases {
            let g = groups.first { $0.bucket == b }
            let runners = (g?.runners ?? []).map { r in
                RunnerState(name: r.name, status: !r.online ? "offline" : r.busy ? "busy" : "idle",
                            cpuCores: store.cpu[r.name].map(r1))
            }
            out[b.key] = Group(
                title: b.rawValue, queuedCount: g?.queued.count ?? 0, runningCount: g?.running.count ?? 0,
                cpuCores: (g?.runners.isEmpty ?? true) ? nil : r1(store.cpu(for: g!.runners)),
                oldestWaitSec: g?.longestWait.map { $0.rounded() },
                runners: runners,
                jobs: (g?.queued ?? []).map { job($0, b) } + (g?.running ?? []).map { job($0, b) })
        }
        let top = out.values.flatMap(\.jobs).filter { $0.status == "running" && ($0.cpuCores ?? 0) > 0 }
            .sorted { ($0.cpuCores ?? 0) > ($1.cpuCores ?? 0) }
        return LiveState(
            updatedAt: (store.updated ?? Date()).timeIntervalSince1970.rounded(), reposCount: s.repoCount,
            apiRemaining: s.rateRemaining, apiLimit: s.rateLimit, macCores: hostCoreCount, error: store.error,
            groupOrder: Bucket.allCases.map(\.key), groups: out, topJobs: top,
            laptop: laptop(store, harrisonRunners: groups.first { $0.bucket == .harrison }?.runners ?? []),
            mac: store.mac.map { m in
                let ci = min(m.busy, store.cpu(for: s.runners.filter { Bucket.forRunner($0) == .mac || Bucket.forRunner($0) == .linux }))
                return Mac(totalCpuCores: r1(m.busy), ciCpuCores: r1(ci), otherCpuCores: r1(max(0, m.busy - ci)),
                           totalCoresCount: m.cpus,
                           topCpu: m.topCPU.map { TopCPU(name: $0.name, pct: r1(100 * $0.cores / max(1, m.cpus)), count: $0.count) },
                           topMem: m.topMem.map { TopMem(name: $0.name, gb: r2($0.bytes / 1e9), count: $0.count) })
            })
    }

    @MainActor private static func laptop(_ store: Store, harrisonRunners: [Runner]) -> Laptop? {
        guard Config.load().laptopHost != nil || store.laptopSeen != nil else { return nil }
        let l = store.laptop, s = store.laptopSensors
        let cpus = l?.cpus ?? laptopCoreCount
        let gb: (Double) -> Double = { r2($0 / 1e9) }
        let draw = s.flatMap(laptopDrawWatts)
        var health: Double?
        if let f = s?.energyFull, let d = s?.energyDesign, d > 0 { health = r1(100 * f / d) }
        var left: Double?, toFull: Double?
        if let s, let e = s.energyNow {
            if s.watts < -0.5 { left = (60 * e / -s.watts).rounded() }
            else if s.watts > 0.5, let f = s.energyFull { toFull = (60 * max(0, f - e) / s.watts).rounded() }
        }
        let mem = s?.memory.map { m in
            Memory(usedPct: r1(100 * m.usedFraction), pressure: r1(m.pressure), psiAvg10: r1(m.pressure),
                   appsGB: gb(m.apps), kernelGB: gb(m.kernel), sharedGB: gb(m.shared), cacheGB: gb(m.cache),
                   freeGB: gb(m.free), totalGB: gb(m.total), swapUsedGB: gb(m.swapUsed), swapTotalGB: gb(m.swapTotal))
        }
        return Laptop(
            online: l != nil, lastSeenAt: store.laptopSeen?.timeIntervalSince1970.rounded(),
            totalCpuCores: l.map { r1($0.busy) }, ciCpuCores: l == nil ? nil : r1(store.cpu(for: harrisonRunners)),
            totalCoresCount: cpus, gpuPct: s?.gpuBusy.map { $0.rounded() },
            batteryPct: s?.battery, batteryStatus: s?.status, batteryCharging: s.map { $0.status == "Charging" },
            onAC: s?.onAC, batteryHealthPct: health, batteryCycles: s?.cycles,
            batteryTimeRemainingMin: left, batteryTimeToFullMin: toFull,
            watts: draw.map { r1($0.watts) }, wattsMeasured: draw?.measured,
            tempC: s?.tempC.map { $0.rounded() },
            fanPct: s?.fanRPM.map { min(100, 100 * Double($0) / Double(laptopFanMaxRPM())).rounded() }, fanRpm: s?.fanRPM,
            mem: mem,
            topCpu: (s?.topCPU ?? []).prefix(6).map { TopCPU(name: $0.name, pct: r1(100 * $0.cores / max(1, cpus)), count: $0.count) },
            topMem: (s?.memory?.top ?? []).prefix(6).map { TopMem(name: $0.name, gb: gb($0.bytes), count: $0.count) })
    }
}

/// Writes latest.json when the state changed (ignoring updatedAt).
@MainActor final class LiveStateWriter {
    private var last: LiveState?
    private let url = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("CIQueueBar/latest.json")

    func write(_ store: Store) {
        let state = LiveState.build(store)
        if var prev = last {
            prev.updatedAt = state.updatedAt
            if prev == state { return }
        }
        last = state
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys]
        guard let data = try? enc.encode(state) else { return }
        try? data.write(to: url, options: .atomic)
    }
}

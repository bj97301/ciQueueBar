import Foundation

/// How long one successful job took, for estimating how far along a running copy of it is.
struct RunTime: Codable {
    /// GitHub job id (dedupe).
    let id: Int
    /// "repo|workflow|job".
    let k: String
    /// Bucket key of the machine it ran on (mac, linux, harrison…).
    let b: String
    /// Seconds from start to finish.
    let d: Double
    /// When it finished (unix time).
    let at: Double
    /// How busy that machine was during the run (fraction of its cores), from the CPU history; nil when unknown.
    var load: Double?
}

/// A finished job as seen in GitHub's responses, before it's classified and stored.
struct FinishedJob: Sendable {
    let id: Int
    let repo: String
    let workflow: String
    let name: String
    let labels: [String]
    let runnerName: String?
    let started: Date
    let completed: Date
}

/// Expected length of a running job and what it's based on.
struct Estimate {
    /// Typical length, adjusted for how busy the machine is now.
    let expected: Double
    /// Median length of recent successful runs.
    let typical: Double
    let runs: Int
    /// The runs were on the same kind of machine (else any machine).
    let sameMachine: Bool
    let usualLoad: Double?
    let loadNow: Double?
    let factor: Double
}

func jobKey(repo: String, workflow: String, name: String) -> String {
    "\(repo.split(separator: "/").last.map(String.init) ?? repo)|\(workflow)|\(name)"
}

/// Successful job durations, kept in ~/Library/Application Support/CIQueueBar/durations.json (the last 40 per job;
/// written only when a new one arrives).
/// Used from the main actor only (Store).
final class Durations {
    private(set) var items: [RunTime] = []
    private var ids = Set<Int>()
    private let url: URL
    /// When each repo|workflow was last backfilled from GitHub (in memory: once per launch, then every 6 h).
    private var backfilledAt: [String: Date] = [:]

    init() {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("CIQueueBar", isDirectory: true)
        url = dir.appendingPathComponent("durations.json")
        if let data = try? Data(contentsOf: url), let saved = try? JSONDecoder().decode([RunTime].self, from: data) {
            items = saved
            ids = Set(saved.map(\.id))
        }
    }

    /// Adds new runs (ignoring ones already stored); saves only if something was added.
    func add(_ new: [RunTime]) {
        let fresh = new.filter { ids.insert($0.id).inserted }
        guard !fresh.isEmpty else { return }
        items += fresh
        // Keep the newest 40 per job.
        var kept: [RunTime] = []
        for (_, runs) in Dictionary(grouping: items, by: \.k) {
            kept += runs.sorted { $0.at > $1.at }.prefix(40)
        }
        items = kept.sorted { $0.at < $1.at }
        ids = Set(items.map(\.id))
        if let data = try? JSONEncoder().encode(items) { try? data.write(to: url, options: .atomic) }
    }

    func count(_ key: String) -> Int { items.lazy.filter { $0.k == key }.count }

    /// repo|workflow pairs worth fetching history for: running jobs with fewer than 3 runs on record, not tried in 6 h.
    func needsBackfill(_ key: String, repo: String, workflow: String) -> Bool {
        guard count(key) < 3 else { return false }
        let w = repo + "|" + workflow
        if let at = backfilledAt[w], Date().timeIntervalSince(at) < 6 * 3600 { return false }
        return true
    }

    func markBackfilled(repo: String, workflow: String) { backfilledAt[repo + "|" + workflow] = Date() }

    /// Median of the last 10 successful runs on the same kind of machine (or on any, if fewer than 2 there), scaled by
    /// how busy the machine is now against how busy it usually was during those runs: (1 + now) / (1 + usual), kept
    /// between 0.75 and 1.6.
    func estimate(key: String, bucket: String, loadNow: Double?) -> Estimate? {
        let all = items.filter { $0.k == key }
        let same = all.filter { $0.b == bucket }
        let pool = same.count >= 2 ? same : all
        guard pool.count >= 2 else { return nil }
        let recent = Array(pool.sorted { $0.at > $1.at }.prefix(10))
        let typical = median(recent.map(\.d))
        let loads = recent.compactMap(\.load)
        let usual = loads.isEmpty ? nil : median(loads)
        var factor = 1.0
        if let u = usual, let n = loadNow { factor = min(1.6, max(0.75, (1 + n) / (1 + u))) }
        return Estimate(expected: typical * factor, typical: typical, runs: recent.count, sameMachine: pool.count == same.count,
                        usualLoad: usual, loadNow: loadNow, factor: factor)
    }

    private func median(_ v: [Double]) -> Double {
        let s = v.sorted()
        return s.count % 2 == 1 ? s[s.count / 2] : (s[s.count / 2 - 1] + s[s.count / 2]) / 2
    }
}

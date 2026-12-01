import Foundation

struct StepProgress: Hashable {
    let done: Int
    let total: Int
    let current: String?
}

struct Job: Hashable, Identifiable {
    let id: Int
    let repo: String
    let workflow: String
    let name: String
    let status: String          // queued | in_progress | waiting | pending
    let labels: [String]
    let url: URL?
    let createdAt: Date?
    let startedAt: Date?
    let runnerName: String?
    let runNumber: Int?
    let runAttempt: Int?
    let branch: String?
    let event: String?
    let actor: String?
    let commitTitle: String?
    let steps: StepProgress?
    /// PR numbers tied to the run: its pull_requests plus "Merge pull request #N" in the commit title.
    var prNumbers: [Int] = []
    /// T3 Code thread that most likely started it.
    var t3: T3Link? = nil

    var isRunning: Bool { status == "in_progress" }
    var repoShort: String { repo.split(separator: "/").last.map(String.init) ?? repo }
}

struct Runner: Hashable, Identifiable {
    var id: String { owner + "/" + name }
    let owner: String
    let name: String
    let os: String
    let online: Bool
    let busy: Bool
    let labels: [String]
}

enum Bucket: String, CaseIterable, Identifiable {
    case mac = "Mac (command center)"
    case linux = "Linux VM on the Mac"
    case harrison = "Linux box (Harrison's laptop)"
    case blacksmith = "Blacksmith"
    case github = "GitHub-hosted"
    case other = "Other"

    var id: String { rawValue }
    /// Stable key used in the history file.
    var key: String { String(describing: self) }

    var short: String {
        switch self {
        case .mac: return "Mac"
        case .linux: return "Lnx"
        case .harrison: return "Hrs"
        case .blacksmith: return "BS"
        case .github: return "GH"
        case .other: return "?"
        }
    }

    var symbol: String {
        switch self {
        case .mac: return "desktopcomputer"
        case .linux: return "server.rack"
        case .harrison: return "laptopcomputer"
        case .blacksmith: return "hammer.fill"
        case .github: return "cloud.fill"
        case .other: return "questionmark.circle"
        }
    }

    /// Harrison's ThinkPad runners: named harrison-thinkpad-N and labelled harrison-laptop.
    static func isHarrison(name: String, labels: [String] = []) -> Bool {
        name.lowercased().hasPrefix("harrison-thinkpad") || labels.contains { $0.lowercased() == "harrison-laptop" }
    }

    static func forRunner(_ r: Runner) -> Bucket {
        if isHarrison(name: r.name, labels: r.labels) { return .harrison }
        let os = r.os.lowercased()
        if os.contains("mac") { return .mac }
        if os.contains("linux") { return .linux }
        return .other
    }

    /// Classify a job by its `runs-on` labels. Known self-hosted runners win, then label heuristics.
    /// A job that already runs on a laptop runner is the laptop's; a queued job is the laptop's only when it asks
    /// for the harrison-laptop label (otherwise it shares labels with the VM runners and counts as Linux).
    static func classify(_ labels: [String], runners: [Runner], runnerName: String? = nil) -> Bucket {
        let l = labels.map { $0.lowercased() }
        if let n = runnerName, isHarrison(name: n) { return .harrison }
        if l.contains(where: { $0.hasPrefix("blacksmith") }) { return .blacksmith }
        if l.contains("harrison-laptop") { return .harrison }
        let want = Set(l)
        if !want.isEmpty, let r = runners.first(where: { forRunner($0) != .harrison && want.isSubset(of: Set($0.labels.map { $0.lowercased() })) }) {
            return forRunner(r)
        }
        if l.contains(where: { $0.hasPrefix("ubuntu-") || $0.hasPrefix("windows-") || $0.hasPrefix("macos-") || $0 == "ubuntu-latest" }) {
            return .github
        }
        if l.contains(where: { $0.contains("mac") || $0 == "osx" }) { return .mac }
        if l.contains(where: { $0.contains("linux") }) { return .linux }
        if l.contains("self-hosted") { return .other }
        return .other
    }
}

struct Config: Decodable {
    /// Explicit "owner/repo" list. When empty, repos pushed within `recentDays` are scanned.
    var repos: [String]?
    var recentDays: Double?
    var maxRepos: Int?
    var refreshSeconds: Double?
    /// ssh arguments for Linux runner hosts, e.g. [["-F", "~/.ssh/vm.config", "my-vm"]].
    /// CPU per job is read from each runner's systemd service (actions.runner.*).
    var sshCpuHosts: [[String]]?
    /// The sshCpuHosts entry that is Harrison's laptop (same arguments). Its whole-machine CPU is recorded too,
    /// and it gets its own menu bar item. Unreachable (off or asleep) is normal for it.
    var laptopHost: [String]?
    /// Hours of history to rebuild from GitHub on first launch (0 disables).
    var backfillHours: Double?
    /// Panel text size multiplier (default 2).
    var textScale: Double?
    /// Section columns: 1 or 2 (default: 2 when the screen is wide enough).
    var columns: Int?
    /// T3 Code state database (default ~/.t3/userdata/statev2.sqlite).
    var t3StateDb: String?

    /// First ssh host that isn't the laptop: the Linux VM, where runner CPUWeight changes are sent.
    var vmHost: [String]? { sshCpuHosts?.first { $0 != laptopHost } }

    static var directory: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config/ciqueuebar")
    }

    static func load() -> Config {
        guard let data = try? Data(contentsOf: directory.appendingPathComponent("config.json")),
              let c = try? JSONDecoder().decode(Config.self, from: data) else { return Config() }
        return c
    }
}

struct Snapshot {
    var jobs: [Job] = []
    var runners: [Runner] = []
    var repoCount = 0
    var rateRemaining: Int?
    var rateLimit: Int?
}

struct BucketGroup: Identifiable {
    var id: String { bucket.id }
    let bucket: Bucket
    let queued: [Job]
    let running: [Job]
    let runners: [Runner]

    var longestWait: TimeInterval? {
        queued.compactMap(\.createdAt).min().map { Date().timeIntervalSince($0) }
    }
}

extension Snapshot {
    var groups: [BucketGroup] {
        Bucket.allCases.compactMap { b in
            let js = jobs.filter { Bucket.classify($0.labels, runners: runners, runnerName: $0.runnerName) == b }
            let rs = runners.filter { Bucket.forRunner($0) == b }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            guard !js.isEmpty || !rs.isEmpty else { return nil }
            return BucketGroup(
                bucket: b,
                queued: js.filter { !$0.isRunning }.sorted { ($0.createdAt ?? .distantPast) < ($1.createdAt ?? .distantPast) },
                running: js.filter(\.isRunning).sorted { ($0.startedAt ?? .distantPast) < ($1.startedAt ?? .distantPast) },
                runners: rs)
        }
    }
}

func shortDuration(_ t: TimeInterval) -> String {
    let s = max(0, Int(t))
    if s < 60 { return "\(s)s" }
    let m = s / 60
    if m < 60 { return "\(m)m" }
    return "\(m / 60)h \(m % 60)m"
}

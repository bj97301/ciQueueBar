import Foundation
import SwiftUI
import Darwin

/// CPU priority for a running self-hosted job. Jobs can only be lowered, never raised above how they run now.
/// It changes the job's share of the CPU, not its place in GitHub's queue (GitHub doesn't allow reordering).
enum Priority: Int, CaseIterable, Identifiable {
    case normal = 0, low = -1
    var id: Int { rawValue }
    var label: String { self == .low ? "Low" : "Normal" }
    var symbol: String { self == .low ? "arrow.down.circle.fill" : "circle" }
    var color: Color { self == .low ? .orange : .secondary }
}

/// Job and repo priorities chosen from the panel, saved in UserDefaults. A job's own choice wins over its repo's.
struct Priorities {
    var jobs: [Int: Priority] = [:]
    var repos: [String: Priority] = [:]

    static func load() -> Priorities {
        let d = UserDefaults.standard
        var p = Priorities()
        for (k, v) in d.dictionary(forKey: "jobPriority") as? [String: Int] ?? [:] {
            if let id = Int(k), let pr = Priority(rawValue: v) { p.jobs[id] = pr }
        }
        for (k, v) in d.dictionary(forKey: "repoPriority") as? [String: Int] ?? [:] {
            if let pr = Priority(rawValue: v) { p.repos[k] = pr }
        }
        return p
    }

    func save() {
        let d = UserDefaults.standard
        d.set(Dictionary(uniqueKeysWithValues: jobs.map { (String($0.key), $0.value.rawValue) }), forKey: "jobPriority")
        d.set(repos.mapValues(\.rawValue), forKey: "repoPriority")
    }

    func job(_ j: Job) -> Priority? { jobs[j.id] }
    func repo(_ repo: String) -> Priority? { repos[repo.lowercased()] }
    func effective(_ j: Job) -> Priority { jobs[j.id] ?? repos[j.repo.lowercased()] ?? .normal }

    mutating func set(job j: Job, _ p: Priority?) { jobs[j.id] = p == .normal && repo(j.repo) == nil ? nil : p }
    mutating func set(repo: String, _ p: Priority?) { repos[repo.lowercased()] = p == .normal ? nil : p }

    /// Forget choices for jobs that have finished (no longer queued or running).
    mutating func prune(live: Set<Int>) -> Bool {
        let before = jobs.count
        jobs = jobs.filter { live.contains($0.key) }
        return jobs.count != before
    }
}

/// Applies priorities to running jobs every CPU sample.
/// - Linux VM runners: Low sets the runner's systemd CPUWeight to 10 over ssh; Normal goes back to the job hook's
///   default (1000 for truMoto, 100 otherwise).
/// - Mac runners: Low puts the job's processes (and its simulator) in macOS background mode, which keeps them on
///   the efficiency cores and throttles their disk access. Normal takes them out again.
final class PriorityApplier: @unchecked Sendable {
    private let lock = NSLock()
    private var backgrounded = Set<Int32>()
    /// The first pass after launch clears background mode everywhere it isn't wanted, since a previous run of
    /// the app may have set it.
    private var sweep = true
    private var linuxApplied: [String: (job: Int, weight: Int)] = [:]
    /// - mac: runner name -> desired priority, for local runners with a running job.
    /// - linux: runner name -> (job id, repo, desired priority, systemd unit), for Linux runners with a running job.
    func apply(mac: [String: Priority], macPids: [String: [Int32]], nice: [Int32: Int],
               linux: [String: (job: Int, repo: String, priority: Priority, unit: String)], sshHost: [String]?) {
        lock.lock(); defer { lock.unlock() }
        applyMac(mac, macPids, nice)
        if let sshHost { applyLinux(linux, sshHost) }
    }

    private func applyMac(_ want: [String: Priority], _ pids: [String: [Int32]], _ nice: [Int32: Int]) {
        let alive = Set(nice.keys)
        backgrounded.formIntersection(alive)
        for (runner, list) in pids {
            let p = want[runner] ?? .normal
            for pid in list {
                if p == .low {
                    if setpriority(PRIO_DARWIN_PROCESS, id_t(pid), PRIO_DARWIN_BG) == 0 { backgrounded.insert(pid) }
                } else if backgrounded.contains(pid) || sweep {
                    _ = setpriority(PRIO_DARWIN_PROCESS, id_t(pid), 0)
                    backgrounded.remove(pid)
                }
            }
        }
        sweep = false
    }

    private func applyLinux(_ want: [String: (job: Int, repo: String, priority: Priority, unit: String)], _ host: [String]) {
        var cmds: [String] = []
        var next = linuxApplied
        for (runner, w) in want {
            let hookDefault = w.repo.lowercased() == "electro-and-co/trumoto" ? 1000 : 100
            let weight = w.priority == .low ? 10 : hookDefault
            if let prev = linuxApplied[runner], prev.job == w.job, prev.weight == weight { continue }
            // The job hook already set the default when the job started; only touch it when it differs or we changed it.
            if weight == hookDefault, linuxApplied[runner] == nil { continue }
            cmds.append("sudo -n systemctl set-property --runtime '\(w.unit)' CPUWeight=\(weight) || echo failed \(runner)")
            next[runner] = (w.job, weight)
        }
        for runner in linuxApplied.keys where want[runner] == nil { next[runner] = nil }   // job ended; the hook reset it
        guard !cmds.isEmpty else { linuxApplied = next; return }
        let args = ["-o", "BatchMode=yes", "-o", "ConnectTimeout=3"] + host.map { ($0 as NSString).expandingTildeInPath }
            + [cmds.joined(separator: "; ")]
        if let out = run("/usr/bin/ssh", args, timeout: 8) {
            linuxApplied = next   // a unit missing on this host is reported once, not retried
            debugLog("priority: \(cmds.joined(separator: "; ")) \(out.trimmingCharacters(in: .whitespacesAndNewlines))")
        } else {
            debugLog("priority: ssh failed for \(cmds.count) change(s); will retry")
        }
    }

    private func run(_ exe: String, _ args: [String], timeout: TimeInterval = 5) -> String? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: exe)
        p.arguments = args
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        p.standardInput = FileHandle.nullDevice
        do { try p.run() } catch { return nil }
        let killer = DispatchWorkItem { if p.isRunning { p.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: killer)
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        killer.cancel()
        return p.terminationStatus == 0 ? String(data: data, encoding: .utf8) ?? "" : nil
    }
}

/// Right-click menu for a self-hosted job: its own priority and its repo's.
struct PriorityMenu: ViewModifier {
    let job: Job
    @ObservedObject var store: Store

    func body(content: Content) -> some View {
        if job.labels.contains(where: { $0.lowercased() == "self-hosted" }) {
            content.contextMenu {
                let own = store.priorities.job(job)
                let repo = store.priorities.repo(job.repo)
                Section("This job (\(job.name))") {
                    ForEach(Priority.allCases) { p in
                        Button { store.setPriority(job: job, p) } label: {
                            check(p.label, (own ?? repo ?? .normal) == p, inherited: own == nil && repo == p && p != .normal)
                        }
                    }
                }
                Section("All \(job.repoShort) jobs") {
                    ForEach(Priority.allCases) { p in
                        Button { store.setPriority(repo: job.repo, p) } label: { check(p.label, (repo ?? .normal) == p) }
                    }
                }
                Section {
                    Text("Low gives a running job less CPU. Jobs are never raised above normal.")
                }
            }
        } else {
            content
        }
    }

    private func check(_ title: String, _ on: Bool, inherited: Bool = false) -> some View {
        on ? Label(title + (inherited ? " (from repo)" : ""), systemImage: "checkmark") : Label(title, systemImage: "")
    }
}

/// Small arrow next to a job with a non-normal priority.
struct PriorityBadge: View {
    let priority: Priority

    var body: some View {
        if priority != .normal {
            Image(systemName: priority.symbol).foregroundStyle(priority.color).font(.s(11))
                .help("\(priority.label) CPU priority (right-click to change)")
        }
    }
}

extension View {
    func priorityMenu(_ job: Job, _ store: Store) -> some View { modifier(PriorityMenu(job: job, store: store)) }
}

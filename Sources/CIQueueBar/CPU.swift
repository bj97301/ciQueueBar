import Foundation

/// Measures CPU per self-hosted runner, in cores (1.0 = one core fully busy).
/// - Local runners: sums `ps` CPU over each Runner.Worker process and its descendants, plus the iOS simulator
///   the job drives (matched by its UDID in the job's commands).
/// - Linux runners over ssh: delta of systemd CPUUsageNSec for each actions.runner.* service.
final class CPUSampler: @unchecked Sendable {
    private var rootNames: [String: String] = [:]
    private var linuxPrev: [String: (ns: UInt64, at: Date)] = [:]
    /// Previous /proc/stat reading of the laptop (busy and total jiffies).
    private var laptopPrev: (busy: UInt64, total: UInt64)?
    /// Whole-laptop CPU from the last sample: cores busy of `cpus`; nil when it didn't answer.
    private(set) var laptop: (busy: Double, cpus: Double)?
    private let lock = NSLock()
    /// Guards linuxPrev / laptop state, which hosts update concurrently.
    private let hostLock = NSLock()
    /// From the last sample: process ids per local runner (job tree, its simulator, detached leftovers) and nice values.
    private(set) var localPids: [String: [Int32]] = [:]
    private(set) var niceValues: [Int32: Int] = [:]

    func lastLocal() -> (pids: [String: [Int32]], nice: [Int32: Int]) {
        lock.lock(); defer { lock.unlock() }
        return (localPids, niceValues)
    }

    func lastLaptop() -> (busy: Double, cpus: Double)? {
        hostLock.lock(); defer { hostLock.unlock() }
        return laptop
    }

    /// Hosts are sampled concurrently, so an unreachable one (the laptop, asleep) never delays the others.
    func sample(sshHosts: [[String]], laptopHost: [String]? = nil) -> [String: Double] {
        lock.lock(); defer { lock.unlock() }
        var out = localRunners()
        var results = [[String: Double]](repeating: [:], count: sshHosts.count)
        let resultLock = NSLock()
        DispatchQueue.concurrentPerform(iterations: sshHosts.count) { i in
            let r = linuxRunners(sshHosts[i], isLaptop: sshHosts[i] == laptopHost)
            resultLock.lock(); results[i] = r; resultLock.unlock()
        }
        for r in results { out.merge(r, uniquingKeysWith: +) }
        if laptopHost == nil || !sshHosts.contains(laptopHost!) { hostLock.lock(); laptop = nil; hostLock.unlock() }
        return out
    }

    private func localRunners() -> [String: Double] {
        guard let text = run("/bin/ps", ["-axo", "pid=,ppid=,pcpu=,nice=,command="]) else { return [:] }
        var children: [Int: [Int]] = [:]
        var cpu: [Int: Double] = [:]
        var workers: [(pid: Int, path: String)] = []
        var commands: [Int: String] = [:]
        var nice: [Int32: Int] = [:]
        for line in text.split(separator: "\n") {
            let f = line.split(separator: " ", maxSplits: 4, omittingEmptySubsequences: true)
            guard f.count == 5, let pid = Int(f[0]), let ppid = Int(f[1]), let c = Double(f[2]) else { continue }
            children[ppid, default: []].append(pid)
            cpu[pid] = c
            nice[Int32(pid)] = Int(f[3]) ?? 0
            let cmd = String(f[4])
            commands[pid] = cmd
            if let r = cmd.range(of: "/Runner.Worker") { workers.append((pid, String(cmd[..<r.lowerBound]))) }
        }
        var result: [String: Double] = [:]
        var counted = Set<Int>()
        var pids: [String: [Int32]] = [:]
        // Booted iOS simulators: launchd_sim .../CoreSimulator/Devices/<UDID>/... runs the simulator's processes
        // outside the job's process tree, so a job's simulator is matched by its UDID showing up in the job's
        // commands (xcodebuild -destination id=<UDID>, simctl ... <UDID>).
        var simulators: [String: Int] = [:]   // UDID -> launchd_sim pid
        for (pid, cmd) in commands where cmd.hasPrefix("launchd_sim ") {
            if let r = cmd.range(of: "/CoreSimulator/Devices/") {
                let udid = cmd[r.upperBound...].prefix { $0 != "/" }
                if udid.count == 36 { simulators[String(udid)] = pid }
            }
        }
        func treeCPU(_ root: Int, _ runner: String) -> Double {
            var total = 0.0, stack = [root]
            while let p = stack.popLast() {
                guard counted.insert(p).inserted else { continue }
                total += cpu[p] ?? 0; stack += children[p] ?? []
                pids[runner, default: []].append(Int32(p))
            }
            return total
        }
        for w in workers {
            // <root>/bin.x.y.z/Runner.Worker -> runner name from <root>/.runner
            let root = URL(fileURLWithPath: w.path).deletingLastPathComponent().path
            let name = runnerName(root: root)
            var tree: [Int] = [], stack = [w.pid]
            while let p = stack.popLast() { tree.append(p); stack += children[p] ?? [] }
            var total = treeCPU(w.pid, name)
            for (udid, simPid) in simulators where !counted.contains(simPid)
                && tree.contains(where: { commands[$0]?.contains(udid) == true }) {
                total += treeCPU(simPid, name)
            }
            result[name, default: 0] += total / 100
        }
        // Detached leftovers (daemons a job started) still live under the slot's folder: .../slots/<runner>/...
        for (pid, cmd) in commands where !counted.contains(pid) && (cpu[pid] ?? 0) > 0 {
            guard let r = cmd.range(of: "/slots/") else { continue }
            let name = cmd[r.upperBound...].prefix { $0 != "/" && $0 != " " }
            if !name.isEmpty, !cmd.contains("Runner.Listener") {
                result[String(name), default: 0] += (cpu[pid] ?? 0) / 100
                pids[String(name), default: []].append(Int32(pid))
            }
        }
        localPids = pids
        niceValues = nice
        return result
    }

    private func runnerName(root: String) -> String {
        if let n = rootNames[root] { return n }
        var name = URL(fileURLWithPath: root).lastPathComponent
        if var data = FileManager.default.contents(atPath: root + "/.runner") {
            if data.starts(with: [0xEF, 0xBB, 0xBF]) { data = data.dropFirst(3) }
            if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let n = obj["agentName"] as? String { name = n }
        }
        rootNames[root] = name
        return name
    }

    private func linuxRunners(_ host: [String], isLaptop: Bool) -> [String: Double] {
        // The laptop also reports its total CPU (/proc/stat) and core count in the same ssh call.
        let probe = isLaptop ? "head -1 /proc/stat; echo cpus=$(nproc); echo; " : ""
        let args = ["-o", "BatchMode=yes", "-o", "ConnectTimeout=3", "-o", "ServerAliveInterval=2", "-o", "ServerAliveCountMax=1"]
            + host.map { ($0 as NSString).expandingTildeInPath }
            + [probe + "systemctl show -p Id -p CPUUsageNSec 'actions.runner.*'"]
        guard let text = run("/usr/bin/ssh", args, timeout: 7) else {
            if isLaptop { hostLock.lock(); laptop = nil; hostLock.unlock() }
            return [:]
        }
        hostLock.lock(); defer { hostLock.unlock() }
        let now = Date()
        var result: [String: Double] = [:]
        for block in text.components(separatedBy: "\n\n") {
            var id: String?, ns: UInt64?
            for l in block.split(separator: "\n") {
                if l.hasPrefix("Id=") { id = String(l.dropFirst(3)) }
                if l.hasPrefix("CPUUsageNSec=") { ns = UInt64(l.dropFirst(13)) }
                if isLaptop, l.hasPrefix("cpu ") { updateLaptop(stat: l, block: block) }
            }
            // actions.runner.<owner>.<runner-name>.service
            guard var id, let ns, id.hasPrefix("actions.runner."), id.hasSuffix(".service") else { continue }
            id = String(id.dropFirst("actions.runner.".count).dropLast(".service".count))
            guard let dot = id.firstIndex(of: ".") else { continue }
            let name = String(id[id.index(after: dot)...])
            if let prev = linuxPrev[name], ns >= prev.ns {
                let dt = now.timeIntervalSince(prev.at)
                if dt > 0.5 { result[name] = Double(ns - prev.ns) / 1e9 / dt }
            }
            linuxPrev[name] = (ns, now)
        }
        return result
    }

    /// "cpu user nice system idle iowait irq softirq steal …" jiffies -> cores busy since the previous reading.
    private func updateLaptop(stat: Substring, block: String) {
        let f = stat.split(separator: " ").dropFirst().prefix(8).compactMap { UInt64($0) }
        guard f.count == 8,
              let cpus = block.split(separator: "\n").first(where: { $0.hasPrefix("cpus=") }).flatMap({ Double($0.dropFirst(5)) })
        else { return }
        let total = f.reduce(0, +), busy = total - f[3] - f[4]   // not idle, not iowait
        if let p = laptopPrev, total > p.total, busy >= p.busy {
            laptop = (Double(busy - p.busy) / Double(total - p.total) * cpus, cpus)
        } else {
            laptop = nil   // first reading (or the laptop rebooted): nothing to compare with yet
        }
        laptopPrev = (busy, total)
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
        return p.terminationStatus == 0 ? String(data: data, encoding: .utf8) : nil
    }
}

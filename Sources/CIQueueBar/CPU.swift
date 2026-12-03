import Foundation

/// Measures CPU per self-hosted runner, in cores (1.0 = one core fully busy).
/// - Local runners: sums `ps` CPU over each Runner.Worker process and its descendants, plus the iOS simulator
///   the job drives (matched by its UDID in the job's commands).
/// - Linux runners over ssh: delta of systemd CPUUsageNSec for each actions.runner.* service.
/// Harrison's laptop's battery, charge rate, CPU temperature and fan, read in the same ssh call as its CPU.
struct LaptopSensors: Sendable {
    var battery: Int
    /// "Charging", "Discharging", "Not charging" (plugged in, held at its charge limit) or "Full".
    var status: String
    var onAC: Bool
    /// Into the battery (+) or out of it (-), as Harrison's own battery-watts indicator shows. The laptop has no sensor
    /// for the adapter's total input.
    var watts: Double
    /// CPU temperature (k10temp Tctl), °C.
    var tempC: Double?
    var fanRPM: Int?
    var memory: LaptopMemory?
    /// Battery detail: charge cycles, energy now / full / when new (Wh), volts, charge limit (%).
    var cycles: Int?
    var energyNow: Double?
    var energyFull: Double?
    var energyDesign: Double?
    var volts: Double?
    var chargeLimit: Int?
    /// ThinkPad fan mode ("auto", "full-speed", 0-7).
    var fanLevel: String?
    /// Every temperature sensor worth showing, °C: CPU (Tctl), ThinkPad CPU, GPU, SSD, RAM, motherboard (ACPI).
    var temps: [(name: String, c: Double)] = []
    /// GPU (Radeon 660M): load %, video memory used / total (bytes), temperature °C, clock MHz.
    var gpuBusy: Double?
    var vramUsed: Double?
    var vramTotal: Double?
    var gpuTemp: Double?
    var gpuMHz: Double?
    /// The whole chip's (CPU + GPU) power draw from amdgpu, W.
    var apuWatts: Double?
    /// Biggest programs by CPU over the last sample (cores), summed over processes with the same name (count).
    var topCPU: [(name: String, cores: Double, count: Int)] = []
}

/// Harrison's laptop's memory from /proc/meminfo, /proc/pressure/memory and ps, in bytes.
struct LaptopMemory: Sendable {
    var total: Double
    var available: Double
    var free: Double
    /// Programs' own memory (AnonPages), like macOS's "App".
    var apps: Double
    /// Kernel memory (Slab + KernelStack + PageTables), like macOS's "Wired".
    var kernel: Double
    /// tmpfs and shared memory (Shmem).
    var shared: Double
    /// File cache the kernel gives back when programs need it (Buffers + Cached - Shmem).
    var cache: Double
    var swapTotal: Double
    var swapUsed: Double
    /// Share of the last 10 s some task waited on memory (PSI "some avg10"), %.
    var pressure: Double
    /// Biggest programs by memory, summed over processes with the same name.
    var top: [(name: String, bytes: Double, count: Int)]
    var usedFraction: Double { total > 0 ? (total - available) / total : 0 }
}

final class CPUSampler: @unchecked Sendable {
    private var rootNames: [String: String] = [:]
    private var linuxPrev: [String: (ns: UInt64, at: Date)] = [:]
    /// Previous /proc/stat reading of the laptop (busy and total jiffies).
    private var laptopPrev: (busy: UInt64, total: UInt64)?
    /// Whole-laptop CPU from the last sample: cores busy of `cpus`; nil when it didn't answer.
    private(set) var laptop: (busy: Double, cpus: Double)?
    private(set) var laptopSensors: LaptopSensors?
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

    func lastLaptopSensors() -> LaptopSensors? {
        hostLock.lock(); defer { hostLock.unlock() }
        return laptopSensors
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
        // The laptop also reports its total CPU (/proc/stat), core count and sensors in the same ssh call. hwmon numbers
        // change between boots, so the CPU sensor (k10temp) and the fan (thinkpad) are found by name.
        let sensorProbe = "b=/sys/class/power_supply; echo \"sensors=$(cat $b/BAT0/capacity) $(cat $b/AC*/online | head -1) "
            + "$(cat $b/BAT0/power_now) $(cat $b/BAT0/status | tr ' ' _)\"; "
            + "echo \"batx=$(cat $b/BAT0/cycle_count) $(cat $b/BAT0/energy_now) $(cat $b/BAT0/energy_full) "
            + "$(cat $b/BAT0/energy_full_design) $(cat $b/BAT0/voltage_now) $(cat $b/BAT0/charge_control_end_threshold)\"; "
            + "for h in /sys/class/hwmon/hwmon*; do case $(cat $h/name) in k10temp) echo temp=$(cat $h/temp1_input);; "
            + "thinkpad) echo rpm=$(cat $h/fan1_input); echo t=ThinkPad_CPU $(cat $h/temp1_input);; "
            + "nvme) echo t=SSD $(cat $h/temp1_input);; spd5118) echo t=RAM $(cat $h/temp1_input);; "
            + "acpitz) echo t=Motherboard $(cat $h/temp1_input);; "
            + "amdgpu) echo \"apu=$(cat $h/power1_input 2>/dev/null) $(cat $h/temp1_input) $(cat $h/freq1_input 2>/dev/null)\";; "
            + "esac; done; "
            + "echo \"fanlevel=$(awk '/^level/ {print $2}' /proc/acpi/ibm/fan 2>/dev/null)\"; "
            + "for d in /sys/class/drm/card*/device; do [ -f $d/gpu_busy_percent ] && echo \"gpu=$(cat $d/gpu_busy_percent) "
            + "$(cat $d/mem_info_vram_used) $(cat $d/mem_info_vram_total)\" && break; done; "
            + "cat /proc/[0-9]*/stat 2>/dev/null | sed 's/^/pst=/'; "
            + "grep -E '^(MemTotal|MemFree|MemAvailable|Buffers|Cached|Shmem|AnonPages|Slab|KernelStack|PageTables|SwapTotal|SwapFree):' /proc/meminfo; "
            + "echo \"psi=$(head -1 /proc/pressure/memory)\"; "
            + "ps -eo rss=,comm= | awk '{r=$1; $1=\"\"; k=substr($0,2); a[k]+=r; n[k]++} END {for (k in a) print \"proc=\" a[k] \" \" n[k] \" \" k}' | sort -t= -k2 -rn | head -6; "
        let probe = isLaptop ? "head -1 /proc/stat; echo cpus=$(nproc); " + sensorProbe + "echo; " : ""
        let args = ["-o", "BatchMode=yes", "-o", "ConnectTimeout=3", "-o", "ServerAliveInterval=2", "-o", "ServerAliveCountMax=1"]
            + host.map { ($0 as NSString).expandingTildeInPath }
            + [probe + "systemctl show -p Id -p CPUUsageNSec 'actions.runner.*'"]
        guard let text = run("/usr/bin/ssh", args, timeout: 7) else {
            if isLaptop { hostLock.lock(); laptop = nil; laptopSensors = nil; hostLock.unlock() }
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
                if isLaptop, l.hasPrefix("cpu ") { updateLaptop(stat: l, block: block); laptopSensors = sensors(block) }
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

    /// Parses "sensors=<battery %> <AC 1|0> <µW> <status>", "temp=<m°C>" and "rpm=<n>".
    /// Previous per-process CPU ticks on the laptop (pid -> utime + stime) and when they were read.
    private var procPrev: [Int: UInt64] = [:]
    private var procPrevAt: Date?

    /// Called with hostLock held.
    private func sensors(_ block: String) -> LaptopSensors? {
        var temp: Double?, rpm: Int?, out: LaptopSensors?
        var kb: [String: Double] = [:], pressure = 0.0, top: [(name: String, bytes: Double, count: Int)] = []
        var batx: [Double]?, temps: [(name: String, c: Double)] = [], apu: [Double]?, gpu: [Double]?, fanLevel: String?
        var ticks: [Int: (name: String, t: UInt64)] = [:]
        for l in block.split(separator: "\n") {
            if l.hasPrefix("pst=") {
                // "pid (comm) state ppid … utime stime …": comm may hold spaces, so split around its parentheses.
                guard let open = l.firstIndex(of: "("), let close = l.lastIndex(of: ")"),
                      let pid = Int(l[l.index(l.startIndex, offsetBy: 4)..<open].trimmingCharacters(in: .whitespaces)) else { continue }
                let f = l[l.index(after: close)...].split(separator: " ")
                guard f.count > 12, let u = UInt64(f[11]), let st = UInt64(f[12]) else { continue }
                ticks[pid] = (String(l[l.index(after: open)..<close]), u + st)
                continue
            }
            if l.hasPrefix("batx=") { batx = l.dropFirst(5).split(separator: " ").compactMap { Double($0) } }
            if l.hasPrefix("t=") {
                let f = l.dropFirst(2).split(separator: " ")
                if f.count == 2, let v = Double(f[1]), v > 0 { temps.append((f[0].replacingOccurrences(of: "_", with: " "), v / 1000)) }
            }
            if l.hasPrefix("apu=") { apu = l.dropFirst(4).split(separator: " ").map { Double($0) ?? -1 } }
            if l.hasPrefix("gpu=") { gpu = l.dropFirst(4).split(separator: " ").compactMap { Double($0) } }
            if l.hasPrefix("fanlevel=") { fanLevel = String(l.dropFirst(9)) }
            if let colon = l.firstIndex(of: ":"), l.hasSuffix(" kB"),
               let v = Double(l[l.index(after: colon)...].dropLast(3).trimmingCharacters(in: .whitespaces)) {
                kb[String(l[..<colon])] = v
            }
            if l.hasPrefix("psi=some"), let r = l.range(of: "avg10=") {
                pressure = Double(l[r.upperBound...].prefix { $0 != " " }) ?? 0
            }
            if l.hasPrefix("proc=") {
                let f = l.dropFirst(5).split(separator: " ", maxSplits: 2)
                if f.count == 3, let k = Double(f[0]), let n = Int(f[1]) { top.append((String(f[2]), k * 1024, n)) }
            }
            if l.hasPrefix("temp=") { temp = Double(l.dropFirst(5)).map { $0 / 1000 } }
            if l.hasPrefix("rpm=") { rpm = Int(l.dropFirst(4)) }
            if l.hasPrefix("sensors=") {
                let f = l.dropFirst(8).split(separator: " ")
                guard f.count == 4, let pct = Int(f[0]), let uw = Double(f[2]) else { continue }
                let status = f[3].replacingOccurrences(of: "_", with: " ")
                out = LaptopSensors(battery: pct, status: status, onAC: f[1] == "1",
                                    watts: (status == "Discharging" ? -1 : 1) * uw / 1e6, tempC: nil, fanRPM: nil)
            }
        }
        out?.tempC = temp
        out?.fanRPM = rpm
        out?.fanLevel = fanLevel.flatMap { $0.isEmpty ? nil : $0 }
        if let b = batx, b.count == 6 {
            out?.cycles = Int(b[0]); out?.energyNow = b[1] / 1e6; out?.energyFull = b[2] / 1e6
            out?.energyDesign = b[3] / 1e6; out?.volts = b[4] / 1e6; out?.chargeLimit = Int(b[5])
        }
        if let a = apu, a.count == 3 {
            out?.apuWatts = a[0] >= 0 ? a[0] / 1e6 : nil
            out?.gpuTemp = a[1] > 0 ? a[1] / 1000 : nil
            out?.gpuMHz = a[2] > 0 ? a[2] / 1e6 : nil
        }
        if let g = gpu, g.count == 3 { out?.gpuBusy = g[0]; out?.vramUsed = g[1]; out?.vramTotal = g[2] }
        if let t = temp { temps.insert(("CPU (Tctl)", t), at: 0) }
        if let t = out?.gpuTemp { temps.append(("GPU", t)) }
        out?.temps = temps
        // CPU per program since the previous sample, from each process's CPU ticks (100 per second).
        let now = Date()
        if let at = procPrevAt, now.timeIntervalSince(at) > 1 {
            let dt = now.timeIntervalSince(at)
            var byName: [String: (cores: Double, count: Int)] = [:]
            for (pid, p) in ticks {
                // A process that started since the last reading counts all its CPU time so far.
                let prev = procPrev[pid].flatMap { $0 <= p.t ? $0 : nil } ?? 0
                byName[p.name, default: (0, 0)].cores += Double(p.t - prev) / 100 / dt
                byName[p.name, default: (0, 0)].count += 1
            }
            out?.topCPU = byName.sorted { $0.value.cores > $1.value.cores }.prefix(6).map { ($0.key, $0.value.cores, $0.value.count) }
        }
        if !ticks.isEmpty { procPrev = ticks.mapValues(\.t); procPrevAt = now }
        if let total = kb["MemTotal"], let avail = kb["MemAvailable"] {
            let b = { (k: String) in (kb[k] ?? 0) * 1024 }
            out?.memory = LaptopMemory(
                total: total * 1024, available: avail * 1024, free: b("MemFree"), apps: b("AnonPages"),
                kernel: b("Slab") + b("KernelStack") + b("PageTables"), shared: b("Shmem"),
                cache: max(0, b("Buffers") + b("Cached") - b("Shmem")),
                swapTotal: b("SwapTotal"), swapUsed: b("SwapTotal") - b("SwapFree"), pressure: pressure, top: top)
        }
        return out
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

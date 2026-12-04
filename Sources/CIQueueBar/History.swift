import Foundation

/// One point in time: per bucket key -> [queued, running, cpuCores] (cpu -1 when unknown).
struct Sample: Codable {
    let t: Double
    let b: [String: [Double]]
    /// Mean CPU cores per runner since the previous sample (runners under 0.05 omitted).
    var c: [String: Double]? = nil
    /// Per bucket key: which jobs were queued / running.
    var j: [String: JobRefs]? = nil
    /// Mean CPU per running job since the previous sample.
    var u: [JobCPU]? = nil
    /// Harrison's laptop: mean cores busy on the whole machine (CI or not) since the previous sample;
    /// absent when it was unreachable (off, asleep) or on older samples.
    var h: Double? = nil
    /// This Mac: mean cores busy on the whole machine (every process, CI or not) since the previous sample.
    var m: Double? = nil
    /// Harrison's laptop: mean GPU load (%) since the previous sample; absent when unreachable.
    var g: Double? = nil
    /// Harrison's laptop, means since the previous sample: battery %, power used (W), CPU temperature (°C), fan %.
    var lb: Double? = nil
    var lw: Double? = nil
    var lt: Double? = nil
    var lf: Double? = nil
}

struct JobCPU: Codable {
    let r: String       // repo (short)
    let br: String?     // branch
    let w: String       // workflow
    let n: String       // job
    let rn: String      // runner
    let c: Double       // cores
    var t: String? = nil  // T3 thread title

    var text: String { "\(r) · \(br ?? "?") · \(w) / \(n)" + (t.map { "\nT3: \($0)" } ?? "") }
}

enum CPUGroup: String, CaseIterable, Identifiable {
    case repo = "Repo", branch = "Branch", workflow = "Workflow", job = "Job"
    var id: String { rawValue }
    var plural: String { self == .branch ? "branches" : rawValue.lowercased() + "s" }

    func key(r: String, br: String?, w: String, n: String) -> String {
        switch self {
        case .repo: return r
        case .branch: return "\(r) · \(br ?? "?")"
        case .workflow: return "\(r) · \(w)"
        case .job: return "\(r) · \(br ?? "?") · \(w) / \(n)"
        }
    }
    func key(_ j: JobCPU) -> String { key(r: j.r, br: j.br, w: j.w, n: j.n) }
}

struct GroupUsage: Identifiable {
    var id: String { name }
    let name: String
    let coreHours: Double
    let peak: Double
}

struct JobRef: Codable, Hashable {
    let r: String       // repo (short)
    let br: String?     // branch
    let w: String       // workflow
    let n: String       // job
    var t: String? = nil  // T3 thread title

    var text: String { [r, br, "\(w) / \(n)"].compactMap { $0 }.joined(separator: " · ") }
}

struct JobRefs: Codable {
    var q: [JobRef] = []
    var run: [JobRef] = []
}

struct RunnerCPUPoint: Identifiable {
    var id: String { runner + "\(date.timeIntervalSince1970)" }
    let date: Date
    let runner: String
    let label: String
    let cores: Double
    /// What the runner was doing (job) at that time, when known.
    var detail: String? = nil
}

enum Period: String, CaseIterable, Identifiable {
    case h1 = "1H", h6 = "6H", d1 = "1D", d7 = "7D", d30 = "30D"
    var id: String { rawValue }
    var seconds: TimeInterval {
        switch self {
        case .h1: return 3600
        case .h6: return 6 * 3600
        case .d1: return 86400
        case .d7: return 7 * 86400
        case .d30: return 30 * 86400
        }
    }
}

/// Start of the first of `count` time slices of `width` seconds ending with the one that holds `end`. Slices sit on
/// fixed clock boundaries (multiples of `width`), so a past slice always holds the same readings and its bar doesn't
/// change as time moves on; only the newest slice grows.
func alignedStart(end: Double, width: Double, count: Int) -> Double {
    (end / width).rounded(.down) * width - Double(count - 1) * width
}

struct Bin: Identifiable {
    var id: Date { date }
    let date: Date
    let queued: Double
    let running: Double
    let cpu: Double?
    /// Jobs at the busiest moment in the bin; nil when not recorded.
    let jobs: JobRefs?
}

/// Append-only JSON-lines history, kept for 30 days.
final class HistoryStore {
    private(set) var samples: [Sample] = []
    private let url: URL
    private let keep: TimeInterval = 31 * 86400

    init() {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("CIQueueBar", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        url = dir.appendingPathComponent("history.jsonl")
        load()
    }

    var isEmpty: Bool { samples.isEmpty }

    private func load() {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return }
        let dec = JSONDecoder()
        let cutoff = Date().timeIntervalSince1970 - keep
        let all = text.split(separator: "\n").compactMap { try? dec.decode(Sample.self, from: Data($0.utf8)) }
        samples = all.filter { $0.t >= cutoff }.sorted { $0.t < $1.t }
        // Prune (a full rewrite) only once lines are a day past the window, so relaunches don't rewrite ~9 MB each time.
        if let oldest = all.map(\.t).min(), oldest < cutoff - 86400 { rewrite() }
    }

    func append(_ s: Sample) {
        samples.append(s)
        guard let line = try? JSONEncoder().encode(s) else { return }
        if let h = try? FileHandle(forWritingTo: url) {
            h.seekToEndOfFile()
            h.write(line + Data("\n".utf8))
            try? h.close()
        } else {
            try? (line + Data("\n".utf8)).write(to: url)
        }
    }

    /// Adds reconstructed samples older than anything recorded.
    func merge(_ older: [Sample]) {
        let first = samples.first?.t ?? .infinity
        samples = (older.filter { $0.t < first } + samples).sorted { $0.t < $1.t }
        rewrite()
    }

    private func rewrite() {
        let enc = JSONEncoder()
        let data = samples.compactMap { try? enc.encode($0) }.reduce(into: Data()) { $0 += $1 + Data("\n".utf8) }
        try? data.write(to: url, options: .atomic)
    }

    /// Mean CPU per runner per bin, zero-filled so stacked areas line up. Only runners that used CPU are included.
    func runnerCPU(runners: [String], period: Period, count: Int = 120, now: Date = Date()) -> [RunnerCPUPoint] {
        let end = now.timeIntervalSince1970, width = period.seconds / Double(count)
        let start = alignedStart(end: end, width: width, count: count)
        var n = [Int](repeating: 0, count: count)
        var sums: [String: [Double]] = [:]
        var jobs: [String: [String?]] = [:]
        let wanted = Set(runners)
        for s in samples where s.t >= start && s.t <= end {
            guard let c = s.c else { continue }
            let i = min(count - 1, Int((s.t - start) / width))
            n[i] += 1
            for (r, v) in c where wanted.contains(r) { sums[r, default: [Double](repeating: 0, count: count)][i] += v }
            for u in s.u ?? [] where wanted.contains(u.rn) { jobs[u.rn, default: [String?](repeating: nil, count: count)][i] = u.text }
        }
        let active = sums.filter { $0.value.contains { $0 > 0 } }.keys.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        let labels = shortLabels(active)
        var out: [RunnerCPUPoint] = []
        for i in 0..<count where n[i] > 0 {
            let d = Date(timeIntervalSince1970: start + (Double(i) + 0.5) * width)
            for r in active {
                out.append(RunnerCPUPoint(date: d, runner: r, label: labels[r] ?? r, cores: sums[r]![i] / Double(n[i]),
                                          detail: jobs[r]?[i] ?? nil))
            }
        }
        return out
    }

    /// Harrison's laptop per bin: cores used by CI runners and by everything else (total minus CI), for bins where the
    /// laptop answered. Bins without a reading are zero, so offline reads as empty.
    func laptopCPU(runners: [String], period: Period, count: Int = 120, now: Date = Date()) -> [RunnerCPUPoint] {
        machineCPU(\.h, runners: runners, period: period, count: count, now: now,
                   other: "Harrison's other use", missing: "laptop unreachable (off or asleep)")
    }

    /// This Mac per bin: CI runner cores split into groups (Mac runners, Linux VM) and everything else (total minus CI).
    func macCPU(groups: [(label: String, runners: [String])], period: Period, count: Int = 120, now: Date = Date()) -> [RunnerCPUPoint] {
        let end = now.timeIntervalSince1970, width = period.seconds / Double(count)
        let start = alignedStart(end: end, width: width, count: count)
        var reads = [Int](repeating: 0, count: count)
        var total = [Double](repeating: 0, count: count)
        var ci = [[Double]](repeating: [Double](repeating: 0, count: count), count: groups.count)
        let sets = groups.map { Set($0.runners) }
        for s in samples where s.t >= start && s.t <= end {
            guard let m = s.m else { continue }
            let i = min(count - 1, Int((s.t - start) / width))
            reads[i] += 1
            total[i] += m
            for (r, v) in s.c ?? [:] { if let g = sets.firstIndex(where: { $0.contains(r) }) { ci[g][i] += v } }
        }
        var out: [RunnerCPUPoint] = []
        for i in 0..<count where reads[i] > 0 {
            let d = Date(timeIntervalSince1970: start + (Double(i) + 0.5) * width)
            let n = Double(reads[i]), t = total[i] / n
            var used = 0.0
            for (g, grp) in groups.enumerated() {
                let c = min(max(0, t - used), ci[g][i] / n)
                used += c
                out.append(RunnerCPUPoint(date: d, runner: grp.label, label: grp.label, cores: c))
            }
            out.append(RunnerCPUPoint(date: d, runner: "Other use", label: "Other use", cores: max(0, t - used)))
        }
        return out
    }

    private func machineCPU(_ key: KeyPath<Sample, Double?>, runners: [String], period: Period, count: Int, now: Date,
                            other: String, missing: String) -> [RunnerCPUPoint] {
        let end = now.timeIntervalSince1970, width = period.seconds / Double(count)
        let start = alignedStart(end: end, width: width, count: count)
        var n = [Int](repeating: 0, count: count), reads = n
        var ci = [Double](repeating: 0, count: count), total = ci
        let wanted = Set(runners)
        var seen = false
        for s in samples where s.t >= start && s.t <= end {
            let i = min(count - 1, Int((s.t - start) / width))
            n[i] += 1
            guard let h = s[keyPath: key] else { continue }
            seen = true
            reads[i] += 1
            total[i] += h
            for (r, v) in s.c ?? [:] where wanted.contains(r) { ci[i] += v }
        }
        guard seen else { return [] }
        var out: [RunnerCPUPoint] = []
        for i in 0..<count where n[i] > 0 {
            let d = Date(timeIntervalSince1970: start + (Double(i) + 0.5) * width)
            let t = reads[i] > 0 ? total[i] / Double(reads[i]) : 0
            let c = min(t, reads[i] > 0 ? ci[i] / Double(reads[i]) : 0)
            out.append(RunnerCPUPoint(date: d, runner: "CI jobs", label: "CI jobs", cores: c,
                                      detail: reads[i] == 0 ? missing : nil))
            out.append(RunnerCPUPoint(date: d, runner: other, label: "Other use", cores: max(0, t - c)))
        }
        return out
    }

    /// One laptop reading (battery, power, temperature, fan or GPU) averaged per bin, for bins that have it.
    func laptopSeries(_ key: KeyPath<Sample, Double?>, period: Period, count: Int = 90, now: Date = Date()) -> [(date: Date, value: Double)] {
        let end = now.timeIntervalSince1970, width = period.seconds / Double(count)
        let start = alignedStart(end: end, width: width, count: count)
        var sum = [Double](repeating: 0, count: count), n = [Int](repeating: 0, count: count)
        for s in samples where s.t >= start && s.t <= end {
            guard let v = s[keyPath: key] else { continue }
            let i = min(count - 1, Int((s.t - start) / width))
            sum[i] += v; n[i] += 1
        }
        return (0..<count).filter { n[$0] > 0 }.map {
            (Date(timeIntervalSince1970: start + (Double($0) + 0.5) * width), sum[$0] / Double(n[$0]))
        }
    }

    /// Harrison's laptop's GPU load (%) per bin, for bins where the laptop answered.
    func laptopGPU(period: Period, count: Int = 120, now: Date = Date()) -> [RunnerCPUPoint] {
        let end = now.timeIntervalSince1970, width = period.seconds / Double(count)
        let start = alignedStart(end: end, width: width, count: count)
        var n = [Int](repeating: 0, count: count), reads = n
        var sum = [Double](repeating: 0, count: count)
        var seen = false
        for s in samples where s.t >= start && s.t <= end {
            let i = min(count - 1, Int((s.t - start) / width))
            n[i] += 1
            guard let g = s.g else { continue }
            seen = true
            reads[i] += 1
            sum[i] += g
        }
        guard seen else { return [] }
        return (0..<count).filter { n[$0] > 0 }.map { i in
            RunnerCPUPoint(date: Date(timeIntervalSince1970: start + (Double(i) + 0.5) * width), runner: "GPU load",
                           label: "GPU load", cores: reads[i] > 0 ? sum[i] / Double(reads[i]) : 0,
                           detail: reads[i] == 0 ? "laptop unreachable (off or asleep)" : nil)
        }
    }

    /// When the laptop last answered, for the "offline" label.
    func laptopLastSeen() -> Date? {
        samples.last { $0.h != nil }.map { Date(timeIntervalSince1970: $0.t) }
    }

    /// CPU per repo / branch / workflow / job: stacked points for the top groups and a ranking by core-hours.
    func cpuByGroup(_ group: CPUGroup, period: Period, count: Int = 120, top: Int = 8, now: Date = Date())
        -> (points: [RunnerCPUPoint], ranking: [GroupUsage]) {
        let end = now.timeIntervalSince1970, width = period.seconds / Double(count)
        let start = alignedStart(end: end, width: width, count: count)
        let inRange = samples.filter { $0.t >= start && $0.t <= end && $0.c != nil }
        var n = [Int](repeating: 0, count: count)
        var sums: [String: [Double]] = [:]
        var totals: [String: Double] = [:], peaks: [String: Double] = [:]
        for (k, s) in inRange.enumerated() {
            let i = min(count - 1, Int((s.t - start) / width))
            n[i] += 1
            // Each sample covers the time until the next one (capped at 5 minutes).
            let dt = k + 1 < inRange.count ? min(300, inRange[k + 1].t - s.t) : 60
            var perKey: [String: Double] = [:]
            for u in s.u ?? [] { perKey[group.key(u), default: 0] += u.c }
            for (key, c) in perKey {
                sums[key, default: [Double](repeating: 0, count: count)][i] += c
                totals[key, default: 0] += c * dt / 3600
                peaks[key] = max(peaks[key] ?? 0, c)
            }
        }
        let ranked = totals.sorted { $0.value > $1.value }
        let topKeys = ranked.prefix(top).map(\.key)
        let ranking = ranked.prefix(12).map { GroupUsage(name: $0.key, coreHours: $0.value, peak: peaks[$0.key] ?? 0) }
        var out: [RunnerCPUPoint] = []
        for i in 0..<count where n[i] > 0 {
            let d = Date(timeIntervalSince1970: start + (Double(i) + 0.5) * width)
            var other = 0.0
            for (key, v) in sums where !topKeys.contains(key) { other += v[i] }
            for key in topKeys { out.append(RunnerCPUPoint(date: d, runner: key, label: key, cores: (sums[key]?[i] ?? 0) / Double(n[i]))) }
            if sums.count > topKeys.count { out.append(RunnerCPUPoint(date: d, runner: "other", label: "other", cores: other / Double(n[i]))) }
        }
        return (out, ranking)
    }

    /// Up to `count` bins covering the period. Peak queued/running per bin, mean CPU.
    func bins(bucket: Bucket, period: Period, count: Int = 120, now: Date = Date()) -> [Bin] {
        let end = now.timeIntervalSince1970, width = period.seconds / Double(count)
        let start = alignedStart(end: end, width: width, count: count)
        var q = [Double](repeating: -1, count: count), r = q
        var cpuSum = [Double](repeating: 0, count: count), cpuN = [Int](repeating: 0, count: count)
        var jobs = [JobRefs?](repeating: nil, count: count), busiest = [Double](repeating: -1, count: count)
        for s in samples where s.t >= start && s.t <= end {
            guard let v = s.b[bucket.key], v.count >= 2 else { continue }
            let i = min(count - 1, Int((s.t - start) / width))
            q[i] = max(q[i], v[0]); r[i] = max(r[i], v[1])
            if let j = s.j, v[0] * 1000 + v[1] > busiest[i] {
                busiest[i] = v[0] * 1000 + v[1]
                jobs[i] = j[bucket.key] ?? JobRefs()
            }
            if v.count > 2, v[2] >= 0 { cpuSum[i] += v[2]; cpuN[i] += 1 }
        }
        return (0..<count).compactMap { i in
            guard q[i] >= 0 else { return nil }
            return Bin(date: Date(timeIntervalSince1970: start + (Double(i) + 0.5) * width),
                       queued: q[i], running: r[i], cpu: cpuN[i] > 0 ? cpuSum[i] / Double(cpuN[i]) : nil, jobs: jobs[i])
        }
    }
}

/// Drops the shared prefix so "bryan-m1-ultra-02" / "bryan-m1-ultra-08" read as "02" / "08".
func shortLabels(_ names: [String]) -> [String: String] {
    guard names.count > 1, var prefix = names.first else { return Dictionary(uniqueKeysWithValues: names.map { ($0, $0) }) }
    for n in names.dropFirst() { while !n.hasPrefix(prefix) { prefix.removeLast() } }
    if let cut = prefix.lastIndex(where: { $0 == "-" || $0 == "_" }) { prefix = String(prefix[...cut]) } else { prefix = "" }
    return Dictionary(uniqueKeysWithValues: names.map { n in
        let short = String(n.dropFirst(prefix.count))
        return (n, short.isEmpty ? n : short)
    })
}

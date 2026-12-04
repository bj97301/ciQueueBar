import Foundation

final class GitHubClient: @unchecked Sendable {
    private var token: String?
    private let session = URLSession(configuration: .ephemeral)
    private let lock = NSLock()
    private let t3 = T3Index()
    private(set) var rateRemaining: Int?
    private(set) var rateLimit: Int?
    /// Last ETag and body per path. A request that sends the ETag and gets 304 Not Modified doesn't count against
    /// GitHub's 5,000-an-hour limit, which this app shares with gh and every agent on the Mac. Saved to disk so a
    /// relaunch or a --snapshot run starts warm.
    private var etags: [String: (etag: String, body: Data)] = [:]
    private var etagsDirty = false
    /// Last time the ETag cache was written. It's only a warm start for the next launch, so it's saved at most every
    /// 30 minutes and on quit rather than after every refresh (it was ~9 MB rewritten every minute).
    private var etagsSaved = Date.distantPast
    /// Refresh counters summed between debug log lines (one line every 30 minutes, not every refresh).
    private var callTotals = [0, 0, 0]
    private var callsLogged = Date()
    /// Requests this refresh: [counted, not modified (free)], logged per refresh.
    private var calls = [0, 0]
    private static let etagFile = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("CIQueueBar/etags.json")
    /// Repo list, refetched every 10 minutes rather than every refresh.
    private var repoCache: (at: Date, repos: [String])?
    /// Jobs per run, with the run's updated_at when fetched. A run whose updated_at hasn't moved reuses its jobs for
    /// up to 2 minutes (step progress can lag that long); queued/started/finished changes move updated_at.
    private var jobCache: [Int: (updated: String, at: Date, jobs: [String: Any])] = [:]
    /// Successful jobs seen finishing (timing history), until main drains them.
    private var finished: [FinishedJob] = []
    /// Jobs of finished runs fetched for timing history; they never change.
    private var finishedRunJobs: [Int: [[String: Any]]] = [:]

    init() {
        if let data = try? Data(contentsOf: Self.etagFile),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: [String: String]] {
            for (path, v) in obj {
                if let e = v["e"], let b = v["b"].flatMap({ Data(base64Encoded: $0) }) {
                    let c = Self.compact(b)
                    if c.count < b.count { etagsDirty = true }   // a cache from before compaction: write the smaller copy once
                    etags[path] = (e, c)
                }
            }
        }
    }

    /// Writes the ETag cache, keeping the 400 most useful entries (list calls first, then the rest).
    func saveETags(force: Bool = false) {
        let snapshot: [String: (etag: String, body: Data)] = lock.withLock {
            guard etagsDirty, force || Date().timeIntervalSince(etagsSaved) >= 1800 else { return [:] }
            etagsDirty = false; etagsSaved = Date()
            return etags
        }
        guard !snapshot.isEmpty else { return }
        let keep = snapshot.sorted { ($0.key.contains("/jobs") ? 1 : 0) < ($1.key.contains("/jobs") ? 1 : 0) }.prefix(400)
        var obj: [String: [String: String]] = [:]
        for (k, v) in keep { obj[k] = ["e": v.etag, "b": v.body.base64EncodedString()] }
        try? FileManager.default.createDirectory(at: Self.etagFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let data = try? JSONSerialization.data(withJSONObject: obj) { try? data.write(to: Self.etagFile, options: .atomic) }
    }

    /// Drops the parts of a GitHub response the app never reads before caching it: `*_url` links (except html_url),
    /// node ids and the full repository objects on every run. Cuts the cached runs lists by most of their size.
    static func compact(_ data: Data) -> Data {
        guard let obj = try? JSONSerialization.jsonObject(with: data) else { return data }
        func strip(_ v: Any) -> Any {
            if let d = v as? [String: Any] {
                var o: [String: Any] = [:]
                for (k, x) in d where !(k == "repository" || k == "head_repository" || k == "node_id"
                                         || (k.hasSuffix("_url") && k != "html_url")) { o[k] = strip(x) }
                return o
            }
            if let a = v as? [Any] { return a.map(strip) }
            return v
        }
        return (try? JSONSerialization.data(withJSONObject: strip(obj))) ?? data
    }

    private static func parseDate(_ s: Any?) -> Date? {
        guard let s = s as? String else { return nil }
        return ISO8601DateFormatter().date(from: s)
    }

    private func loadToken() throws -> String {
        lock.lock(); defer { lock.unlock() }
        if let t = token { return t }
        if let env = ProcessInfo.processInfo.environment["GITHUB_TOKEN"], !env.isEmpty { token = env; return env }
        for path in ["/opt/homebrew/bin/gh", "/usr/local/bin/gh", "/usr/bin/gh"] where FileManager.default.isExecutableFile(atPath: path) {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: path)
            p.arguments = ["auth", "token"]
            let out = Pipe()
            p.standardOutput = out
            p.standardError = Pipe()
            try p.run()
            p.waitUntilExit()
            let t = String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !t.isEmpty { token = t; return t }
        }
        throw NSError(domain: "CIQueueBar", code: 1, userInfo: [NSLocalizedDescriptionKey: "No GitHub token. Run `gh auth login` or set GITHUB_TOKEN."])
    }

    func get(_ path: String) async throws -> Any {
        var req = URLRequest(url: URL(string: "https://api.github.com" + path)!)
        req.setValue("Bearer \(try loadToken())", forHTTPHeaderField: "Authorization")
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        req.setValue("CIQueueBar", forHTTPHeaderField: "User-Agent")
        let cached = lock.withLock { etags[path] }
        if let cached { req.setValue(cached.etag, forHTTPHeaderField: "If-None-Match") }
        req.cachePolicy = .reloadIgnoringLocalCacheData
        let (data, resp) = try await session.data(for: req)
        if let http = resp as? HTTPURLResponse {
            lock.withLock {
            if let r = (http.value(forHTTPHeaderField: "x-ratelimit-remaining")).flatMap(Int.init) { rateRemaining = r }
            if let r = (http.value(forHTTPHeaderField: "x-ratelimit-limit")).flatMap(Int.init) { rateLimit = r }
            if http.statusCode == 401 { token = nil }
            if http.statusCode == 200, let e = http.value(forHTTPHeaderField: "ETag") { etags[path] = (e, Self.compact(data)); etagsDirty = true }
            }
            lock.withLock { calls[http.statusCode == 304 ? 1 : 0] += 1 }
            if http.statusCode == 304, let cached { return try JSONSerialization.jsonObject(with: cached.body) }
            if http.statusCode >= 400 {
                throw NSError(domain: "CIQueueBar", code: http.statusCode,
                              userInfo: [NSLocalizedDescriptionKey: "GitHub \(http.statusCode) for \(path)"])
            }
        }
        return try JSONSerialization.jsonObject(with: data)
    }

    func repos(config: Config) async throws -> [String] {
        if let r = config.repos, !r.isEmpty { return r }
        if let c = lock.withLock({ repoCache }), Date().timeIntervalSince(c.at) < 600 { return c.repos }
        let cutoff = Date().addingTimeInterval(-(config.recentDays ?? 2) * 86400)
        let arr = try await get("/user/repos?sort=pushed&per_page=100&affiliation=owner,collaborator,organization_member") as? [[String: Any]] ?? []
        let list = arr.compactMap { r -> String? in
            guard let name = r["full_name"] as? String,
                  let pushed = Self.parseDate(r["pushed_at"]), pushed > cutoff else { return nil }
            return name
        }.prefix(config.maxRepos ?? 25).map { $0 }
        lock.withLock { repoCache = (Date(), list) }
        return list
    }

    func activeJobs(repo: String) async throws -> [Job] {
        var runs: [[String: Any]] = []
        var seen = Set<Int>()
        // One call per repo: newest runs, keep the unfinished ones.
        let obj = try await get("/repos/\(repo)/actions/runs?per_page=60") as? [String: Any]
        for r in obj?["workflow_runs"] as? [[String: Any]] ?? [] where (r["status"] as? String) != "completed" {
            if let id = r["id"] as? Int, seen.insert(id).inserted { runs.append(r) }
        }
        var jobs: [Job] = []
        for run in runs {
            guard let id = run["id"] as? Int else { continue }
            let commit = (run["head_commit"] as? [String: Any])?["message"] as? String
            let actor = ((run["triggering_actor"] ?? run["actor"]) as? [String: Any])?["login"] as? String
            var prNumbers = (run["pull_requests"] as? [[String: Any]] ?? []).compactMap { $0["number"] as? Int }
            if let c = commit, let m = c.range(of: #"Merge pull request #(\d+)"#, options: .regularExpression),
               let n = Int(c[m].filter(\.isNumber)) { prNumbers.append(n) }
            let updated = run["updated_at"] as? String ?? ""
            let obj: [String: Any]?
            if let c = lock.withLock({ jobCache[id] }), c.updated == updated, Date().timeIntervalSince(c.at) < 120 {
                obj = c.jobs
            } else {
                obj = try await get("/repos/\(repo)/actions/runs/\(id)/jobs?filter=latest&per_page=100") as? [String: Any]
                if let obj { lock.withLock { jobCache[id] = (updated, Date(), obj) } }
            }
            for j in obj?["jobs"] as? [[String: Any]] ?? [] {
                let status = j["status"] as? String ?? ""
                if status == "completed" {
                    // Free timing history: jobs that finished while their run is still going.
                    if let f = Self.finished(j, repo: repo, workflow: run["name"] as? String ?? "workflow") {
                        lock.withLock { finished.append(f) }
                    }
                    continue
                }
                let steps = j["steps"] as? [[String: Any]] ?? []
                let progress: StepProgress? = steps.isEmpty ? nil : StepProgress(
                    done: steps.filter { ($0["status"] as? String) == "completed" }.count,
                    total: steps.count,
                    current: steps.first { ($0["status"] as? String) == "in_progress" }?["name"] as? String)
                jobs.append(Job(
                    id: j["id"] as? Int ?? 0,
                    repo: repo,
                    workflow: run["name"] as? String ?? "workflow",
                    name: j["name"] as? String ?? "job",
                    status: status,
                    labels: j["labels"] as? [String] ?? [],
                    url: (j["html_url"] as? String).flatMap(URL.init(string:)),
                    createdAt: Self.parseDate(j["created_at"]),
                    startedAt: status == "in_progress" ? Self.parseDate(j["started_at"]) : nil,
                    runnerName: (j["runner_name"] as? String).flatMap { $0.isEmpty ? nil : $0 },
                    runNumber: run["run_number"] as? Int,
                    runAttempt: run["run_attempt"] as? Int,
                    branch: run["head_branch"] as? String,
                    event: run["event"] as? String,
                    actor: actor,
                    commitTitle: commit?.split(separator: "\n").first.map(String.init),
                    steps: progress,
                    prNumbers: prNumbers))
            }
        }
        return jobs
    }

    /// A successful finished job from a jobs response, for timing history.
    static func finished(_ j: [String: Any], repo: String, workflow: String) -> FinishedJob? {
        guard (j["conclusion"] as? String) == "success", let id = j["id"] as? Int,
              let start = parseDate(j["started_at"]), let end = parseDate(j["completed_at"]), end > start else { return nil }
        return FinishedJob(id: id, repo: repo, workflow: workflow, name: j["name"] as? String ?? "job",
                           labels: j["labels"] as? [String] ?? [],
                           runnerName: (j["runner_name"] as? String).flatMap { $0.isEmpty ? nil : $0 },
                           started: start, completed: end)
    }

    /// Finished jobs seen since the last call.
    func drainFinished() -> [FinishedJob] {
        lock.withLock { defer { finished = [] }; return finished }
    }

    /// Timing history for one workflow: the jobs of its last `limit` successful runs. The runs list is ETag-cached and
    /// a finished run's jobs never change, so they're kept for the life of the app.
    func successfulJobs(repo: String, workflow: String, limit: Int = 6) async -> [FinishedJob] {
        guard let obj = try? await get("/repos/\(repo)/actions/runs?status=success&per_page=50") as? [String: Any] else { return [] }
        let runs = (obj["workflow_runs"] as? [[String: Any]] ?? []).filter { ($0["name"] as? String) == workflow }.prefix(limit)
        var out: [FinishedJob] = []
        for run in runs {
            guard let id = run["id"] as? Int else { continue }
            var jobs = lock.withLock { finishedRunJobs[id] }
            if jobs == nil, let o = try? await get("/repos/\(repo)/actions/runs/\(id)/jobs?filter=latest&per_page=100") as? [String: Any] {
                jobs = o["jobs"] as? [[String: Any]] ?? []
                lock.withLock { finishedRunJobs[id] = jobs }
            }
            out += (jobs ?? []).compactMap { Self.finished($0, repo: repo, workflow: workflow) }
        }
        return out
    }

    /// Self-hosted runners for each owner. Org endpoint first; personal accounts fall back to per-repo.
    func runners(owners: Set<String>, repos: [String]) async -> [Runner] {
        var out: [Runner] = []
        for owner in owners.sorted() {
            if let obj = try? await get("/orgs/\(owner)/actions/runners?per_page=100") as? [String: Any] {
                out += parseRunners(obj, owner: owner)
                continue
            }
            for repo in repos where repo.hasPrefix(owner + "/") {
                if let obj = try? await get("/repos/\(repo)/actions/runners?per_page=100") as? [String: Any] {
                    out += parseRunners(obj, owner: repo)
                }
            }
        }
        var seen = Set<String>()
        // Blacksmith registers its short-lived VMs as runners too; they aren't your machines.
        return out.filter { !$0.name.hasPrefix("blacksmith") && seen.insert($0.name).inserted }
    }

    private func parseRunners(_ obj: [String: Any], owner: String) -> [Runner] {
        (obj["runners"] as? [[String: Any]] ?? []).map { r in
            Runner(owner: owner,
                   name: r["name"] as? String ?? "runner",
                   os: r["os"] as? String ?? "",
                   online: (r["status"] as? String) == "online",
                   busy: r["busy"] as? Bool ?? false,
                   labels: (r["labels"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String })
        }
    }

    /// Rebuilds per-minute queued/running counts from recent runs' job timestamps.
    func backfill(config: Config, runners: [Runner]) async -> [Sample] {
        let hours = config.backfillHours ?? 24
        guard hours > 0, let repos = try? await repos(config: config) else { return [] }
        let since = Date().addingTimeInterval(-hours * 3600)
        let day = ISO8601DateFormatter.string(from: since, timeZone: .gmt, formatOptions: [.withFullDate])
        struct Span { let bucket: Bucket; let created: Date; let started: Date?; let ended: Date?; let ref: JobRef }
        let spans: [Span] = await withTaskGroup(of: [Span].self) { group in
            for repo in repos {
                group.addTask {
                    var out: [Span] = []
                    var runs: [[String: Any]] = []
                    for page in 1...3 {
                        let obj = try? await self.get("/repos/\(repo)/actions/runs?per_page=100&page=\(page)&created=%3E%3D\(day)") as? [String: Any]
                        let batch = obj?["workflow_runs"] as? [[String: Any]] ?? []
                        runs += batch.filter { (Self.parseDate($0["updated_at"]) ?? .distantFuture) >= since }
                        if batch.count < 100 { break }
                    }
                    for run in runs {
                        guard let id = run["id"] as? Int,
                              let jobs = try? await self.get("/repos/\(repo)/actions/runs/\(id)/jobs?filter=all&per_page=100") as? [String: Any]
                        else { continue }
                        for j in jobs["jobs"] as? [[String: Any]] ?? [] {
                            guard let created = Self.parseDate(j["created_at"]) else { continue }
                            out.append(Span(bucket: Bucket.classify(j["labels"] as? [String] ?? [], runners: runners, runnerName: j["runner_name"] as? String),
                                            created: created,
                                            // queued jobs report started_at == created_at
                                            started: ["queued", "waiting", "pending"].contains(j["status"] as? String ?? "") ? nil : Self.parseDate(j["started_at"]),
                                            ended: Self.parseDate(j["completed_at"]),
                                            ref: JobRef(r: repo.split(separator: "/").last.map(String.init) ?? repo,
                                                        br: run["head_branch"] as? String,
                                                        w: run["name"] as? String ?? "workflow",
                                                        n: j["name"] as? String ?? "job")))
                        }
                    }
                    return out
                }
            }
            var all: [Span] = []
            for await s in group { all += s }
            return all
        }
        var samples: [Sample] = []
        var t = since
        let now = Date()
        while t < now {
            var b: [String: [Double]] = [:]
            var refs: [String: JobRefs] = [:]
            for s in spans where s.created <= t && (s.ended ?? now) > t {
                var v = b[s.bucket.key] ?? [0, 0, -1]
                var r = refs[s.bucket.key] ?? JobRefs()
                if let st = s.started, st <= t { v[1] += 1; r.run.append(s.ref) } else { v[0] += 1; r.q.append(s.ref) }
                b[s.bucket.key] = v
                refs[s.bucket.key] = r
            }
            for bucket in Bucket.allCases where b[bucket.key] == nil { b[bucket.key] = [0, 0, -1] }
            samples.append(Sample(t: t.timeIntervalSince1970, b: b, j: refs))
            t += 60
        }
        return samples
    }

    func snapshot(config: Config) async throws -> Snapshot {
        let repos = try await repos(config: config)
        async let jobs: [Job] = withTaskGroup(of: [Job].self) { group in
            for r in repos { group.addTask { (try? await self.activeJobs(repo: r)) ?? [] } }
            var all: [Job] = []
            for await j in group { all += j }
            return all
        }
        let owners = Set(repos.compactMap { $0.split(separator: "/").first.map(String.init) })
        async let runners = runners(owners: owners, repos: repos)
        var s = Snapshot()
        await t3.refreshAsync(dbPath: config.t3StateDb)
        s.jobs = await jobs.map { j in
            var j = j
            j.t3 = t3.link(repo: j.repo, branch: j.branch, prNumbers: j.prNumbers)
            return j
        }
        s.runners = await runners
        s.repoCount = repos.count
        s.rateRemaining = rateRemaining
        s.rateLimit = rateLimit
        // Drop cached jobs of runs that are no longer active, then persist ETags.
        let active = Set(s.jobs.compactMap { j in j.url.flatMap { u -> Int? in
            let parts = u.pathComponents; return parts.firstIndex(of: "runs").flatMap { Int(parts[$0 + 1]) } } })
        lock.withLock { jobCache = jobCache.filter { active.contains($0.key) || Date().timeIntervalSince($0.value.at) < 300 } }
        saveETags()
        let summary: String? = lock.withLock {
            callTotals[0] += calls[0]; callTotals[1] += calls[1]; callTotals[2] += 1; calls = [0, 0]
            guard Date().timeIntervalSince(callsLogged) >= 1800 else { return nil }
            defer { callTotals = [0, 0, 0]; callsLogged = Date() }
            return "refresh: \(callTotals[2]) refreshes, \(callTotals[0]) GitHub calls counted, \(callTotals[1]) not modified (free); now \(s.jobs.count) active jobs, \(repos.count) repos"
        }
        if let summary { debugLog(summary) }
        return s
    }
}

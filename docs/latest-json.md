# latest.json schema (v1)

`~/Library/Application Support/CIQueueBar/latest.json` holds the expanded panel's live state for read-only consumers such as the remote iPhone view. Source: `Sources/CIQueueBar/LiveState.swift`.

**How it's written**
- The file is replaced atomically, so read it whole each time.
- It's written after a refresh (every 60 s), and only when something other than `updatedAt` changed.
- It's also written after a priority change.
- CPU values are rounded to 0.1 core.
- At most about 1,440 writes a day, roughly 15 to 30 MB depending on how many jobs there are. Nothing is written while idle.

**Encoding**
- Keys are sorted, and the JSON has no extra whitespace.
- Times are unix seconds, sizes are GB, and CPU is in cores (1.0 = one core fully busy).
- An optional field with no value is left out of the JSON, never written as `null`. Treat a missing field as null.

`history.jsonl` is a separate file and its format is unchanged.

```jsonc
{
  "schema": 1,
  "updatedAt": 1796333935,          // last refresh
  "reposCount": 10,
  "apiRemaining": 4680, "apiLimit": 5000,   // GitHub REST rate limit (optional)
  "macCores": 20,                    // this Mac's cores (menu bar % is CI CPU / macCores)
  "error": "…",                     // optional: last refresh error
  "groupOrder": ["mac", "linux", "harrison", "blacksmith", "github", "other"],
  "groups": {
    "<key>": {
      "title": "Linux VM on the Mac",
      "queuedCount": 13, "runningCount": 2,
      "cpuCores": 3.5,               // optional: absent for groups with no self-hosted runners
      "oldestWaitSec": 412,          // optional: longest queued wait at write time
      "runners": [ { "name": "bryan-m1-ultra-linux-1", "status": "busy|idle|offline", "cpuCores": 0.5 /* optional */ } ],
      "jobs": [ Job ]                // queued (oldest first), then running (longest running first)
    }
  },
  "topJobs": [ Job ],                // running jobs with CPU > 0, most CPU first (the CPU card's "Right now")
  "mac": {                           // optional: this Mac as a whole (every process); absent until two readings
    "totalCpuCores": 6.4, "ciCpuCores": 3.5, "otherCpuCores": 2.9, "totalCoresCount": 20,   // CI = Mac runners + Linux VM runners
    "topCpu": [ { "name": "com.apple.Virtualization.VirtualMachine", "pct": 14.2, "count": 1 } ],   // up to 6; pct of the whole Mac
    "topMem": [ { "name": "node", "gb": 3.1, "count": 40 } ]                                         // up to 6
  },
  "laptop": {                        // optional: present when Harrison's laptop is configured
    "online": true, "lastSeenAt": 1796333890,
    "totalCpuCores": 10.7, "ciCpuCores": 10.5, "totalCoresCount": 12,
    "gpuPct": 0,
    "batteryPct": 96, "batteryStatus": "Charging|Discharging|Not charging|Full", "batteryCharging": false, "onAC": true,
    "batteryHealthPct": 103.7, "batteryCycles": 30,
    "batteryTimeRemainingMin": 95,   // only while discharging
    "batteryTimeToFullMin": 40,      // only while charging
    "watts": 22.4, "wattsMeasured": false,   // measured from the battery when unplugged; else chip + learned rest
    "tempC": 62, "fanPct": 76, "fanRpm": 3700,
    "mem": { "usedPct": 30.5, "pressure": 0, "psiAvg10": 0, "appsGB": 2.68, "kernelGB": 1, "sharedGB": 0.08,
             "cacheGB": 4.01, "freeGB": 6.57, "totalGB": 15.45, "swapUsedGB": 1.39, "swapTotalGB": 12.02 },
    "topCpu": [ { "name": "node", "pct": 35.7, "count": 13 } ],   // up to 6; pct of the whole laptop
    "topMem": [ { "name": "node", "gb": 2.82, "count": 13 } ]     // up to 6
  }
}
```

Job:

```jsonc
{
  "id": 144611301395,
  "status": "queued|running", "rawStatus": "queued|waiting|pending|in_progress",
  "group": "harrison",
  "name": "Test", "workflow": "CI", "runNumber": 3927, "runAttempt": 1,
  "repo": "electroRP", "repoFull": "electro-and-co/electroRP",
  "branch": "labelPhotoColor", "actor": "bj97301", "event": "pull_request",
  "commitTitle": "Announce gray label photos in What's new",
  "runner": "harrison-thinkpad-1", "labels": ["self-hosted", "Linux", "electro-linux-nonprod"],
  "cpuCores": 9.9,                   // running jobs only; a runner's CPU goes to its newest running job
  "createdAt": 1796333076, "startedAt": 1796333626,   // wait = now - createdAt; run time = now - startedAt
  "stepIndex": 5, "stepCount": 8, "stepName": "Test with coverage",   // panel: "step 5/8: Test with coverage"
  "prNumber": 1194, "prNumbers": [1194],
  "threadTitle": "main thread erp", "threadUrl": "t3code://threads/<env>/<thread>", "threadVia": "PR #1194",
  "lowPriority": true,
  "htmlUrl": "https://github.com/…/actions/runs/…/job/…",
  "expectedSec": 627                 // running only: typical length adjusted for load; "~Xm left" = expectedSec - (now - startedAt)
}
```

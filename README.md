# CIQueueBar

A macOS menu bar app that shows your GitHub Actions job queue, grouped by where the jobs run:

- **Mac (command center)**: self-hosted macOS runners
- **Linux VM on the Mac**: self-hosted Linux runners in the VM
- **Harrison laptop**: runners named `harrison-thinkpad-*` (or labelled `harrison-laptop`), kept apart from the Linux VM
- **Blacksmith**: `blacksmith-*` runners
- **GitHub**: GitHub-hosted `ubuntu-*`, `windows-*`, `macos-*`
- **Other**: anything else

Jobs are matched to your registered self-hosted runners by label, so custom labels like `electro-local-mac` land in the right group.

![Panel](docs/panel.png)

The menu bar shows a live bar graph of CI CPU for the last 5 minutes (Linux runners green, Mac runners blue, full height = all of this Mac's cores), the CI CPU as a percentage of this Mac, and queue counts like `Mac 3⏳1▶  BS 2▶` (queued ⏳, running ▶). Esc or a click anywhere else closes the panel. The same item then shows Harrison's laptop (only when `laptopHost` is set), labelled `Harrison`: a bar graph of the last 5 minutes (CI green, the rest of Harrison's use orange, full height = the laptop's CPUs) and its total CPU %, or a dimmed "—" while it is off or asleep. The Mac's part is labelled `Mac`. Clicking the item while the panel is open closes it. The panel's laptop section adds a line with the battery, the power the laptop is using, CPU temperature, fan % (of the fastest RPM seen, 4500 until it has run faster) and GPU load; hover any of them for a table card (battery health, cycles, time left; a power breakdown; every temperature sensor; fan mode; video memory and clock) with a History chart of that reading and its own range buttons (1H to 30D; low / average / peak). These cards stay where they open and stay open while the pointer is on them, so the buttons can be clicked. Battery %, power used, CPU temperature and fan % are recorded with each history sample (fields `lb`, `lw`, `lt`, `lf`, from 2026-12-03; GPU is `g`). Power: unplugged it's the battery's discharge, the whole laptop, measured; plugged in there's no meter for the whole laptop, so it's the CPU+GPU chip's draw (amdgpu PPT) plus the rest of the laptop, learned as discharge minus chip while it runs on battery (4 W until then). Below that: an iStat-style memory view (pressure, PSI some avg10, and memory-used rings; Apps / Kernel / Shared / Cache / Free; swap), the top 6 programs by CPU (% of the whole laptop over the last 10 s, from per-process CPU ticks; a process that started since the last reading counts all its time) and by memory, with ×N when several processes share a name; GPU load's history is in the GPU card (history field `g`), not a chart of its own. The menu bar item's tooltip lists them too. Click it for a panel (two columns when the screen is wide enough: your Mac's runners and the Linux VM on the left, Harrison's laptop and any cloud runners on the right; it grows to fit the screen and closes when you click anywhere else) with:

- every queued and running job: repo, workflow and run number, branch, who triggered it, commit title, wait or run time, current step, and **CPU cores the job is using**. A running job's bar is time, not steps (one step, such as the end-to-end tests, can be most of a job): time so far against the median of that job's last 10 successful runs on the same kind of machine (any machine if fewer than 2), scaled by how busy the machine is now against during those runs, (1 + now) / (1 + usual), kept to 0.75-1.6. It reads "~6m left", or "+5m over typical" in orange; hover for the basis. With no history yet it shows the step and "no timing history yet". Durations come free from the jobs responses already fetched (jobs that finish while their run is still going) and, for a running job with under 3 on record, from that workflow's last 6 successful runs (once per 6 h); they're kept in `durations.json` (40 per job, written only when one is added).
- your self-hosted runners and whether each is busy, idle or offline, with live CPU
- **history per runner type**: queued and running jobs over 1H / 6H / 1D / 7D / 30D, plus a stacked chart of **CPU per runner**
- a **CPU** section at the top: running jobs ranked by CPU right now (project · branch · workflow / job · runner), a stacked chart of CPU by repo, branch, workflow or job, and the top ones for the period in core-hours
- **which T3 Code thread started it**: each job shows a purple "T3: thread title" line; click it to open that thread in T3 Code. Matching uses T3's local database (`~/.t3/userdata/statev2.sqlite`, read-only): first the run's pull request (or the PR in a "Merge pull request #N" push), then the branch a thread worked on. `CIQueueBar --match owner/repo branch [pr]` shows what a run would match.
- **every chart has a hover card**: the queue chart lists queued and running jobs; CPU charts list each runner or group with its cores and the job it was running
- hover the queue chart to see which project, branch and workflow / job were queued and running at that moment

![Hover](docs/hover.png)

**This Mac section (panel only; the menu bar item is unchanged):**
- **Header:** the whole Mac's CPU (every process, from the kernel's CPU ticks) as cores and %, split into CI and other.
- **Chart:** a stacked CPU chart over the period, with the Mac's own runners (blue) and the Linux VM's runners (green) under everything else the Mac does (grey). The total is stored in history as `m`. Older samples don't have it, so the chart starts when this version does.
- **Top programs:** the top 6 by CPU (% of the whole Mac over the last 10 s, from per-process CPU-time deltas in the same `ps` call the runner sampling already makes) and by resident memory, with ×N when several processes share a name.
- **About the VM:** the VM's own overhead, beyond its runner services, counts as other use.

**Harrison laptop section:** same charts as the other runner types (queued/running, CPU per runner, runner pills, jobs), with one CPU chart: each runner's cores stacked under everything else the laptop does ("Other use", grey: whole-laptop CPU minus the runners). A missed laptop reading (one or two slices, usually an ssh timeout under load) is left out rather than drawn as zero. Each runner keeps one colour everywhere: its band in the chart, its pill (filled busy, ring idle, grey offline), and the icon and progress bar of the job on it. The total comes from `/proc/stat` deltas, read in the same ssh call as the runner units, and is stored in history (`h`, cores busy). Older history has no laptop entries. While the laptop is unreachable the header says "laptop offline · last seen …" and the chart reads empty. Runners are usually stopped, so they show offline until a job needs them.

**Lowering a job or repo:** right-click a self-hosted job (in the job lists or the CPU card's "Right now" list) and choose **Low** for that job or for all of its repo's jobs. A low job shows an orange ⬇︎. Jobs are only ever lowered, never raised above how they run now, and this changes CPU share only: GitHub doesn't let anyone reorder its queue.

- **Linux VM runners:** Low sets the runner's systemd `CPUWeight` to 10 over the `sshCpuHosts` ssh connection (others run at 100, truMoto at 1000 from the job hook). Normal puts the hook's value back.
- **Harrison laptop runners:** Low has no effect there; CPUWeight changes go only to the Linux VM (the first `sshCpuHosts` entry that isn't `laptopHost`).
- **Mac runners:** Low puts the job's processes, and the simulator it drives, into macOS background mode (efficiency cores, throttled disk). Normal takes them out. The first pass after launch clears background mode on every job that isn't Low.
- Job choices are forgotten once the job finishes; repo choices stay until changed. `CIQueueBar --priority <runner> <normal|low> [owner/repo]` applies one once, for testing.

Click a job to open it on GitHub. History lives in `~/Library/Application Support/CIQueueBar/history.jsonl` (30 days). On first launch the last 24 hours of queue history is rebuilt from GitHub job timestamps; CPU history starts when the app does.

### CPU per job

- **Local runners** (on the Mac running the app): CPU of each `Runner.Worker` process and everything under it, plus detached processes whose path is inside a `.../slots/<runner>/` folder. The runner name comes from the runner's `.runner` file.
- **iOS simulators** a job drives run outside its process tree (under `launchd_sim`). A booted simulator's CPU counts toward a runner when its UDID shows up in that runner's job commands (`xcodebuild -destination id=…`, `simctl … <UDID>`). `CIQueueBar --cpu` prints the cores per local runner.
- **Runners in a Linux VM or another host**: add the host to `sshCpuHosts`. The app runs `systemctl show 'actions.runner.*'` over ssh every 10 seconds and turns each service's CPUUsageNSec into cores. Hosts are sampled concurrently with a 3 s connect timeout, so an unreachable laptop never delays the VM's sample. Jobs in Docker containers aren't counted (they run in the Docker daemon's cgroup).

`CIQueueBar --snapshot out.png [--period 1D] [--group Repo|Branch|Workflow|Job] [--hover queue-linux|cpu-linux|cpu-group <unix time>]` renders that panel with live data to a PNG.

## Disk use

The app is written to keep SSD writes small:

- `~/Library/Application Support/CIQueueBar/history.jsonl` is append-only: one JSON line per refresh (about 300 KB a day). Lines older than 31 days are pruned with one full rewrite, at launch, and only once they're a day past the window. Other readers can tail it; a prune replaces the file, so follow it by name (`tail -F`).
- `~/Library/Application Support/CIQueueBar/latest.json` is the expanded panel's live state for read-only consumers (the remote iPhone view): groups with runners (busy/idle/offline, CPU) and every queued/running job (commit title, actor, event, run #, step N/M, PR, T3 thread, low priority, expected length), the CPU-ranked running jobs, the API rate limit, and Harrison's laptop (CPU, battery, power, temperature, fan, memory breakdown, top 6 programs by CPU and memory). It's about 5 KB plus ~1 KB per queued or running job, written atomically after a refresh only when something besides `updatedAt` changed (CPU rounded to 0.1 core): at most ~1,440 writes a day (15–30 MB on a busy day) and none while idle. Optional fields that have no value are left out rather than written as null. Schema: [docs/latest-json.md](docs/latest-json.md).
- `~/Library/Caches/CIQueueBar/etags.json` (GitHub ETags and response bodies, so 304 replies don't count against the API limit) is a warm start for the next launch only. It's written at most every 30 minutes and on quit, with fields the app never reads (`*_url` links, repository objects) stripped, so it stays around 3 MB.
- `~/Library/Logs/CIQueueBar.log` gets a GitHub-usage summary every 30 minutes and a line per priority change, and starts over at 256 KB.
- Settings (UserDefaults) change only when you change something; the learned laptop power value is saved at most every 10 minutes.

## Install

```sh
./build-app.sh
cp -R build/CIQueueBar.app /Applications/
open -g /Applications/CIQueueBar.app
```

Auth comes from `gh auth token` (or a `GITHUB_TOKEN` env var).

## Config

Optional `~/.config/ciqueuebar/config.json`:

```json
{
  "repos": ["owner/repo", "org/other"],
  "recentDays": 2,
  "maxRepos": 25,
  "refreshSeconds": 60,
  "backfillHours": 24,
  "textScale": 1.5,
  "columns": 2,
  "sshCpuHosts": [["-F", "~/.ssh/myvm.config", "my-linux-vm"], ["harrison@192.168.1.10"]],
  "laptopHost": ["harrison@192.168.1.10"]
}
```

`laptopHost` is the `sshCpuHosts` entry that is Harrison's laptop (same arguments): it adds whole-machine CPU, the laptop's part of the menu bar item, and keeps it out of the VM's priority changes. Keep the VM entry first.

Without `repos`, it scans your repos (owned, collaborator, org member) pushed within `recentDays`.

## Bartender

Bartender files new menu bar items under **Always Hide**. Move CIQueueBar to **Shown** in Bartender's Menu Bar Layout, or drag it out of the hidden section.

Charts slice time on fixed clock boundaries (multiples of the slice width), so past bars keep their readings and don't shift as time moves on; only the newest slice changes.

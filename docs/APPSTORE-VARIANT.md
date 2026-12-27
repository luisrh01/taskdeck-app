# TaskDeck — App Store (MAS) build variant

A compile-time **reduced-functionality variant** of TaskDeck for distribution on
the Mac App Store, gated behind `APP_STORE_VARIANT` + the `AppStore` build
configuration + App Sandbox. The Developer ID product is **unchanged**: with the
flag undefined, every gated call site compiles to exactly the code shipped in
v1.0.1, and the Release build stays entitlement-free (verified per release,
`codesign -d --entitlements` → none; guard test: `AppStoreVariantGuardTests`).

Everything the sandbox forbids is **cut, not faked** — dead columns render as
em dashes (honest-dash doctrine, F13), dead pages disappear from the sidebar.

## Probe evidence (measured 2026-12-26, macOS 26, App Sandbox on this machine)

| Capability | Result under sandbox | Consequence for the variant |
|---|---|---|
| `sysctl KERN_PROC_ALL` / `proc_listallpids` | sees ≤10 own-related pids (unsandboxed: 1057) | full process table DEAD → `ProcessSampler.allProcs()` switches to NSWorkspace |
| `/bin/ps` spawn | EPERM | ps cross-euid fallback dead (unused anyway — table already restricted) |
| `NSWorkspace.runningApplications` | 12 GUI apps visible (`activationPolicy == .regular`) | LEGAL enumeration source → MAS row set |
| `proc_pidinfo(PROC_PIDTASKINFO)` on foreign pid | PASS (`pti_total_user/system` ns) | per-app CPU % survives via `cpuTimeNS` deltas + `percentOfOneCore` |
| `proc_pid_rusage` RUSAGE_INFO_V4 on foreign pid | child pid: PASS (`ri_phys_footprint` ok; `ri_diskio_*` 0 on an idle child). **Corrected by in-app measurement (same day): denied for OUT-OF-CONTAINER pids from the sandboxed .app** — the probe's "foreign" pid was a same-session child | Memory column does NOT use footprint: it uses `pti_resident_size` (RSS) from the surviving PROC_PIDTASKINFO. Per-process disk I/O UNVERIFIED and its only source denied → Disk column dashes, honest |
| `proc_pidinfo` rows in-app (MAS dump) | `cpuTimeRows=13/13` visible pids | per-app CPU % live for every GUI app row |
| `kill()` same-user child | PASS | End Task stays (`forceTerminate`/SIGTERM→SIGKILL) |
| `setpriority()` other pid | PASS | Set priority stays (euid pre-check skipped under sandbox — see `Engine.setTaskPriority`) |
| `getifaddrs` AF_LINK `ifi_ibytes/ifi_obytes` | PASS (5.7 GiB in / 4.1 GiB out) | system network TOTALS survive (Performance page) |
| `host_statistics64` | PASS | RAM totals survive |
| Volume capacity via `URL.resourceValues` | PASS | Performance disk capacity survives |
| `nettop` spawn | exit 70 | per-app network DEAD → `runNettop()` returns nil under the flag |
| `lsof` | dead | no port/connection detail |
| `launchctl list` | dead | Services & Users tab data DEAD → tabs hidden |
| `task_for_pid` thread counts | already nil for foreign pids unsandboxed | no change needed (thread column dashed in both variants) |

## Cut list (App Store variant)

- Full process table — only the current user's regular GUI apps are listed
  (NSWorkspace); no daemons, no other users, no kernel tasks. Lineage columns
  dash (ppid is not observable under sandbox).
- Per-app network rows (`nettop` exit 70) — Net column dashes honestly.
- Ports / open connections (`lsof` dead).
- Services tab (launchctl dead) — hidden from the sidebar.
- Users tab (session/owner sources dead) — hidden from the sidebar.
- Startup apps tab (login-item/launchd domains unreachable) — hidden from the sidebar.
- The optional root powermetrics helper (Energy/GPU columns) is **excluded** —
  no LaunchDaemon installer ships in the MAS product; those columns dash.

## What survives (and powers the QA gate)

- Per-app **CPU %** for running GUI apps — `proc_pidinfo` PROC_PIDTASKINFO
  deltas ÷ tick interval via the existing `percentOfOneCore` (same Windows
  one-core semantics as the full app).
- Per-app **Memory** — RSS (`pti_resident_size`). Honest deviation from the
  full app: Windows/Activity Monitor show *physical footprint*, whose source
  (`proc_pid_rusage`) is denied for out-of-container pids under sandbox, so
  the MAS Memory column reads a real kernel value of a different measure
  (Windows' working-set analog), never a guess.
- **End Task** (`kill`/`forceTerminate`) and **Set priority** (`setpriority`).
- CPU totals/per-core (host_processor_info/host_statistics64), **RAM totals**,
  **network TOTALS** (`getifaddrs` AF_LINK counters), volume capacity.

## Build commands

```bash
# 1. Generate the project (adds configs [Debug, Release, AppStore] + TaskDeckMAS scheme)
xcodegen generate

# 2. Build the MAS variant (scheme TaskDeckMAS, configuration AppStore).
#    Placeholder identity for a real upload build — Xcode needs a provisioning
#    profile from App Store Connect for distribution:
xcodebuild -project TaskManagerClone.xcodeproj -scheme TaskDeckMAS \
  -configuration AppStore -derivedDataPath BuildMAS build \
  CODE_SIGN_IDENTITY "3rd Party Mac Developer Application: <IDENTITY>" \
  PROVISIONING_PROFILE_SPECIFIER="<MAS profile>" CODE_SIGN_STYLE Manual

#    Local pipeline test (what tools/qa-mas.sh gates run against):
xcodebuild -project TaskManagerClone.xcodeproj -scheme TaskDeckMAS \
  -configuration AppStore -derivedDataPath BuildMAS build CODE_SIGNING_ALLOWED=NO

# 3. Ad-hoc sign WITH the sandbox entitlement (only app-sandbox = true):
codesign --force --sign - \
  --entitlements Packaging/AppStore/TaskDeckMAS.entitlements \
  BuildMAS/Build/Products/AppStore/TaskDeck.app

# 4. Runtime gate (real sandboxed data pipeline; asserts GUI rows, CPU, memory):
TM_APP=BuildMAS/Build/Products/AppStore/TaskDeck.app bash tools/qa-mas.sh
```

`qa-mas.sh` opens its own load source first: a self-terminating Terminal flood
(`.command` file) whose scroll redraw charges Terminal's own pid — a visible GUI
app with real, sustained CPU. On this machine's quiet login session every other
visible app idles at ≤0.1 % (the session load rides invisible daemons), so the
CPU assertion would otherwise be a coin flip. No AppleScript, no permissions;
the flood self-exits and the script kills only what it launched.

## The Developer ID line is unaffected

`make verify`, the `TaskManagerClone` scheme, the Release configuration,
docs/RELEASE.md steps 1–7 and the notarized DMG pipeline all build with
`APP_STORE_VARIANT` undefined: same sources, no entitlements, no behavior or
layout change (About panel included — the disclosure block is compiled out).
The AppStore configuration exists only in target `settings.configs` and the new
scheme; nothing references it from the Developer ID flow.

## Gate summary (what CI/you must see)

- `xcodegen generate && make verify` → build + unit tests + QA PASS (default build).
- `xcodebuild … -scheme TaskDeckMAS -configuration AppStore … CODE_SIGNING_ALLOWED=NO build` → succeeds.
- Ad-hoc-signed MAS app + `tools/qa-mas.sh` → QA PASS with real numbers.
- Release-config Developer ID product: `codesign -d --entitlements` → **none**.

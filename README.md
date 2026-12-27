# TaskDeck

**Windows Task Manager completeness, on macOS.**

I missed Task Manager. Not its look — its completeness. On Windows, one window
tells you what every process is costing you: CPU, memory, disk, network, who
owns it, what it is. On macOS that same information lives in five different
places — Activity Monitor gets you most of a process table, `nettop` and `lsof`
live in a terminal, launchd services are invisible, per-user sessions hide in
`who`, and the Energy impact nobody shows at all. TaskDeck puts it back in one
window: a Fluent-styled process table with live CPU / Memory / Disk / Network /
Energy columns, a Performance page with per-core and system graphs, Services,
Users and Startup tabs, End Task and priority control — the whole picture, no
terminal required.

Two ways to run it: **TaskDeck Lite** on the Mac App Store, sandboxed and
polite; and the **full version**, free here on GitHub as a notarized Developer
ID disk image, with nothing held back.

## Download

| | Get it | Notes |
|---|---|---|
| **Full version (free)** | [GitHub Release — `TaskDeck-1.0.1.dmg`](https://github.com/luisrh01/taskdeck-app/releases/download/v1.0.1/TaskDeck-1.0.1.dmg) | Developer ID, notarized, staples — Gatekeeper passes. SHA-256 in the release notes. |
| **TaskDeck Lite** | [Mac App Store](https://apps.apple.com/app/id6852592286) | Sandboxed, reviewed by Apple, auto-updates through the App Store. |

Both versions are the same app at heart; the sandbox decides how much each one
can see.

## TaskDeck Lite vs. full version

The App Store build runs inside the macOS App Sandbox. Where the sandbox denies
a data source, Lite **hides or dashes that column rather than faking a number** —
an honest dash beats an invented one. The full version is entitlement-free and
every column reads a real kernel value.

| Capability | TaskDeck Lite (App Store) | Full version (Developer ID DMG) |
|---|---|---|
| Process list | Your running GUI apps | Every process: daemons, all users, kernel tasks |
| CPU % per app | Live | Live |
| Memory per app | Live (RSS — sandbox denies physical footprint) | Live (physical footprint, like Windows' working set) |
| Disk I/O per process | Hidden — sandbox denies the source | Live |
| Network per app | Dashed — `nettop` denied under sandbox | Live |
| Ports / open connections | Hidden — `lsof` denied under sandbox | Live |
| Services tab | Hidden — launchd unreachable under sandbox | Live |
| Users tab | Hidden — session sources denied under sandbox | Live |
| Startup tab | Hidden — login-item domains unreachable | Live |
| Energy / GPU columns | Dashed (optional helper not allowed in the sandbox) | Live (with optional root helper for exact powermetrics) |
| Performance page (CPU/RAM/network totals, per-core graphs) | Live | Live |
| End Task / Set priority | Live | Live |
| Sandbox | App Sandbox | None — reads the same APIs an unprivileged terminal does |

Full details on what the sandbox blocks and how Lite responds:
[docs/APPSTORE-VARIANT.md](docs/APPSTORE-VARIANT.md).

## Privacy

TaskDeck collects nothing. No accounts, no analytics, no telemetry — nothing
leaves your Mac. Process data is read locally, rendered locally, and forgotten
when you quit. Full policy:
https://luisrh01.github.io/forkedpenguin-privacy/taskdeck/

## Build from source

Requires macOS 26, Xcode, and [XcodeGen](https://github.com/yonaskolb/XcodeGen):

```bash
xcodegen generate
xcodebuild -project TaskManagerClone.xcodeproj -scheme TaskManagerClone \
  -configuration Release build
```

The `TaskDeckMAS` scheme (configuration `AppStore`, flag `APP_STORE_VARIANT`)
builds the sandboxed Lite variant. Tests live in `Tests/`.

## License

MIT — see [LICENSE](LICENSE).

import Foundation

/// Windows "Startup type" equivalent for launchd services.
///
/// Mapping (from live probes on macOS 27, see parser docs):
/// - `automatic`: job has RunAtLoad (shows as `runatload` in the `properties =`
///   line of `launchctl print`) or KeepAlive (`keepalive = 1`).
/// - `manual`: loaded job without RunAtLoad/KeepAlive — launchd starts it on
///   demand (sockets/endpoints/mach services activation included).
/// - `disabled`: label appears as `"label" => disabled` in
///   `launchctl print-disabled <domain>`.
/// - `unknown`: job vanished or output unparseable — the UI shows a dash and
///   the incremental prober retries it on the next tick.
public enum ServiceStartupType: String, Sendable, CaseIterable {
    case automatic = "automatic"
    case manual = "manual"
    case disabled = "disabled"
    case unknown = "unknown"
}

/// Batched, budget-capped startup-type sampler for launchd domains.
///
/// Cost model (live-verified): `launchctl print-disabled <domain>` and the
/// domain listing `launchctl print <domain>` each take ~10 ms, so disabled
/// state + label enumeration are ONE cheap pass. RunAtLoad/KeepAlive only
/// exist per-job, so those need `launchctl print <domain>/<label>` (~9 ms
/// each); we cap the number of probes and enforce a hard total-time budget,
/// returning a partial map rather than ever hanging.
public enum ServiceTypeSampler {

    /// Default caps for per-job probes (worst case gui domain has ~500 labels).
    public static let defaultMaxJobProbes = 300
    public static let defaultTotalBudgetSeconds: TimeInterval = 20

    /// Startup types for every service in one launchd domain.
    /// - Parameter userDomain: true → `gui/<uid>` (per-user LaunchAgents);
    ///   false → `system` (LaunchDaemons).
    public static func startupTypes(
        userDomain: Bool,
        maxJobProbes: Int = defaultMaxJobProbes,
        budgetSeconds: TimeInterval = defaultTotalBudgetSeconds
    ) -> [String: ServiceStartupType] {
        let domain = userDomain ? "gui/\(getuid())" : "system"

        // Pass 1 (cheap, batched): disabled overrides + full label list.
        let disabledText = runLaunchctl(["print-disabled", domain], timeoutSeconds: 5)
        let disabled = parsePrintDisabled(disabledText)          // label → isDisabled

        let listingText = runLaunchctl(["print", domain], timeoutSeconds: 5)
        let labels = parseServiceLabels(listingText)

        var result: [String: ServiceStartupType] = [:]
        // Disabled is decided in bulk — no per-job probe needed. Include labels
        // that print-disabled knows about even if the domain listing omits them
        // (disabled jobs often aren't loaded into `services = { … }`).
        for (label, isDisabled) in disabled where isDisabled {
            result[label] = .disabled
        }

        // Pass 2 (budgeted): RunAtLoad / KeepAlive / on-demand classification.
        let deadline = Date().addingTimeInterval(budgetSeconds)
        var probed = 0
        for label in labels where result[label] == nil && probed < maxJobProbes {
            if Date() >= deadline { break }                       // partial map, never hang
            probed += 1
            let out = runLaunchctl(["print", "\(domain)/\(label)"], timeoutSeconds: 5)
            result[label] = classifyPrintOutput(out, isDisabled: disabled[label] ?? false)
        }

        // Anything we never probed (budget/cap) stays unknown but present.
        for label in labels where result[label] == nil {
            result[label] = .unknown
        }
        return result
    }

    // MARK: - Pure parsers

    /// Polarity (live-verified on macOS 27): `launchctl print-disabled <domain>`
    /// prints `"label" => disabled` for jobs overridden to OFF and
    /// `"label" => enabled` for overrides to ON. Evidence: `com.apple.ftpd`
    /// (Apple's FTP daemon, disabled by default on macOS) prints
    /// `"com.apple.ftpd" => disabled`, and `com.apple.Siri.agent` prints
    /// `"com.apple.Siri.agent" => enabled`. So the VALUE is the state:
    /// `disabled` here means the service IS disabled (not "disabling").
    /// Returns label → isDisabled. Absent labels mean "no override" (not disabled).
    public static func parsePrintDisabled(_ text: String) -> [String: Bool] {
        var map: [String: Bool] = [:]
        for line in text.split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("\""),
                  let closeQuote = trimmed.dropFirst().firstIndex(of: "\"") else { continue }
            let label = String(trimmed[trimmed.index(after: trimmed.startIndex)..<closeQuote])
            let rest = trimmed[trimmed.index(after: closeQuote)...]
                .trimmingCharacters(in: .whitespaces)
            guard rest.hasPrefix("=>") else { continue }
            let value = rest.dropFirst(2).trimmingCharacters(in: .whitespaces)
            switch value {
            case "disabled": map[label] = true    // IS disabled (polarity above)
            case "enabled":  map[label] = false   // explicitly enabled override
            default: break                        // junk line — ignore
            }
        }
        return map
    }

    /// Labels from the domain listing (`launchctl print <domain>`), reading only
    /// the first top-level `services = { … }` block. Entry rows look like:
    /// `   94963      - \tapplication.com.getdropbox.dropbox.4273…`
    /// (pid, status, TAB, label). Nested blocks are skipped by brace depth.
    public static func parseServiceLabels(_ text: String) -> [String] {
        var labels: [String] = []
        var inServices = false
        var depth = 0
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = String(rawLine)
            if !inServices {
                if line.trimmingCharacters(in: .whitespaces).hasPrefix("services = {") {
                    inServices = true; depth = 1
                }
                continue
            }
            // Inside the block: track braces, collect entry rows at depth 1.
            for ch in line {
                if ch == "{" { depth += 1 } else if ch == "}" { depth -= 1 }
            }
            let parts = line.split(separator: "\t", omittingEmptySubsequences: false)
            if depth == 1, let last = parts.last {
                let label = last.trimmingCharacters(in: .whitespaces)
                if !label.isEmpty, !label.contains(" "), !label.hasPrefix("{"), !label.hasPrefix("}") {
                    labels.append(label)
                }
            }
            if depth <= 0 { break }                 // closing brace of the block
        }
        return labels
    }

    /// Classify one `launchctl print <domain>/<label>` output. Pure.
    /// Probed shapes (macOS 27):
    /// - `properties = runatload | inferred program | …` → RunAtLoad true
    /// - `keepalive = 1` (vs `keepalive = 0`) → KeepAlive true
    /// - missing job: exit != 0 and output empty or "Could not find service"
    ///
    /// Mapping (Windows "Startup type" parity): a job that `launchctl print`
    /// resolves (i.e. is loaded in the domain) with RunAtLoad/KeepAlive=1 is
    /// Plist-first classification for jobs whose plist the page already knows:
    /// RunAtLoad or a KeepAlive key ⇒ automatic; a loaded agent without either
    /// ⇒ manual (launchd on-demand). nil when the plist is unreadable — the
    /// caller falls back to `launchctl print` probing. Live QA: per-job
    /// `launchctl print` costs ~1.2 s; plist reads are ~1 ms.
    public static func classifyPlist(_ url: URL, isDisabled: Bool) -> ServiceStartupType? {
        if isDisabled { return .disabled }
        guard let data = try? Data(contentsOf: url),
              let root = try? PropertyListSerialization.propertyList(
                  from: data, format: nil) as? [String: Any]
        else { return nil }
        let runAtLoad = (root["RunAtLoad"] as? Bool) ?? false
        let keepAlive = root["KeepAlive"] != nil
        return (runAtLoad || keepAlive) ? .automatic : .manual
    }

    /// Automatic; a loaded job without either is Manual (on-demand — sockets,
    /// endpoints or mach-service activation). Only unresolvable output is
    /// unknown → dash; the prober retries those labels on a later tick.
    public static func classifyPrintOutput(_ text: String, isDisabled: Bool) -> ServiceStartupType {
        if isDisabled { return .disabled }          // disabled overrides everything
        if text.isEmpty || text.contains("Could not find service") { return .unknown }

        let lower = text.lowercased()
        // Automatic: RunAtLoad or KeepAlive=1.
        if let propsLine = text.split(whereSeparator: \.isNewline).first(where: {
            $0.trimmingCharacters(in: .whitespaces).hasPrefix("properties =")
        }), propsLine.lowercased().contains("runatload") {
            return .automatic
        }
        if lower.contains("keepalive = 1") { return .automatic }

        // Loaded, neither flag → on-demand = Manual.
        return .manual
    }

    // MARK: - Description (plist Comment key)

    /// Config plist path from a `launchctl print <domain>/<label>` dump.
    /// The job's config line is `path = /Library/LaunchAgents/foo.plist`
    /// (top-level). Sockets/endpoints blocks nest their own
    /// `path = /private/var/run/cupsd` entries — requiring the `.plist`
    /// suffix and taking the FIRST match skips them. `stdout path = …` /
    /// `stderr path = …` lines never match because the trimmed line must
    /// START with `path = `. Returns nil when no plist path is present.
    public static func parsePlistPath(fromPrint text: String) -> String? {
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("path = ") else { continue }
            let value = trimmed.dropFirst("path = ".count)
                .trimmingCharacters(in: .whitespaces)
                .replacingOccurrences(of: "\"", with: "")
            if value.hasSuffix(".plist") { return value }
        }
        return nil
    }

    /// Human description of a launchd job: the optional `Comment` key in its
    /// plist (world-readable, no general description API exists on macOS).
    /// Missing file / key / empty value → nil (UI renders an honest dash).
    public static func comment(fromPlistAtPath path: String) -> String? {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let obj = try? PropertyListSerialization.propertyList(
                  from: data, options: [], format: nil),
              let dict = obj as? [String: Any],
              let comment = dict["Comment"] as? String else { return nil }
        let trimmed = comment.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    // MARK: - Incremental probing helper (pure, testable)

    /// First `max` labels in listing order that are not yet cached. Keeps the
    /// per-tick probe budget honest and deterministic.
    public static func pendingLabels(labels: [String], cached: Set<String>, max: Int) -> [String] {
        guard max > 0 else { return [] }
        var out: [String] = []
        for label in labels where !cached.contains(label) {
            out.append(label)
            if out.count >= max { break }
        }
        return out
    }

    // MARK: - Process runner (never hangs; deadline-bounded)

    /// Run /bin/launchctl with the given args, bounded by `timeoutSeconds`.
    /// Returns whatever stdout we got; empty string on launch failure/timeout.
    /// Shared runner (Subprocess): concurrent stdout+stderr drain (launchctl
    /// errors go to stderr and would previously deadlock a chatty failure) and
    /// SIGTERM → 1 s grace → SIGKILL deadline. stderr is merged into the data;
    /// classifyPrintOutput tolerates extra text ("Could not find service" on
    /// stderr now even strengthens detection).
    static func runLaunchctl(_ args: [String], timeoutSeconds: TimeInterval) -> String {
        guard let (data, _) = Subprocess.runSync(
            path: "/bin/launchctl", args: args, timeout: timeoutSeconds
        ) else { return "" }
        return String(decoding: data, as: UTF8.self)
    }
}

// MARK: - Incremental, cached prober

/// Snapshot of everything the prober has resolved so far. Labels absent from
/// `types` were never successfully probed → the UI renders an honest dash.
public struct ServiceProbeSnapshot: Sendable, Equatable {
    public internal(set) var types: [String: ServiceStartupType]
    /// label → plist `Comment` (only labels that actually have one).
    public internal(set) var descriptions: [String: String]
}

/// Incremental startup-type + description prober with a persistent cache.
///
/// `ServiceTypeSampler.startupTypes` tries to finish everything in one call;
/// with ~500 labels × ~9 ms per `launchctl print` the budget starves and most
/// jobs stay unknown (dash) forever. The prober instead advances a small
/// queue every tick (`probeTick`, called ~every 2 s by the Services page):
/// two cheap batched passes per domain (print-disabled + domain listing,
/// ~10 ms each) plus up to `maxJobsPerTick` (default 60) per-job probes,
/// keeping every result across ticks. Cached values are only dropped when the
/// domain CONTENT changes (label vanished → purge; disabled override newly
/// applied or lifted → re-decided). `unknown` is never cached: it retries.
///
/// Runs off the main actor (plain actor on the global executor; every
/// launchctl call goes through the deadline-bounded Subprocess runner).
public actor ServiceTypeProber {
    public static let defaultMaxJobsPerTick = 60

    private struct DomainState {
        var knownLabels: Set<String> = []
        var types: [String: ServiceStartupType] = [:]
    }

    private var systemDomain = DomainState()
    private var guiDomain = DomainState()
    /// label → plist Comment. "" is the sentinel for "checked, no Comment" so
    /// a comment-less plist is never re-read on every tick.
    private var comments: [String: String] = [:]

    private let maxJobsPerTick: Int
    private let tickBudgetSeconds: TimeInterval

    public init(maxJobsPerTick: Int = 60,   // == ServiceTypeProber.defaultMaxJobsPerTick
                tickBudgetSeconds: TimeInterval = 10) {   // live-measured ~190 ms per per-job probe
        self.maxJobsPerTick = maxJobsPerTick
        self.tickBudgetSeconds = tickBudgetSeconds
    }

    /// One incremental pass over both domains; returns the full merged cache
    /// (user-domain jobs win on label clash, same policy as Engine).
    /// preferred = labels the UI currently shows; probed FIRST so visible rows
    /// stop showing dashes before deep system services are classified.
    /// plistPaths: label → plist for rows the page already resolved — these
    /// are classified from the plist directly (no subprocess) in the gui tick.
    public func probeTick(preferred: Set<String> = [], plistPaths: [String: String] = [:]) -> ServiceProbeSnapshot {
        // gui first: the page's visible rows (user agents) live there.
        tickDomain(userDomain: true, into: &guiDomain, preferred: preferred, plistPaths: plistPaths)
        tickDomain(userDomain: false, into: &systemDomain, preferred: preferred)

        var types = systemDomain.types
        for (k, v) in guiDomain.types { types[k] = v }

        // Drop description cache for labels gone from BOTH domains.
        let known = systemDomain.knownLabels.union(guiDomain.knownLabels)
        for gone in comments.keys where !known.contains(gone) { comments[gone] = nil }
        let descriptions = comments.reduce(into: [String: String]()) { out, kv in
            if !kv.value.isEmpty { out[kv.key] = kv.value }
        }
        return ServiceProbeSnapshot(types: types, descriptions: descriptions)
    }

    private func tickDomain(userDomain: Bool, into state: inout DomainState, preferred: Set<String>, plistPaths: [String: String] = [:]) {
        let domain = userDomain ? "gui/\(getuid())" : "system"
        // Own budget measured from THIS domain's start (live QA: shared
        // start-of-tick deadlines starved the second domain to zero probes).
        let deadline = Date().addingTimeInterval(tickBudgetSeconds)

        // Pass 1 (batched, ~20 ms total): disabled overrides + label listing.
        let disabled = ServiceTypeSampler.parsePrintDisabled(
            ServiceTypeSampler.runLaunchctl(["print-disabled", domain], timeoutSeconds: 5))
        let labels = ServiceTypeSampler.parseServiceLabels(
            ServiceTypeSampler.runLaunchctl(["print", domain], timeoutSeconds: 5))
        let current = Set(labels)

        // Domain content changed → purge vanished labels only. Survivors keep
        // their cached type even if a later probe would be inconclusive.
        for gone in state.knownLabels.subtracting(current) {
            state.types[gone] = nil
            comments[gone] = nil
        }

        // print-disabled is authoritative in bulk every tick: newly disabled
        // jobs become Disabled without a per-job probe; an override that was
        // lifted drops the cached .disabled so pass 2 re-classifies it.
        for label in current where disabled[label] == true { state.types[label] = .disabled }
        let relifted = state.types.filter { $0.value == .disabled && disabled[$0.key] != true }
                                 .map(\.key)
        for label in relifted { state.types[label] = nil }
        state.knownLabels = current

        // Plist pre-pass: rows whose plist the page already resolved (gui
        // agents). ~1 ms per read vs ~1.2 s per `launchctl print` — visible
        // rows fill on the FIRST tick. Labels absent from the plist keep
        // falling through to the budgeted launchctl probes below.
        for (label, path) in plistPaths where state.types[label] == nil {
            if let t = ServiceTypeSampler.classifyPlist(
                URL(fileURLWithPath: path), isDisabled: disabled[label] ?? false) {
                state.types[label] = t
            }
        }

        // Pass 2 (incremental budget): up to maxJobsPerTick unprobed labels —
        // labels the page is SHOWING first (owner QA: visible rows matter most).
        let pendingAll = ServiceTypeSampler.pendingLabels(
            labels: labels, cached: Set(state.types.keys), max: labels.count)
        let pending = (pendingAll.filter { preferred.contains($0) }
            + pendingAll.filter { !preferred.contains($0) }).prefix(maxJobsPerTick)
        for label in pending {
            if Date() >= deadline { break }        // soft cap; retries next tick
            let out = ServiceTypeSampler.runLaunchctl(
                ["print", "\(domain)/\(label)"], timeoutSeconds: 5)
            let type = ServiceTypeSampler.classifyPrintOutput(
                out, isDisabled: disabled[label] ?? false)
            if type != .unknown { state.types[label] = type }   // unknown retries
            if comments[label] == nil,
               let plist = ServiceTypeSampler.parsePlistPath(fromPrint: out) {
                comments[label] = ServiceTypeSampler.comment(fromPlistAtPath: plist) ?? ""
            }
        }
    }
}
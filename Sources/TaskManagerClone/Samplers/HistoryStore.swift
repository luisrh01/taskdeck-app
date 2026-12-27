import Foundation
import Observation

/// One day of accumulated usage for one app. Units documented per field.
public struct DailyBucket: Codable, Hashable, Sendable {
    public var cpuMS: Double = 0        // accumulated process CPU time, ms
    public var netBytes: Int64 = 0      // accumulated bytes_in + bytes_out

    public init(cpuMS: Double = 0, netBytes: Int64 = 0) {
        self.cpuMS = cpuMS
        self.netBytes = netBytes
    }
}

/// Windows 11 "App history" parity. Windows derives its history from OS telemetry
/// that starts when the OS records it; our clone accumulates from first launch
/// onward into history.json (documented honest substitute, PLAN §3).
/// Store shape: appName → day (yyyy-MM-dd) → bucket.
@MainActor
public final class HistoryStore {
    public private(set) var data: [String: [String: DailyBucket]]

    private let fileURL: URL
    /// Minimum seconds between disk writes — the per-tick record() burst is
    /// coalesced into at most one atomic JSON write per interval (was one full
    /// encode+write per app per tick, i.e. tens of writes/s of the same file).
    public static let saveInterval: TimeInterval = 10

    @ObservationIgnored private var dirty = false
    @ObservationIgnored private var lastSaveDate: Date?

    /// nonisolated: used as a default argument of the init (nonisolated context).
    /// Computed so Swift 6 concurrency accepts it (URL construction is cheap).
    public nonisolated static var defaultURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/TaskDeck", isDirectory: true)
            .appendingPathComponent("history.json")
    }

    /// Pre-TaskDeck location; migrated once in init so App history survives the rebrand.
    public nonisolated static var legacyURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Task Manager", isDirectory: true)
            .appendingPathComponent("history.json")
    }

    public init(fileURL: URL = HistoryStore.defaultURL) {
        self.fileURL = fileURL
        self.data = [:]
        // One-time migration from the pre-rebrand support dir (only for the
        // default store; injected test URLs never touch the real home dir).
        if fileURL == Self.defaultURL,
           !FileManager.default.fileExists(atPath: fileURL.path),
           FileManager.default.fileExists(atPath: Self.legacyURL.path) {
            try? FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(),
                                                     withIntermediateDirectories: true)
            try? FileManager.default.moveItem(at: Self.legacyURL, to: fileURL)
        }
        load()
    }

    // MARK: - Pure logic (unit-testable)

    /// Add usage for app/day; returns the new store (value semantics).
    public static func merging(_ store: [String: [String: DailyBucket]], app: String,
                               day: String, cpuMS: Double, netBytes: Int64)
        -> [String: [String: DailyBucket]] {
        var s = store
        var b = s[app]?[day] ?? DailyBucket()
        b.cpuMS += max(0, cpuMS)
        b.netBytes += max(0, netBytes)
        s[app, default: [:]][day] = b
        return s
    }

    /// Totals for every app with any day matching `monthPrefix` (yyyy-MM), sorted
    /// by CPU time descending — Windows shows "This month" usage.
    public static func totals(_ store: [String: [String: DailyBucket]], monthPrefix: String)
        -> [(app: String, cpuMS: Double, netBytes: Int64)] {
        store.compactMap { app, days in
            let match = days.filter { $0.key.hasPrefix(monthPrefix) }
            guard !match.isEmpty else { return nil }
            return (app: app,
                    cpuMS: match.reduce(0) { $0 + $1.value.cpuMS },
                    netBytes: match.reduce(0) { $0 + $1.value.netBytes })
        }
        .sorted { lhs, rhs in
            if lhs.cpuMS != rhs.cpuMS { return lhs.cpuMS > rhs.cpuMS }
            return lhs.app.localizedStandardCompare(rhs.app) == .orderedAscending
        }
    }

    // MARK: - Persistence

    /// Accumulate into memory and flag for the next throttled flush — NEVER write
    /// per call (Engine ticks once/s; this used to rewrite the whole JSON store
    /// for every app every tick). Call saveIfNeeded() once per tick to flush.
    public func record(app: String, day: String, cpuMS: Double, netBytes: Int64) {
        data = Self.merging(data, app: app, day: day, cpuMS: cpuMS, netBytes: netBytes)
        dirty = true
    }

    /// Persist if unsaved changes exist AND at least `saveInterval` passed since
    /// the last write (cheap main-actor time check, safe to call every tick).
    public func saveIfNeeded(now: Date = Date()) {
        guard dirty else { return }
        if let last = lastSaveDate, now.timeIntervalSince(last) < Self.saveInterval { return }
        save(now: now)
    }

    /// Unconditional flush for termination paths (applicationWillTerminate /
    /// --quit-after) so the ≤10 s tail of accumulated usage is never lost.
    public func forceSave() { save(now: Date()) }

    public func load() {
        guard let raw = try? Data(contentsOf: fileURL) else { data = [:]; return }
        do {
            data = try JSONDecoder().decode([String: [String: DailyBucket]].self, from: raw)
        } catch {
            // Corrupt store: keep the evidence, restart empty — never lose the window by crashing.
            let backup = fileURL.appendingPathExtension("corrupt-\(Int(Date().timeIntervalSince1970))")
            try? FileManager.default.moveItem(at: fileURL, to: backup)
            data = [:]
        }
    }

    public func save(now: Date = Date()) {
        let dir = fileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        guard let enc = try? JSONEncoder().encode(data) else { return }
        // Only clear the dirty flag on a confirmed write; failures retry next flush.
        do {
            try enc.write(to: fileURL, options: .atomic)
            dirty = false
            lastSaveDate = now
        } catch { /* honest: keep dirty, retry at next saveIfNeeded/forceSave */ }
    }
}

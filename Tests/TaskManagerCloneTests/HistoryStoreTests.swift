import Testing
import Foundation
@testable import TaskDeck

/// HistoryStore: pure aggregation + persistence lifecycle.
///
/// Lane-1 contract landed with this wave: record() only mutates + marks dirty;
/// saveIfNeeded() applies the ~10 s debounce and forceSave() bypasses it. The
/// tests below therefore NEVER assume record() writes to disk immediately —
/// every persistence assertion goes through forceSave()/saveIfNeeded().

@Suite("HistoryStore") @MainActor
struct HistoryStoreTests {
    private func tempURL() -> (dir: URL, file: URL) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("histtest-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return (dir, dir.appendingPathComponent("history.json"))
    }

    // MARK: - Pure math

    @Test("merging clamps negative cpu/net deltas to zero")
    func negativeClamp() {
        var s = HistoryStore.merging([:], app: "A", day: "2026-12-01", cpuMS: 10, netBytes: 100)
        s = HistoryStore.merging(s, app: "A", day: "2026-12-01", cpuMS: -5_000, netBytes: -999)
        #expect(s["A"]?["2026-12-01"]?.cpuMS == 10)          // negative adds nothing
        #expect(s["A"]?["2026-12-01"]?.netBytes == 100)
        s = HistoryStore.merging(s, app: "B", day: "2026-12-01", cpuMS: -7, netBytes: -1)
        #expect(s["B"]?["2026-12-01"]?.cpuMS == 0)           // new bucket clamps at 0
        #expect(s["B"]?["2026-12-01"]?.netBytes == 0)
    }

    @Test("totals: month prefix filters days; CPU desc; ties by name asc")
    func totalsOrdering() {
        var s: [String: [String: DailyBucket]] = [:]
        s = HistoryStore.merging(s, app: "Zeta",  day: "2026-12-01", cpuMS: 500, netBytes: 1)
        s = HistoryStore.merging(s, app: "Zeta",  day: "2026-12-02", cpuMS: 250, netBytes: 1)
        s = HistoryStore.merging(s, app: "Zeta",  day: "2027-01-05", cpuMS: 9_999, netBytes: 1) // other month
        s = HistoryStore.merging(s, app: "Alpha", day: "2026-12-31", cpuMS: 750, netBytes: 2)
        s = HistoryStore.merging(s, app: "Beta",  day: "2026-12-15", cpuMS: 750, netBytes: 3)
        s = HistoryStore.merging(s, app: "Ghost", day: "2025-11-01", cpuMS: 1, netBytes: 1)     // no match
        let t = HistoryStore.totals(s, monthPrefix: "2026-12")
        #expect(t.map(\.app) == ["Alpha", "Beta", "Zeta"])   // tie 750 → name asc
        #expect(t[2].cpuMS == 750)                           // Zeta = 500+250, Jan excluded
        #expect(t[0].netBytes == 2)
        #expect(!t.contains { $0.app == "Ghost" })           // month filter honest
    }

    // MARK: - Persistence lifecycle

    @Test("corrupt JSON → file renamed *.corrupt-*, store restarts empty")
    func corruptRestart() throws {
        let (dir, url) = tempURL()
        defer { try? FileManager.default.removeItem(at: dir) }
        try "not json {{{".data(using: .utf8)!.write(to: url)

        let store = HistoryStore(fileURL: url)
        #expect(store.data.isEmpty)                          // never crash, restart empty
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        let backup = leftovers.filter { $0.hasPrefix("history.json.corrupt-") }
        #expect(backup.count == 1)                           // evidence kept, exactly one
    }

    @Test("forceSave persists; a fresh store reads it back (round trip)")
    func forceSaveRoundTrip() throws {
        let (dir, url) = tempURL()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = HistoryStore(fileURL: url)
        store.record(app: "Safari", day: "2026-12-12", cpuMS: 4_200, netBytes: 98_765)
        store.forceSave()                                    // contract: bypass debounce

        let decoded = try JSONDecoder().decode([String: [String: DailyBucket]].self,
                                              from: Data(contentsOf: url))
        #expect(decoded["Safari"]?["2026-12-12"]?.cpuMS == 4_200)
        #expect(decoded["Safari"]?["2026-12-12"]?.netBytes == 98_765)

        let reopened = HistoryStore(fileURL: url)
        #expect(reopened.data == decoded)
    }

    @Test("saveIfNeeded flushes dirty data from record()")
    func saveIfNeededFlushes() throws {
        let (dir, url) = tempURL()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = HistoryStore(fileURL: url)
        store.record(app: "Mail", day: "2026-12-12", cpuMS: 1, netBytes: 2)
        store.saveIfNeeded()                                 // dirty flag ⇒ writes (window open)

        let decoded = try JSONDecoder().decode([String: [String: DailyBucket]].self,
                                              from: Data(contentsOf: url))
        #expect(decoded["Mail"]?["2026-12-12"]?.netBytes == 2)

        // Second saveIfNeeded with nothing dirty must not corrupt/rewrite oddly:
        // data still decodes identically (idempotence, content unchanged).
        store.saveIfNeeded()
        let again = try JSONDecoder().decode([String: [String: DailyBucket]].self,
                                             from: Data(contentsOf: url))
        #expect(again == decoded)
    }

    @Test("record() never touches the disk by itself (debounce contract)")
    func recordNeverWritesDirectly() throws {
        let (dir, url) = tempURL()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = HistoryStore(fileURL: url)
        store.record(app: "Ghost", day: "2026-12-12", cpuMS: 9, netBytes: 9)
        store.record(app: "Ghost", day: "2026-12-12", cpuMS: 9, netBytes: 9)
        #expect(!FileManager.default.fileExists(atPath: url.path))  // in-memory only
    }

    @Test("saveIfNeeded debounce window via injected clock (saveInterval = 10 s)")
    func debounceWindow() throws {
        #expect(HistoryStore.saveInterval == 10)
        let (dir, url) = tempURL()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = HistoryStore(fileURL: url)
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        store.record(app: "First", day: "2026-12-12", cpuMS: 1, netBytes: 1)
        store.saveIfNeeded(now: t0)                          // no prior save → writes
        let afterFirst = try Data(contentsOf: url)

        store.record(app: "Second", day: "2026-12-12", cpuMS: 2, netBytes: 2)
        store.saveIfNeeded(now: t0.addingTimeInterval(9.9))  // inside window → skipped
        #expect(try Data(contentsOf: url) == afterFirst)

        store.saveIfNeeded(now: t0.addingTimeInterval(10.1)) // past interval → flushes
        let flushed = try JSONDecoder().decode([String: [String: DailyBucket]].self,
                                               from: Data(contentsOf: url))
        #expect(flushed["Second"]?["2026-12-12"]?.netBytes == 2)
    }

    @Test("forceSave bypasses the window (termination path loses nothing)")
    func forceSaveBypassesWindow() throws {
        let (dir, url) = tempURL()
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = HistoryStore(fileURL: url)
        store.record(app: "A", day: "2026-12-12", cpuMS: 1, netBytes: 1)
        store.saveIfNeeded(now: Date(timeIntervalSince1970: 1_800_000_000))
        store.record(app: "B", day: "2026-12-12", cpuMS: 2, netBytes: 2)
        store.forceSave()                                    // immediately after a save
        let decoded = try JSONDecoder().decode([String: [String: DailyBucket]].self,
                                               from: Data(contentsOf: url))
        #expect(decoded["A"] != nil && decoded["B"] != nil)
    }
}

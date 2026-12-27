import Testing
import Foundation
@testable import TaskDeck

/// ServiceTypeSampler: incremental-probing mapping, plist-path extraction for
/// the Description column, Comment reading, and per-tick batching. (The
/// print-disabled / label / base-classification fixtures live in
/// OutputParserTests.swift and must keep passing unchanged.)
struct ServiceTypeTests {

    // MARK: - Startup-type mapping (loaded jobs, no flags → Manual)

    @Test("loaded job without RunAtLoad/KeepAlive classifies as manual")
    func loadedWithoutFlagsIsManual() {
        // Plain loaded job: no runatload in properties, keepalive = 0.
        let plainShape = """
            domain = (gui/501)
            content = (loaded)
            properties = inferred program
            program = /usr/libexec/some-agent
            keepalive = 0
            """
        #expect(ServiceTypeSampler.classifyPrintOutput(plainShape, isDisabled: false) == .manual)

        // On-demand via mach services only (no sockets/endpoints blocks).
        let machShape = """
            mach services = { "com.apple.xpc.thing" => 0x1 }
            program = /usr/libexec/xpc-helper
            """
        #expect(ServiceTypeSampler.classifyPrintOutput(machShape, isDisabled: false) == .manual)
    }

    @Test("automatic and disabled precedence unchanged")
    func flagsAndDisabledPrecedence() {
        let runatload = "properties = runatload | inferred program"
        #expect(ServiceTypeSampler.classifyPrintOutput(runatload, isDisabled: false) == .automatic)
        #expect(ServiceTypeSampler.classifyPrintOutput("keepalive = 1", isDisabled: false) == .automatic)
        // Disabled overrides even a RunAtLoad job.
        #expect(ServiceTypeSampler.classifyPrintOutput(runatload, isDisabled: true) == .disabled)
        // Unresolvable output stays unknown (dash) — the prober retries it.
        #expect(ServiceTypeSampler.classifyPrintOutput("", isDisabled: false) == .unknown)
        #expect(ServiceTypeSampler.classifyPrintOutput(
            "Could not find service.", isDisabled: false) == .unknown)
    }

    // MARK: - plist path extraction (Description column resolution)

    private let printShape = """
        gui/501/com.example.agent = {
            active count = 1
            path = /Library/LaunchAgents/com.example.agent.plist
            type = LaunchAgent
            program = /usr/bin/thing
            stdout path = /dev/null
            stderr path = /dev/null
            sockets = {
                path = /private/var/run/cupsd
            }
        }
        """

    @Test("parsePlistPath takes the top-level config line only")
    func plistPathExtraction() {
        #expect(ServiceTypeSampler.parsePlistPath(fromPrint: printShape)
                == "/Library/LaunchAgents/com.example.agent.plist")
        // Sockets-only `path =` (no .plist) → nil; never treat it as config.
        #expect(ServiceTypeSampler.parsePlistPath(
            fromPrint: "sockets = {\n\tpath = /private/var/run/cupsd\n}") == nil)
        // `stdout path = …` must not match even though it contains "path =".
        #expect(ServiceTypeSampler.parsePlistPath(fromPrint: "stdout path = /tmp/x.plist") == nil)
        #expect(ServiceTypeSampler.parsePlistPath(fromPrint: "") == nil)
    }

    @Test("comment reads the optional plist Comment key; absent → nil")
    func commentExtraction() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("svc-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        func writePlist(_ name: String, dict: [String: Any]) throws -> String {
            let url = dir.appendingPathComponent(name)
            let data = try PropertyListSerialization.data(
                fromPropertyList: dict, format: .xml, options: 0)
            try data.write(to: url)
            return url.path
        }

        let withComment = try writePlist("with.plist", dict: [
            "Label": "com.example.a",
            "Comment": "Example agent — keeps the thing running.",
        ])
        #expect(ServiceTypeSampler.comment(fromPlistAtPath: withComment)
                == "Example agent — keeps the thing running.")

        let withoutComment = try writePlist("without.plist", dict: ["Label": "com.example.b"])
        #expect(ServiceTypeSampler.comment(fromPlistAtPath: withoutComment) == nil)

        let blank = try writePlist("blank.plist", dict: ["Label": "c", "Comment": "   \n "])
        #expect(ServiceTypeSampler.comment(fromPlistAtPath: blank) == nil)

        // Missing file / non-plist junk → nil (honest dash), never a crash.
        #expect(ServiceTypeSampler.comment(fromPlistAtPath: dir.appendingPathComponent("ghost.plist").path) == nil)
    }

    @Test("classifyPlist: RunAtLoad/KeepAlive presence decides automatic vs manual")
    func plistClassification() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("svc-plist-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        func plist(_ dict: [String: Any]) -> URL {
            let url = dir.appendingPathComponent("\(UUID().uuidString).plist")
            try? PropertyListSerialization.data(fromPropertyList: dict, format: .xml, options: 0)
                .write(to: url)
            return url
        }

        #expect(ServiceTypeSampler.classifyPlist(
            plist(["Label": "a", "RunAtLoad": true]), isDisabled: false) == .automatic)
        #expect(ServiceTypeSampler.classifyPlist(
            plist(["Label": "b", "KeepAlive": ["NetworkState": true]]), isDisabled: false) == .automatic)
        #expect(ServiceTypeSampler.classifyPlist(
            plist(["Label": "c"]), isDisabled: false) == .manual)
        // print-disabled override wins over plist keys.
        #expect(ServiceTypeSampler.classifyPlist(
            plist(["Label": "d", "RunAtLoad": true]), isDisabled: true) == .disabled)
        // Unreadable plist → nil so the caller falls back to launchctl probing.
        #expect(ServiceTypeSampler.classifyPlist(
            dir.appendingPathComponent("ghost.plist"), isDisabled: false) == nil)
    }

    // MARK: - Incremental batching (per-tick probe budget)

    @Test("pendingLabels caps at the per-tick budget, listing order, skips cached")
    func batching() {
        let labels = ["a", "b", "c", "d", "e"]
        // First tick: budget 2 → first two in listing order.
        #expect(ServiceTypeSampler.pendingLabels(labels: labels, cached: [], max: 2) == ["a", "b"])
        // Second tick: a/b cached → next two; c resolved, e still queued.
        #expect(ServiceTypeSampler.pendingLabels(labels: labels, cached: ["a", "b"], max: 2)
                == ["c", "d"])
        // Everything cached → empty queue.
        #expect(ServiceTypeSampler.pendingLabels(labels: labels, cached: Set(labels), max: 60) == [])
        // Degenerate budgets are honest no-ops, not full sweeps.
        #expect(ServiceTypeSampler.pendingLabels(labels: labels, cached: [], max: 0) == [])
        #expect(ServiceTypeSampler.pendingLabels(labels: labels, cached: [], max: -1) == [])
        // Default tick budget exists and is bounded (never the old 300 one-shot).
        #expect(ServiceTypeProber.defaultMaxJobsPerTick == 60)
    }
}

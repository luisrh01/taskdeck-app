import Testing
import Foundation
@testable import TaskDeck

/// Fixture-driven coverage for the text bridges that have no dedicated suite:
/// GPUSampler.parseIOReg, ServiceTypeSampler launchctl parsers, UsersSampler
/// utmpx classification.

@Suite("Output parsers (ioreg / launchctl / utmpx)")
struct OutputParserTests {
    // MARK: - ioreg AGX PerformanceStatistics

    private func capture(_ text: String, _ pattern: String) -> String? {
        guard let re = try? NSRegularExpression(pattern: pattern),
              let m = re.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let r = Range(m.range(at: 1), in: text) else { return nil }
        return String(text[r])
    }

    @Test("fixture: AGX PerformanceStatistics → util + renderer match the dict text")
    func ioregFixture() throws {
        let text = try loadFixture("ioreg-agx.txt")
        let s = try #require(GPUSampler.parseIOReg(text))
        let dev = try #require(capture(text, #""Device Utilization %"=\s*(\d+(?:\.\d+)?)"#))
        let ren = try #require(capture(text, #""Renderer Utilization %"=\s*(\d+(?:\.\d+)?)"#))
        #expect(s.utilizationPercent == Double(dev)!)          // never fabricated
        #expect(s.rendererPercent == Double(ren)!)
    }

    @Test("ioreg junk → nil (no utilization key, no sample)")
    func ioregJunk() {
        #expect(GPUSampler.parseIOReg("no AGX in a VM\n") == nil)
        #expect(GPUSampler.parseIOReg("") == nil)
    }

    @Test("utilization is clamped into 0…100; odd shapes degrade honestly")
    func ioregClamp() throws {
        let weird = "x { \"Device Utilization %\"=140, \"Renderer Utilization %\"=-3 }"
        let s = try #require(GPUSampler.parseIOReg(weird))   // must still produce a sample
        #expect(s.utilizationPercent == 100)                 // min(max(util,0),100)
        #expect(s.rendererPercent == nil)                    // '-3' never matches the digit pattern
    }

    // MARK: - launchctl print-disabled

    @Test("fixture: system + gui domains classify with live-verified polarity")
    func printDisabledFixtures() throws {
        let sys = ServiceTypeSampler.parsePrintDisabled(
            try loadFixture("launchctl-print-disabled-system.txt"))
        #expect(sys["com.apple.ftpd"] == true)                 // disabled by default on macOS
        #expect(sys["com.apple.screensharing"] == false)       // explicit enabled override
        #expect(sys.count >= 10)
        #expect(Set(sys.values).isSubset(of: [true, false]))

        let gui = ServiceTypeSampler.parsePrintDisabled(
            try loadFixture("launchctl-print-disabled-gui.txt"))
        #expect(Set(gui.values).isSubset(of: [true, false]))
    }

    @Test("print-disabled: junk lines ignored, only => disabled|enabled parsed")
    func printDisabledJunk() {
        let text = """
            disabled services = {
                \"a\" => disabled
                \"b\" => enabled
                \"c\" => maybe              // unknown value — ignored
                not a quoted line
            }
        """
        let m = ServiceTypeSampler.parsePrintDisabled(text)
        #expect(m == ["a": true, "b": false])
    }

    // MARK: - launchctl print classification matrix

    private let runatloadShape = """
        properties = runatload | inferred program
        program = /usr/sbin/cfprefsd
        """
    private let keepaliveShape = """
        keepalive = 1
        program = /usr/libexec/taskgated
        """
    private let onDemandShape = """
        keepalive = 0
        sockets = {
            path = /private/var/run/cupsd
        }
        """
    private let endpointsShape = """
        endpoints = {
            "com.apple.xpc.service" = { }
        }
        """

    @Test("startup-type matrix: automatic / manual / disabled / unknown")
    func classifyMatrix() {
        #expect(ServiceTypeSampler.classifyPrintOutput(runatloadShape, isDisabled: false) == .automatic)
        #expect(ServiceTypeSampler.classifyPrintOutput(keepaliveShape, isDisabled: false) == .automatic)
        #expect(ServiceTypeSampler.classifyPrintOutput(onDemandShape, isDisabled: false) == .manual)
        #expect(ServiceTypeSampler.classifyPrintOutput(endpointsShape, isDisabled: false) == .manual)
        #expect(ServiceTypeSampler.classifyPrintOutput("", isDisabled: false) == .unknown)
        #expect(ServiceTypeSampler.classifyPrintOutput(
            "Could not find service.", isDisabled: false) == .unknown)
        #expect(ServiceTypeSampler.classifyPrintOutput(runatloadShape, isDisabled: true) == .disabled)
        // Disabled overrides everything, even a RunAtLoad job.
    }

    @Test("parseServiceLabels reads depth-1 rows of the first services block")
    func serviceLabels() {
        let text = """
            gui/501 = {
                services = {
                    424        - \tcom.apple.WindowServer
                    94963      - \tapplication.com.getdropbox.dropbox.42731
                }
            }
            """
        #expect(ServiceTypeSampler.parseServiceLabels(text) == [
            "com.apple.WindowServer", "application.com.getdropbox.dropbox.42731"])
    }

    // MARK: - utmpx session lines (UsersSampler)

    @Test("fixture: every real USER_PROCESS line classifies console/tty honestly")
    func utmpxFixture() throws {
        let text = try loadFixture("utmpx-sessions.txt")
        let userLines = text.split(separator: "\n").filter { $0.hasPrefix("7|") }  // USER_PROCESS
        #expect(userLines.contains { $0.contains("|console|") })   // GUI session exists here
        for line in userLines {
            let parts = line.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
            let tty = parts[2]
            let cls = UsersSampler.classifyLine(tty)
            #expect(cls.consoleSession == (tty == "console"))
            #expect(cls.state == (tty == "console" ? "Active" : "Disconnected"))
        }
        // ttysNNN lines must classify as Disconnected per documented mapping.
        #expect(userLines.contains { UsersSampler.classifyLine(
            String($0.split(separator: "|")[2])).state == "Disconnected" })
    }

    @Test("who fixture agrees with the utmpx dump (same sessions)")
    func whoFixture() throws {
        let who = try loadFixture("who.txt")
        #expect(who.split(separator: "\n").count == 3)   // console + two ttys on this host
        let utmpx = try loadFixture("utmpx-sessions.txt")
        for tty in ["console", "ttys000", "ttys002"] {
            #expect(who.contains(tty) && utmpx.contains("|\(tty)|"))
        }
    }

    @Test("perUIDUsage sums cpu + saturating mem per uid; parseUID honesty")
    func perUIDAggregation() {
        let rows: [(uid: UInt32, cpuPercent: Double, memBytes: UInt64)] = [
            (501, 1.5, 100), (501, 2.5, 200), (0, 10, 999), (501, 0.5, 300),
        ]
        let by = UsersSampler.perUIDUsage(rows: rows)
        #expect(by[501]?.cpu == 4.5 && by[501]?.memBytes == 600)
        #expect(by[0]?.cpu == 10 && by[0]?.memBytes == 999)
        #expect(by[502] == nil)                              // unseen uid absent, not zero
        #expect(UsersSampler.parseUID("501") == 501)
        #expect(UsersSampler.parseUID("") == nil)
        #expect(UsersSampler.parseUID("root") == nil)
    }
}

import Testing
import Foundation
@testable import TaskDeck

/// TopBridge against real macOS 27 `top -l 2 -stats pid,cpu,mem,command`
/// output (Fixtures/top-dual.txt, captured 2026-12-12 on this host).
///
/// The macOS 27 drift this suite locks in: the FIRST table reports %CPU = 0.0
/// for every process even under load, and the parser's last-occurrence-wins
/// rule makes the second (measured) table authoritative.

@Suite("TopBridge parse")
struct TopBridgeTests {
    // MARK: - Dual tables, last write wins

    @Test("same pid in both tables → second (measured) table wins")
    func lastWriteWins() {
        let text = """
        Processes: 3 total, 1 running, 2 sleeping, 10 threads
        PID    %CPU MEM   COMMAND
        424    0.0  189M  WindowServer
        1      0.0  32M   launchd
        PID    %CPU MEM    COMMAND
        424    15.0 2166M  WindowServer
        1      9.7  32M    launchd
        """
        let s = TopBridge.parse(text)
        #expect(s.usage[424]?.cpuPercent == 15.0)     // table-2 value, not the zero
        #expect(s.usage[424]?.memBytes == 2_166 * 1_048_576)
        #expect(s.usage[1]?.cpuPercent == 9.7)
    }

    // MARK: - '*' token

    @Test("'*' in the %CPU slot decodes to 0, never a crash or dash")
    func starCpuToken() {
        let text = """
        PID    %CPU MEM  COMMAND
        99     *    10M  mysteryd
        """
        let s = TopBridge.parse(text)
        #expect(s.usage[99]?.cpuPercent == 0)
        #expect(s.usage[99]?.memBytes == 10 * 1_048_576)
    }

    // MARK: - parseSize matrix

    @Test("parseSize: K/M/G/T binary units, bare bytes, junk → nil")
    func parseSizes() {
        #expect(TopBridge.parseSize("6544K") == 6_544 * 1_024)
        #expect(TopBridge.parseSize("37M") == 37 * 1_048_576)
        #expect(TopBridge.parseSize("1.2G") == UInt64(1.2 * 1_073_741_824))
        #expect(TopBridge.parseSize("512") == 512)                      // bare = bytes
        #expect(TopBridge.parseSize("5T") == UInt64(5) * 1_099_511_627_776)  // UInt64-both: mixed Int/UInt64? literal inference defeats #expect's ==
        #expect(TopBridge.parseSize("—") == nil)                        // em dash junk
        #expect(TopBridge.parseSize("") == nil)
        #expect(TopBridge.parseSize("abc") == nil)
        #expect(TopBridge.parseSize("-5M") == nil)                      // negative rejected
        // top's +/- delta markers ('647M+') are NOT stripped — the row is
        // dropped honestly rather than mis-parsed (existing production shape).
        #expect(TopBridge.parseSize("647M+") == nil)
    }

    // MARK: - Header capture

    @Test("'Processes: N total, …, T threads' header parsed")
    func processHeader() {
        let text = "Processes: 1226 total, 6 running, 1220 sleeping, 5783 threads \n"
        let s = TopBridge.parse(text)
        #expect(s.totalProcesses == 1226)
        #expect(s.totalThreads == 5783)
    }

    @Test("header absent → both totals nil (never fabricated)")
    func processHeaderAbsent() {
        let s = TopBridge.parse("PID    %CPU MEM  COMMAND\n7 1.0 4M x\n")
        #expect(s.totalProcesses == nil && s.totalThreads == nil)
    }

    // MARK: - Live fixture (top-dual.txt): macOS 27 all-zero first table

    /// Mirror of TopBridge.parse's row algorithm, kept here so the fixture
    /// test computes its OWN expected map from the ground-truth text — no
    /// hand-copied numbers, and future re-captures keep verifying.
    private struct Mirror {
        var usage: [pid_t: (cpu: Double, mem: UInt64)] = [:]   // last wins
        init(_ text: String) {
            for slice in text.split(whereSeparator: \.isNewline) {
                let line = slice.trimmingCharacters(in: .whitespaces)
                if line.hasPrefix("Processes:") { continue }
                let t = line.split(separator: " ", omittingEmptySubsequences: true)
                guard let pidIdx = t.firstIndex(where: { !$0.isEmpty && $0.allSatisfy(\.isNumber) }),
                      t.count > pidIdx + 2, let pid = pid_t(t[pidIdx]) else { continue }
                let cpu = Double(t[pidIdx + 1]) ?? 0
                guard let mem = size(t[pidIdx + 2]) else { continue }
                usage[pid] = (cpu, mem)
            }
        }
        func size(_ tok: Substring) -> UInt64? {
            guard let last = tok.last else { return nil }
            let num: Substring; let mult: Double
            switch last {
            case "K": num = tok.dropLast(); mult = 1_024
            case "M": num = tok.dropLast(); mult = 1_048_576
            case "G": num = tok.dropLast(); mult = 1_073_741_824
            case "T": num = tok.dropLast(); mult = 1_099_511_627_776
            default:  num = tok;             mult = 1
            }
            guard let v = Double(num), v >= 0 else { return nil }
            return UInt64(v * mult)
        }
    }

    @Test("fixture: dual-table capture parses; totals match header line")
    func fixtureTotals() throws {
        let text = try loadFixture("top-dual.txt")
        let s = TopBridge.parse(text)
        #expect(s.totalProcesses != nil && s.totalProcesses! > 300)
        #expect(s.totalThreads != nil && s.totalThreads! > 1000)
    }

    @Test("fixture: parsed usage == map recomputed from the text itself (last wins)")
    func fixtureLastWriteWins() throws {
        let text = try loadFixture("top-dual.txt")
        let s = TopBridge.parse(text)
        let m = Mirror(text)
        #expect(m.usage.count > 200)                    // sane capture size
        for (pid, exp) in m.usage {
            #expect(s.usage[pid]?.cpuPercent == exp.cpu, "pid \(pid) cpu")
            #expect(s.usage[pid]?.memBytes == exp.mem, "pid \(pid) mem")
        }
    }

    @Test("fixture: table 1 is the all-zero drift, table 2 carries real CPU")
    func fixtureDriftShape() throws {
        let text = try loadFixture("top-dual.txt")
        let tables = text.components(separatedBy: "PID ")   // preamble + two tables
        #expect(tables.count >= 3)
        func cpuSet(_ table: String) -> Set<Double> {
            var set: Set<Double> = []
            for slice in table.split(whereSeparator: \.isNewline) {
                let t = slice.trimmingCharacters(in: .whitespaces)
                    .split(separator: " ", omittingEmptySubsequences: true)
                guard let i = t.firstIndex(where: { $0.allSatisfy(\.isNumber) }),
                      t.count > i + 2, Double(t[i]) != nil,
                      let cpu = Double(t[i + 1]) else { continue }
                set.insert(cpu)
            }
            return set
        }
        #expect(cpuSet(tables[1]) == [0.0])             // drift: first table all zeros
        #expect(cpuSet(tables[2]).contains { $0 > 1.0 }) // second table: real values
    }
}

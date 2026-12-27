import Testing
import Foundation
@testable import TaskDeck

/// nettop parser edges beyond SamplerTests' happy paths: dots inside process
/// names (tailscale-style), empty CSV cells, and the two live fixtures
/// (macOS 27 batch CSV + legacy aligned columns).

@Suite("NetworkSampler nettop edges")
struct NettopEdgeTests {
    @Test("multi-dot tailscale name: pid comes off the LAST dot")
    func tailscaleStyleName() {
        let rows = NetworkSampler.parseNettop("io.tailscale.ipn.macsys.network-.16795,0,0,\n")
        #expect(rows.count == 1)
        #expect(rows[0].pid == 16795)
        #expect(rows[0].name == "io.tailscale.ipn.macsys.network-")
    }

    @Test("empty CSV cells ('a.1,,') are skipped silently — never a zero row")
    func emptyCellRow() {
        // splitNamePID succeeds but Int64("") fails → no legacy fallback match
        // either → row dropped quietly (documented parser behavior).
        #expect(NetworkSampler.parseNettop("a.1,,\n").isEmpty)
        let mixed = NetworkSampler.parseNettop("a.1,,\nb.2,10,20,\n")
        #expect(mixed.count == 1 && mixed[0].pid == 2)      // siblings still parse
    }

    @Test("fixture: live CSV capture — every data line yields a row, values verbatim")
    func csvFixture() throws {
        let text = try loadFixture("nettop-csv.txt")
        let rows = NetworkSampler.parseNettop(text)
        // Expected = every line shaped like name.pid,int,int, (computed from
        // the fixture itself; header/other lines excluded).
        let dataLines = text.split(separator: "\n").filter { line in
            line.contains(",") && !line.contains("bytes_in")
                && line.range(of: #"\.\d+,\d+,\d+,?$"#, options: .regularExpression) != nil
        }
        #expect(rows.count == dataLines.count)
        #expect(!rows.isEmpty && rows.count > 5)            // real host, plenty of procs

        // Spot-check the busiest-looking row against its own text line.
        if let mdns = dataLines.first(where: { $0.hasPrefix("mDNSResponder.") }) {
            let f = mdns.split(separator: ",")
            let parsed = try #require(rows.first { $0.pid == pid_t(f[0].split(separator: ".").last!) })
            #expect(parsed.name == "mDNSResponder")
            #expect(parsed.inBytes == Int64(f[1]))
            #expect(parsed.outBytes == Int64(f[2]))
        }
    }

    @Test("fixture: legacy aligned columns (recorded 2026-12-08) still parse")
    func legacyFixture() throws {
        let rows = NetworkSampler.parseNettop(try loadFixture("nettop-legacy-aligned.txt"))
        #expect(rows.count == 4)                            // incl. space-in-name row
        let apsd = try #require(rows.first { $0.pid == 394 })
        #expect(apsd.inBytes == Int64(1_631 * 1_024))       // KiB binary step
        let chrome = try #require(rows.first { $0.pid == 12345 })
        #expect(chrome.name == "Google Chrome Helper (Renderer)")
        #expect(chrome.inBytes == Int64(1_073_741_824))     // 1 GiB
    }

    @Test("CSV row without trailing comma parses too (tolerance)")
    func noTrailingComma() {
        let rows = NetworkSampler.parseNettop("xpcproxy.77,5,6\n")
        #expect(rows.count == 1 && rows[0].inBytes == 5 && rows[0].outBytes == 6)
    }
}

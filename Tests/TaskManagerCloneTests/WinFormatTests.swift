import Testing
import Foundation
@testable import TaskDeck

/// Boundary matrix for the Windows 11 display formats (WinFormat.swift:13-79).
/// Every expectation is the shipped behavior pinned from the source's own doc
/// comments: `25.1%`, `0.4%`, `0%`, `810.7 MB`, `4.9 MB/s` — nil is ALWAYS an
/// em dash, never a fabricated zero.

private let emDash = "—"

@Suite("WinFormat boundaries")
struct WinFormatTests {

    // MARK: percent (one decimal, ≤0.005 collapses to bare "0%")

    @Test("percent: nil dash, sub-threshold collapse, one-decimal rounding")
    func percent() {
        #expect(WinFormat.percent(nil) == emDash)
        #expect(WinFormat.percent(0) == "0%")
        #expect(WinFormat.percent(-3.2) == "0%")            // negatives never render
        #expect(WinFormat.percent(0.004) == "0%")           // below the 0.005 gate
        #expect(WinFormat.percent(0.005) == "0%")           // gate is <= (inclusive)
        #expect(WinFormat.percent(0.01) == "0.0%")          // just above: formats at 1 dp
        #expect(WinFormat.percent(0.4) == "0.4%")
        #expect(WinFormat.percent(25.1) == "25.1%")
        #expect(WinFormat.percent(105.9) == "105.9%")       // >100 allowed (multi-core)
    }

    @Test("percent0: rounds to integer, nil dash")
    func percent0() {
        #expect(WinFormat.percent0(nil) == emDash)
        #expect(WinFormat.percent0(71.4) == "71%")
        #expect(WinFormat.percent0(71.6) == "72%")
        #expect(WinFormat.percent0(0) == "0%")
    }

    // MARK: bytes (1024 steps, Windows labels)

    @Test("bytes: 1023 B stays bytes; 1024 flips to KB; unit steps exact")
    func bytes() {
        #expect(WinFormat.bytes(nil) == emDash)
        #expect(WinFormat.bytes(0) == "0 B")
        #expect(WinFormat.bytes(1_023) == "1023 B")         // last pure-byte value
        #expect(WinFormat.bytes(1_024) == "1.0 KB")         // first KB value
        #expect(WinFormat.bytes(1_048_576) == "1.0 MB")
        #expect(WinFormat.bytes(43_200_000) == "41.2 MB")   // ~"43.2 MB"-class value
        #expect(WinFormat.bytes(1_073_741_824) == "1.0 GB")
        #expect(WinFormat.bytes(810_700_000) == "773.1 MB") // 810.7e6 ≠ 810.7 MiB
        #expect(WinFormat.bytes(3 * 1_099_511_627_776) == "3.0 TB")
    }

    @Test("bytesGB: always GB, one decimal")
    func bytesGB() {
        #expect(WinFormat.bytesGB(nil) == emDash)
        #expect(WinFormat.bytesGB(1_073_741_824) == "1.0 GB")
        #expect(WinFormat.bytesGB(512 * 1_048_576) == "0.5 GB")
    }

    // MARK: bytesPerSec (always MB/s; anything <1 B/s is "0 MB/s")

    @Test("bytesPerSec: nil dash, sub-byte zero, 1.0 MB/s boundary")
    func bytesPerSec() {
        #expect(WinFormat.bytesPerSec(nil) == emDash)
        #expect(WinFormat.bytesPerSec(0) == "0 MB/s")
        #expect(WinFormat.bytesPerSec(0.5) == "0 MB/s")     // v<1 B/s → bare zero
        #expect(WinFormat.bytesPerSec(999) == "0.0 MB/s")   // ≥1 B/s takes the 1-dp format
        #expect(WinFormat.bytesPerSec(1_048_576) == "1.0 MB/s")
        #expect(WinFormat.bytesPerSec(4.9 * 1_048_576) == "4.9 MB/s")
    }

    // MARK: bitsPerSec (×8; 1 Mbps boundary is exclusive-below for Kbps)

    @Test("bitsPerSec: exactly 1 Mbps lands on the Mbps branch")
    func bitsPerSec() {
        #expect(WinFormat.bitsPerSec(nil) == emDash)
        #expect(WinFormat.bitsPerSec(0) == "0 Kbps")
        #expect(WinFormat.bitsPerSec(0.1) == "0 Kbps")      // 0.8 bits/s < 1
        #expect(WinFormat.bitsPerSec(1_024) == "8.2 Kbps")  // 8192 bits/s
        #expect(WinFormat.bitsPerSec(124_000) == "992.0 Kbps")    // just under 1 Mbps
        #expect(WinFormat.bitsPerSec(125_000) == "1.0 Mbps")     // ×8 = exactly 1e6
        #expect(WinFormat.bitsPerSec(125_000_000) == "1.0 Gbps") // ×8 = exactly 1e9
    }

    // MARK: uptime (d dropped below one day; zero-padded groups)

    @Test("uptime: 86399 s is still same-day, 86400 s opens the day column")
    func uptime() {
        #expect(WinFormat.uptime(0) == "0:00:00")
        #expect(WinFormat.uptime(3_661) == "1:01:01")
        #expect(WinFormat.uptime(86_399) == "23:59:59")     // last day-less second
        #expect(WinFormat.uptime(86_400) == "1:00:00:00")   // first with d:
        #expect(WinFormat.uptime(90_061) == "1:01:01:01")
        #expect(WinFormat.uptime(864_000) == "10:00:00:00")
    }

    @Test("integer: nil dash, plain digits (no grouping per refs)")
    func integer() {
        #expect(WinFormat.integer(nil) == emDash)
        #expect(WinFormat.integer(0) == "0")
        #expect(WinFormat.integer(57_787) == "57787")
    }
}

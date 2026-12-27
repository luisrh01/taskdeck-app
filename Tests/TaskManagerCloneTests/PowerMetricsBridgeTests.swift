import Testing
import Foundation
@testable import TaskDeck

/// Parser tests against REAL powermetrics output captured from the installed
/// helper daemon on this M4 Pro host (2026-12-09). Only GPU ms/s values were
/// scaled up where noted — every header, column layout and row shape is verbatim.

@Suite("PowerMetricsBridge")
struct PowerMetricsBridgeTests {
    private let gpuHeader =
        "Name                               ID     CPU ms/s  User%  Deadlines (<2 ms, 2-5 ms)  Wakeups (Intr, Pkg idle)  GPU ms/s"
    private let energyHeader =
        "Name                               ID     CPU ms/s  User%  Deadlines (<2 ms, 2-5 ms)  Wakeups (Intr, Pkg idle)  Energy Impact"

    @Test("GPU table: spaces-in-names, DEAD_TASKS skipped, ms/s → %")
    func gpuTable() {
        // Verbatim rows; WindowServer's GPU ms/s bumped from 0.00 to 125.00
        // (synthetic value, real format) to prove the ÷10 conversion.
        let text = """
        *** Running tasks ***

        \(gpuHeader)
        DEAD_TASKS                         -1     271.77    79.25  0.00    0.00               2.24    0.00              0.00
        Hermes Helper (Renderer)           26293  227.06    92.47  5.44    2.24               92.51   16.97             0.00
        WindowServer                       424    277.97    71.60  7.04    0.64               295.15  50.58             125.00
        io.tailscale.ipn.macsys.network-   16795  21.74     37.35  407.83  0.64               411.67  2.24              0.00

        **** Battery and backlight usage ****
        """
        let r = PowerMetricsBridge.parseRunningTasks(text)
        #expect(r.gpu[26293] == 0.0)                    // real zero survives
        #expect(r.gpu[424] == 12.5)                     // 125 ms/s → 12.5 %
        #expect(r.gpu[16795] == 0.0)                    // trailing-dash name ok
        #expect(r.gpu[-1] == nil && r.gpu[0] == nil)    // DEAD_TASKS/kernel skipped
        #expect(r.energy.isEmpty)                       // no Energy column here
    }

    @Test("Energy table: last column is Impact, not GPU (header disambiguation)")
    func energyTable() {
        let text = """
        \(energyHeader)
        Hermes Helper (Renderer)           26293  227.06    92.47  5.44    2.24               92.51   16.97             255.84
        WindowServer                       424    277.97    71.60  7.04    0.64               295.15  50.58             72.39
        """
        let r = PowerMetricsBridge.parseRunningTasks(text)
        #expect(r.energy[26293] == 255.84 && r.energy[424] == 72.39)
        #expect(r.gpu.isEmpty)                          // must NOT mislabel energy as GPU
    }

    @Test("system GPU residency parsed from verbatim line")
    func systemBusy() {
        let text = """
        GPU HW active frequency: 338 MHz
        GPU HW active residency:  15.82% (338 MHz:  16% 618 MHz:   0%)
        GPU idle residency:  84.18%
        """
        #expect(PowerMetricsBridge.parseSystemGpuBusy(text) == 15.82)
        #expect(PowerMetricsBridge.parseSystemGpuBusy("no gpu here") == nil)
    }

    @Test("reader: fresh files parse, stale dir yields nil")
    func reader() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("pmtest-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let gpu = """
        \(gpuHeader)
        WindowServer                       424    277.97    71.60  7.04    0.64               295.15  50.58             10.0
        """
        try gpu.write(to: dir.appendingPathComponent("process-gpu.raw"), atomically: true, encoding: .utf8)

        let snap = try #require(PowerMetricsBridge.read(directory: dir.path))
        #expect(snap.gpuByPid[424] == 1.0)              // 10 ms/s → 1 %

        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSinceNow: -60)],
            ofItemAtPath: dir.appendingPathComponent("process-gpu.raw").path)
        #expect(PowerMetricsBridge.read(directory: dir.path) == nil)   // stale ⇒ daemon dead
    }

    @Test("cluster clocks: P0-Cluster label wins; histogram max is the ceiling")
    func clusterClocks() {
        let text = """
        E-Cluster HW active frequency: 2184 MHz
        E-Cluster HW active residency:  80.6% (1020 MHz:  14% 2592 MHz:  52%)
        P0-Cluster HW active frequency: 3741 MHz
        P0-Cluster HW active residency:  44.0% (1260 MHz: 4.5% 4044 MHz:  13% 4512 MHz: 8.3%)
        """
        let c = PowerMetricsBridge.parseClusterClocks(text)
        #expect(c.currentMHz == 3741)
        #expect(c.maxBinMHz == 4512)
    }

    @Test("cluster clocks: falls back to E-Cluster when no P lines exist")
    func clusterClocksFallback() {
        let text = """
        E-Cluster HW active frequency: 1698 MHz
        E-Cluster HW active residency:  63.7% (1020 MHz: 28% 2352 MHz: 3.7%)
        """
        let c = PowerMetricsBridge.parseClusterClocks(text)
        #expect(c.currentMHz == 1698)
        #expect(c.maxBinMHz == 2352)
    }
}

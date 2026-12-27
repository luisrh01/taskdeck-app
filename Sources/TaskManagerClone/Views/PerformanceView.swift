import SwiftUI
import Darwin

/// Performance components shown in the left rail (Windows 11 order).
enum PerfComponent: Hashable {
    case cpu
    case memory
    case disk
    case network(Int)  // index into engine.adapters
    case gpu
}

// MARK: - File-local sysctl helpers (no cross-file coupling)

private enum PerfSysctl {
    /// Kernel boot time → Windows-style uptime "d:hh:mm:ss" (ref format
    /// "0:00:01:45"), or dash. Formatted locally so WinFormat stays untouched.
    static func uptimeString() -> String {
        var tv = timeval()
        var size = MemoryLayout<timeval>.stride
        // sysctlbyname form: the mib/withMemoryRebound form returns ENOENT on macOS 27.
        guard sysctlbyname("kern.boottime", &tv, &size, nil, 0) == 0,
              size == MemoryLayout<timeval>.stride else { return WinFormat.dash }
        let boot = Date(timeIntervalSince1970: TimeInterval(tv.tv_sec))
        let s = Int(Date().timeIntervalSince(boot))
        let (d, rem) = (s / 86_400, s % 86_400)
        let (h, m, sec) = (rem / 3600, (rem % 3600) / 60, rem % 60)
        return String(format: "%d:%02d:%02d:%02d", d, h, m, sec)
    }

    /// Hardware model name (e.g. "MacBookPro18,x") for the GPU subtitle, or nil.
    static func hardwareModel() -> String? {
        var size = 0
        guard sysctlbyname("hw.model", nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buf = [CChar](repeating: 0, count: size)
        guard sysctlbyname("hw.model", &buf, &size, nil, 0) == 0 else { return nil }
        return String(decoding: buf.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) },
                      as: UTF8.self)
    }

    static func intSysctl(_ name: String) -> Int? {
        var v: Int64 = 0
        var size = MemoryLayout<Int64>.stride
        guard sysctlbyname(name, &v, &size, nil, 0) == 0 else { return nil }
        return Int(v)
    }

    /// Windows "CPU cores" with the P/E split: hw.perflevel0.physicalcpu are
    /// performance cores, perflevel1 efficiency (Apple Silicon). nil on
    /// machines without perflevel sysctls → plain core count instead.
    static func coreSplit() -> (p: Int, e: Int)? {
        guard let p = intSysctl("hw.perflevel0.physicalcpu"),
              let e = intSysctl("hw.perflevel1.physicalcpu") else { return nil }
        return (p, e)
    }

    /// Windows "Handles" = total kernel-object handles system-wide (Windows keeps a
    /// per-process handle table). XNU has no global handle table; the closest public
    /// aggregate is kern.num_files — every open file-table entry system-wide
    /// (files, sockets, pipes). Documented analog, real counter.
    static func handles() -> Int? { intSysctl("kern.num_files") }

    /// MHz → "4.51 GHz" (Windows style, 2 decimals); nil → dash.
    static func ghz(_ mhz: Int?) -> String {
        guard let mhz, mhz > 0 else { return WinFormat.dash }
        return String(format: "%.2f GHz", Double(mhz) / 1000.0)
    }
}

/// Windows 11 Task Manager Performance page, matched to Build/ref pixel samples:
/// component rail of hairline cards (sparkline LEFT, title+summary RIGHT;
/// selected card #CDE0FC tint + accent border) beside a detail pane (28px title,
/// gray subtitle, large area-fill graph with "60 seconds" caption, and a
/// two-label/value-pairs-per-row metrics footer with thin dividers).
struct PerformanceView: View {
    @Environment(Engine.self) private var engine
    @State private var selection: PerfComponent = LaunchConfig.perfOverride ?? .cpu
    /// Win11 "Change graph to → Logical processors" toggle (CPU page only).
    @State private var perCoreMode = LaunchConfig.perCoreOverride   // QA: --percore

    var body: some View {
        HStack(spacing: 0) {
            rail
                .frame(width: 216)

            Rectangle()
                .fill(Fluent.hairline)
                .frame(width: 1)

            detail
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .background(Fluent.windowBG)
        // macOS draws the WindowGroup title ('TaskDeck') as an inline
        // header over the detail pane — it sat ON TOP of the CPU rail tile.
        // Other pages keep their own big headers; Performance shows 'CPU' etc.
        .toolbar(removing: .title)
    }

    // MARK: Rail (scrollable component tiles)

    private var rail: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 7) {
                tile(.cpu, title: "CPU",
                      summary: WinFormat.percent0(engine.cpuTotalPercent),
                      series: engine.history.cpu.elements,
                      line: Fluent.graphCPU, area: Fluent.perfCPUArea,
                      fixedScale: 100)

                tile(.memory, title: "Memory",
                      summary: memorySummary(),
                      series: engine.history.memoryPercent.elements,
                      line: Fluent.graphMemory, area: Fluent.perfMemoryArea,
                      fixedScale: 100)

                tile(.disk, title: diskTileTitle(),
                      summary: diskTileSummary(),
                      series: engine.history.diskActivePercent.elements,
                      line: Fluent.graphDisk, area: Fluent.perfDiskArea,
                      fixedScale: 100)

                ForEach(Array(engine.adapters.indices), id: \.self) { idx in
                    tile(.network(idx), title: engine.adapters[idx].displayName,
                          summary: networkSummary(for: idx),
                          series: networkSeries(for: idx),
                          line: Fluent.graphNetwork, area: Fluent.perfNetworkArea,
                          fixedScale: nil)
                }

                tile(.gpu, title: "GPU 0",
                      summary: gpuTileSummary(),
                      series: engine.history.gpu.elements,
                      line: Fluent.graphGPU, area: Fluent.perfGPUArea,
                      fixedScale: 100)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 10)
        }
    }

    /// Win11 tile: rounded hairline card; sparkline graph on the LEFT,
    /// title + summary text on the RIGHT. Selected: #CDE0FC tint + accent border.
    @ViewBuilder
    private func tile(_ comp: PerfComponent, title: String, summary: String,
                      series: [Double], line: Color, area: Color,
                      fixedScale: Double?) -> some View {
        let isSelected = selection == comp
        Button {
            selection = comp
        } label: {
            HStack(spacing: 10) {
                Sparkline(values: series, line: line, area: area, fixedScale: fixedScale)
                    .frame(width: 64, height: 34)

                VStack(alignment: .leading, spacing: 3) {
                    Text(title)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Fluent.perfTextPrimary)
                        .lineLimit(1)
                    Text(summary)
                        .font(.system(size: 11))
                        .foregroundStyle(Fluent.secondaryText)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 9)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(isSelected ? Fluent.perfTileSelected : Fluent.card)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(isSelected ? Fluent.accent : Fluent.perfTileBorder,
                                  lineWidth: isSelected ? 1.5 : 1)
            )
            .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    private func diskTileTitle() -> String {
        if let info = engine.diskInfo, let name = info.mediaName {
            return "Disk 0 (\(name))"
        }
        return "Disk 0"
    }

    private func memorySummary() -> String {
        guard let m = engine.memory else { return WinFormat.dash }
        let usedGB = WinFormat.bytesGB(m.inUseBytes)
        let totalGB = WinFormat.bytesGB(m.totalBytes)
        let pct = WinFormat.percent0(WinMemory.percentOfUsed(m))
        return "\(usedGB)/\(totalGB) (\(pct))"
    }

    private func diskTileSummary() -> String {
        let type: String
        if let info = engine.diskInfo {
            type = info.isSSD ? "SSD" : "HDD"
        } else {
            type = WinFormat.dash
        }
        let active = WinFormat.percent0(engine.diskRates?.activeTimePercent)
        return "\(type) \(active)"
    }

    /// Combined send+receive history in bits/sec for one adapter (aligned on the
    /// newest sample; missing side reads 0 — honest approximation of Windows'
    /// two-curve graph with one buffer pair).
    private func networkSeries(for idx: Int) -> [Double] {
        guard idx < engine.adapters.count else { return [] }
        let send = engine.history.netSendBps.elements
        let recv = engine.history.netRecvBps.elements
        let n = max(send.count, recv.count)
        guard n > 0 else { return [] }
        var out = [Double](repeating: 0, count: n)
        for i in 0..<n {
            let s = i >= n - send.count ? send[i - (n - send.count)] : 0
            let r = i >= n - recv.count ? recv[i - (n - recv.count)] : 0
            out[i] = (s + r) * 8
        }
        return out
    }

    private func networkSummary(for idx: Int) -> String {
        guard idx < engine.adapters.count else { return WinFormat.dash }
        let a = engine.adapters[idx]
        let send = WinFormat.bitsPerSec(a.sendBytesPerSec)
        let recv = WinFormat.bitsPerSec(a.receiveBytesPerSec)
        return "S: \(send)  R: \(recv)"
    }

    private func gpuTileSummary() -> String {
        // AGX utilization when readable (Win11 tile: 'GPU 0  N%').
        WinFormat.percent0(engine.gpuPercent)
    }

    // MARK: Detail pane

    /// Scrolls vertically when the window is too short for graph + footer;
    /// `.frame(minHeight: geo.size.height)` reproduces the old fill behavior
    /// whenever everything fits, and the graph only then expands greedily.
    private var detail: some View {
        GeometryReader { geo in
            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 0) {
                    header
                        .padding(.horizontal, 24)
                        .padding(.top, 18)
                        .padding(.bottom, 10)

                    if case .cpu = selection, perCoreMode {
                        // Win11 "logical processors" graph mode: one mini sparkline
                        // per logical core in place of the aggregate curve (G12).
                        PerCoreGraphGrid(coreHistory: engine.perCoreHistory,
                                         livePercent: engine.perCorePercent)
                            .padding(.horizontal, 24)
                            .frame(minHeight: 200)
                    } else {
                        DetailGraph(series: detailSeries(),
                                    secondSeries: detailSecondSeries(),
                                    line: detailColor, area: detailAreaColor,
                                    isPercent: detailIsPercent,
                                    axisFmt: detailIsPercent ? { WinFormat.percent0($0) } : { WinFormat.bitsPerSec($0) })
                            .padding(.horizontal, 24)
                            .frame(minHeight: 180, maxHeight: .infinity)
                    }

                    if case .memory = selection {
                        MemoryCompositionBar(appsBytes: engine.appsBytes, memory: engine.memory)
                            .padding(.horizontal, 24)
                    }

                    metricsFooter
                        .padding(.horizontal, 24)
                        .padding(.top, 14)
                }
                .frame(minWidth: geo.size.width, minHeight: geo.size.height,
                       alignment: .topLeading)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// Big title left, hardware name right; gray subtitle beneath
    /// ("​% Utilization" on the CPU page, exact string from the ref).
    /// The CPU page also carries the Win11 "logical processors" graph-mode
    /// toggle (Windows hides it in the graph right-click menu; a visible
    /// small toggle keeps it discoverable without a context menu).
    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline) {
                Text(detailTitle)
                    .font(.system(size: 28, weight: .semibold))
                    .foregroundStyle(Fluent.perfTextPrimary)
                Spacer()
                if case .cpu = selection {
                    perCoreToggle
                }
                Text(detailHardware)
                    .font(.system(size: 12))
                    .foregroundStyle(Fluent.secondaryText)
            }
            Text(detailSubtitle)
                .font(.system(size: 12))
                .foregroundStyle(Fluent.secondaryText)
        }
    }

    /// Small pill toggle: aggregate graph ⇄ per-logical-core grid (Win11 G12).
    private var perCoreToggle: some View {
        Button {
            perCoreMode.toggle()
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "rectangle.split.2x2")
                    .font(.system(size: 11))
                Text("Per core")
                    .font(.system(size: 11, weight: .medium))
            }
            .foregroundStyle(perCoreMode ? Fluent.accent : Fluent.secondaryText)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(perCoreMode ? Fluent.perfTileSelected : Color.clear)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .strokeBorder(perCoreMode ? Fluent.accent : Fluent.hairline, lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
        .help(perCoreMode
              ? "Switch back to the aggregate CPU graph"
              : "Windows 11: right-click the CPU graph → Change graph to → Logical processors")
    }

    private var detailTitle: String {
        switch selection {
        case .cpu:      "CPU"
        case .memory:   "Memory"
        case .disk:     diskTileTitle()
        case .network(let idx):
            idx < engine.adapters.count ? engine.adapters[idx].displayName : WinFormat.dash
        case .gpu:      "GPU 0"
        }
    }

    private var detailSubtitle: String {
        switch selection {
        case .cpu:      "% Utilization"
        case .memory:   "% In use"
        case .disk:     "% Active time"
        case .network:  "Network throughput"
        case .gpu:      "% Utilization"
        }
    }

    private var detailHardware: String {
        switch selection {
        case .cpu:
            return PerfSysctl.hardwareModel() ?? WinFormat.dash
        case .memory:
            if let m = engine.memory { return WinFormat.bytesGB(m.totalBytes) }
            return WinFormat.dash
        case .disk:
            if let info = engine.diskInfo {
                return info.isSSD ? "SSD" : "HDD"
            }
            return WinFormat.dash
        case .network(let idx):
            return idx < engine.adapters.count ? engine.adapters[idx].displayName : WinFormat.dash
        case .gpu:
            return PerfSysctl.hardwareModel() ?? WinFormat.dash
        }
    }

    private func detailSeries() -> [Double] {
        switch selection {
        case .cpu:      engine.history.cpu.elements
        case .memory:   engine.history.memoryPercent.elements
        case .disk:     engine.history.diskActivePercent.elements
        case .network(let idx): networkSeries(for: idx)
        case .gpu:      engine.history.gpu.elements
        }
    }

    /// Second (receive) curve for the Ethernet dual-line graph; nil otherwise.
    private func detailSecondSeries() -> [Double]? {
        guard case .network = selection else { return nil }
        let recv = engine.history.netRecvBps.elements
        return recv.isEmpty ? nil : recv
    }

    private var detailColor: Color {
        switch selection {
        case .cpu:      Fluent.graphCPU
        case .memory:   Fluent.graphMemory
        case .disk:     Fluent.graphDisk
        case .network:  Fluent.graphNetwork
        case .gpu:      Fluent.graphGPU
        }
    }

    private var detailAreaColor: Color {
        switch selection {
        case .cpu:      Fluent.perfCPUArea
        case .memory:   Fluent.perfMemoryArea
        case .disk:     Fluent.perfDiskArea
        case .network:  Fluent.perfNetworkArea
        case .gpu:      Fluent.perfGPUArea
        }
    }

    private var detailIsPercent: Bool {
        switch selection {
        case .cpu, .memory, .disk: true
        case .network: false
        case .gpu: true
        }
    }

    // MARK: Metrics footer (Win11: label/value pairs across the width,
    // gray small labels + larger semibold values, thin full-width dividers)

    @ViewBuilder
    private var metricsFooter: some View {
        switch selection {
        case .cpu:
            cpuMetrics
        case .memory:
            memoryMetrics
        case .disk:
            diskMetrics
        case .network(let idx):
            networkMetrics(idx)
        case .gpu:
            gpuMetrics
        }
    }

    @ViewBuilder
    private var cpuMetrics: some View {
        footerRow([
            ("Utilization", WinFormat.percent0(engine.cpuTotalPercent)),
            // Live P-cluster clock from the powermetrics helper (nil → dash
            // until the helper's first fresh sample).
            ("Speed", PerfSysctl.ghz(engine.pmSnapshot?.clusterCurrentMHz)),
        ])
        footerDivider
        footerRow([
            ("Processes", WinFormat.integer(engine.totalProcesses)),
            ("Threads", WinFormat.integer(engine.totalThreads)),
            // Windows handle-table analog: kern.num_files (see PerfSysctl doc).
            ("Handles", WinFormat.integer(PerfSysctl.handles())),
        ])
        footerDivider
        footerRow([
            // Apple Silicon has no nominal-clock sysctl; highest supported
            // operating point from the powermetrics residency histogram.
            ("Base speed", PerfSysctl.ghz(engine.pmSnapshot?.clusterMaxMHz)),
            // "Sockets" omitted: no socket-count API exists (all macOS hardware
            // is single-socket) — hidden per hide-when-valueless rule, not dashed.
        ])
        footerDivider
        let coreText: String = {
            if let (p, e) = PerfSysctl.coreSplit() { return "\(p + e) (\(p)P, \(e)E)" }
            return WinFormat.integer(engine.perCorePercent.isEmpty ? nil : engine.perCorePercent.count)
        }()
        footerRow([
            ("CPU cores", coreText),
            ("Virtual machine", CPUSampler.isVirtualMachine() ? "Yes" : "No"),
        ])
        footerDivider
        let caches = CPUSampler.cacheSizes()
        // L3 row omitted when the chip exposes none (hide-when-valueless).
        let cacheRow: [(String, String)] = [
            ("L1 cache", Self.cacheString(caches.l1KB)),
            ("L2 cache", Self.cacheString(caches.l2KB)),
        ] + (caches.l3KB.map { [("L3 cache", Self.cacheString($0))] } ?? [])
        footerRow(cacheRow)
        footerDivider
        footerRow([
            ("Up time", PerfSysctl.uptimeString()),
            ("", ""),
        ])
    }

    @ViewBuilder
    private var memoryMetrics: some View {
        if let m = engine.memory {
            // Activity Monitor-style rows; every value from real counters.
            let inUse = WinFormat.bytes(m.inUseBytes)
            let compressed = WinFormat.bytes(m.compressedBytes)
            footerRow([
                ("In use (Compressed)", "\(inUse) (\(compressed))"),
                ("Available", WinFormat.bytes(m.availableBytes)),
            ])
            footerDivider
            footerRow([
                ("App memory", WinFormat.bytes(engine.appsBytes)),
                ("Wired", WinFormat.bytes(m.wiredBytes)),
            ])
            footerDivider
            footerRow([
                ("Cached", WinFormat.bytes(m.cachedBytes)),
                ("Compressed", compressed),
            ])
            footerDivider
            footerRow([
                ("Swap used",
                 "\(WinFormat.bytes(m.swapUsedBytes)) of \(WinFormat.bytes(m.swapTotalBytes))"),
                // Derived label from real percent-used math (no macOS API for a
                // Windows-style pressure level); thresholds 70/88 % are ours.
                ("Memory pressure", {
                    let pct = WinMemory.percentOfUsed(m)
                    return pct < 70 ? "Low" : (pct < 88 ? "Medium" : "High")
                }()),
            ])
        } else {
            Text(WinFormat.dash)
                .foregroundStyle(Fluent.secondaryText)
        }
    }

    @ViewBuilder
    private var diskMetrics: some View {
        if let info = engine.diskInfo {
            let rates = engine.diskRates
            footerRow([
                ("Active time", WinFormat.percent0(rates?.activeTimePercent)),
                ("Average response time", rates.flatMap { r -> String? in
                    guard let ms = r.responseTimeMS else { return nil }
                    return String(format: "%.1f ms", ms)
                } ?? WinFormat.dash),
            ])
            footerDivider
            footerRow([
                ("Read speed", WinFormat.bytesPerSec(rates?.readBytesPerSec)),
                ("Write speed", WinFormat.bytesPerSec(rates?.writeBytesPerSec)),
            ])
            footerDivider
            footerRow([
                ("Capacity", WinFormat.bytesGB(info.capacityBytes)),
                ("Formatted", WinFormat.bytesGB(info.capacityBytes)),
            ])
            footerDivider
            footerRow([
                ("System disk", info.isSystemDisk ? "Yes" : "No"),
                // macOS has no per-volume page file; system-managed swap is the
                // honest analog (Activity Monitor's own notion of paged storage).
                ("Page file", engine.memory.map { m in
                    WinFormat.bytes(m.swapUsedBytes) + ", managed"
                } ?? WinFormat.dash),
            ])
            footerDivider
            footerRow([
                ("Type", info.isSSD ? "SSD" : "HDD"),
                ("", ""),
            ])
        } else {
            Text(WinFormat.dash)
                .foregroundStyle(Fluent.secondaryText)
        }
    }

    @ViewBuilder
    private func networkMetrics(_ idx: Int) -> some View {
        if idx < engine.adapters.count {
            let a = engine.adapters[idx]
            footerRow([
                ("Send", WinFormat.bitsPerSec(a.sendBytesPerSec)),
                ("Receive", WinFormat.bitsPerSec(a.receiveBytesPerSec)),
            ])
            footerDivider
            footerRow([
                ("Adapter name", a.displayName),
                ("Connection type",
                 a.displayName.localizedCaseInsensitiveContains("Wi-Fi") ? "Wi-Fi" : "Ethernet"),
            ])
            footerDivider
            footerRow([
                ("IPv4 addresses", a.ipv4s.isEmpty ? (a.ipv4 ?? WinFormat.dash)
                    : a.ipv4s.joined(separator: ", ")),
            ])
            footerRow([
                ("IPv6 addresses", a.ipv6s.isEmpty ? WinFormat.dash
                    : a.ipv6s.joined(separator: ", ")),
            ])
            footerDivider
            footerRow([
                // Wi-Fi exposes no public link speed → honest dash (Ethernet only).
                ("Link speed", a.linkSpeedMbps.map { String(format: "%.0f Mbps", $0) }
                    ?? WinFormat.dash),
                ("IPv4 DNS", engine.dnsServers.isEmpty ? WinFormat.dash : engine.dnsServers[0]),
            ])
        } else {
            Text(WinFormat.dash)
                .foregroundStyle(Fluent.secondaryText)
        }
    }

    @ViewBuilder
    private var gpuMetrics: some View {
        // Win11 GPU-page parity, translated to real Apple Silicon telemetry:
        // AGX PerformanceStatistics device/renderer/tiler (unprivileged) plus the
        // live “In use system memory” counter — the earlier “no public API” verdict
        // was WRONG; that key IS in the same dict (fixed 2026-12-11). DirectX rows
        // replaced by their Metal analogs.
        let hw = engine.gpuHardwareInfo
        footerRow([
            ("Utilization", WinFormat.percent0(engine.gpuPercent)),
            ("Renderer utilization", WinFormat.percent0(engine.gpuRendererPercent)),
        ])
        footerDivider
        footerRow([
            // Live GPU memory pressure (AGX unified pool; Activity Monitor parity).
            ("GPU memory in use", engine.gpuMemoryInUseBytes.map(WinFormat.bytes) ?? WinFormat.dash),
            ("Tiler utilization", WinFormat.percent0(engine.gpuTilerPercent)),
        ])
        footerDivider
        footerRow([
            // Apple Silicon pool IS system RAM (unified memory) — Windows'
            // “Shared GPU memory” analog stated honestly.
            ("Shared GPU memory", engine.memory.map { WinFormat.bytesGB($0.totalBytes) }
                ?? WinFormat.dash),
        ])
        footerDivider
        footerRow([
            ("Metal working set", hw.map { WinFormat.bytesGB($0.maxWorkingSetBytes) }
                ?? WinFormat.dash),
            ("Driver", hw?.deviceName ?? WinFormat.dash),
        ])
        footerDivider
        footerRow([
            ("Metal version", hw.map { $0.metal3 ? "Metal 3" : "Metal 2" } ?? WinFormat.dash),
        ])
    }

    /// Per-core cache size string from sysctl KB values (128 → '128 KB',
    /// 4096 → '4 MB'); nil → honest dash (some chips omit L3).
    static func cacheString(_ kb: Int?) -> String {
        guard let kb else { return WinFormat.dash }
        return kb >= 1024 && kb % 1024 == 0 ? "\(kb / 1024) MB" : "\(kb) KB"
    }

    /// One footer row: up to three 'label value' pairs spread across the width.
    /// Labels gray + small; values larger semibold (Win11 hierarchy).
    @ViewBuilder
    private func footerRow(_ pairs: [(String, String)]) -> some View {
        HStack(spacing: 0) {
            ForEach(Array(pairs.enumerated()), id: \.offset) { _, pair in
                HStack(spacing: 6) {
                    if !pair.0.isEmpty {
                        Text(pair.0)
                            .font(.system(size: 12))
                            .foregroundStyle(Fluent.secondaryText)
                    }
                    if !pair.1.isEmpty {
                        Text(pair.1)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(Fluent.perfTextPrimary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(.vertical, 7)
    }

    private var footerDivider: some View {
        Rectangle()
            .fill(Fluent.hairline)
            .frame(height: 1)
    }
}

// MARK: - Memory composition bar (Activity Monitor-style stacked segments)

/// Stacked proportional bar for the Memory page: Apps / Wired / Compressed /
/// Cached / Free widths come from real MemoryStats bytes. Legend dots below.
private struct MemoryCompositionBar: View {
    let appsBytes: UInt64
    let memory: MemoryStats?

    var body: some View {
        if let m = memory, m.totalBytes > 0 {
            let total = Double(m.totalBytes)
            let others = Double(appsBytes) + Double(m.wiredBytes)
                + Double(m.compressedBytes) + Double(m.cachedBytes)
            let free = max(0, total - others)
            // Segments in draw order; zero-width segments simply vanish.
            let segs: [(String, Color, Double)] = [
                ("Apps", Fluent.graphMemory, Double(appsBytes)),
                ("Wired", .cyan, Double(m.wiredBytes)),
                ("Compressed", .orange, Double(m.compressedBytes)),
                ("Cached", .green, Double(m.cachedBytes)),
                ("Free", Win11Tokens.hover, free),
            ]
            VStack(alignment: .leading, spacing: 6) {
                GeometryReader { geo in
                    HStack(spacing: 0) {
                        ForEach(Array(segs.enumerated()), id: \.offset) { _, seg in
                            Rectangle()
                                .fill(seg.1)
                                .frame(width: geo.size.width * CGFloat(seg.2 / total))
                        }
                    }
                }
                .frame(height: 14)
                .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .strokeBorder(Fluent.hairline, lineWidth: 1)
                )

                // Legend: small color dot + label per segment.
                HStack(spacing: 14) {
                    ForEach(Array(segs.enumerated()), id: \.offset) { _, seg in
                        HStack(spacing: 5) {
                            Circle()
                                .fill(seg.1)
                                .frame(width: 7, height: 7)
                            Text(seg.0)
                                .font(.system(size: 11))
                                .foregroundStyle(Fluent.secondaryText)
                        }
                    }
                }
            }
        }
    }
}

// MARK: - Sparkline (rail tile mini-graph with area fill under the line)

private struct Sparkline: View {
    let values: [Double]
    let line: Color
    let area: Color
    /// Fixed y-scale (100 for percent graphs); nil → autoscale to data max.
    let fixedScale: Double?

    var body: some View {
        Canvas { ctx, size in
            guard values.count > 1 else { return }
            let maxY = fixedScale ?? max(values.max() ?? 1, 1) * 1.15
            guard maxY > 0 else { return }
            let stepX = size.width / CGFloat(values.count - 1)

            var path = Path()
            for (i, v) in values.enumerated() {
                let clamped = min(max(v, 0), maxY)
                let x = CGFloat(i) * stepX
                let y = size.height * (1 - CGFloat(clamped / maxY))
                if i == 0 { path.move(to: CGPoint(x: x, y: y)) }
                else { path.addLine(to: CGPoint(x: x, y: y)) }
            }

            var fill = path
            fill.addLine(to: CGPoint(x: size.width, y: size.height))
            fill.addLine(to: CGPoint(x: 0, y: size.height))
            fill.closeSubpath()
            ctx.fill(fill, with: .color(area))
            ctx.stroke(path, with: .color(line),
                       style: StrokeStyle(lineWidth: 1.25, lineJoin: .round))
        }
    }
}

// MARK: - Per-core graph grid (Win11 "Change graph to → Logical processors", G12)

/// Grid of one mini-sparkline per logical core. Each tile: "CPU n" label +
/// live %, accent line over the surface bg, hairline border, ~64pt tall.
/// Columns adapt to width (2 up to 4). Data comes from Engine's shared
/// per-core ring `perCoreHistory` (M5a follow-up; survives page switches,
/// empty until the first per-core tick is published). macOS exposes no
/// parked-core state, so — unlike Windows — there is no parked hover detail;
/// every tile always shows a live curve.
private struct PerCoreGraphGrid: View {
    /// Outer = cores, inner = oldest → newest (≤60 samples per core).
    let coreHistory: [[Double]]
    /// Latest published per-core values (live % readout; may be one tick ahead).
    let livePercent: [Double]
    /// 'P'/'E' per logical core from IOPlatformDevice; nil → plain "Core N" labels.
    private static let coreTypes: [String]? = CoreTopology.clusterTypes()

    /// Cluster letter for a core index, bounds-safe (helper form keeps the
    /// ViewBuilder expression trivial — an inline optional-chaining ternary
    /// blew the type-checker timeout here).
    private func cluster(for core: Int) -> String? {
        guard let types = Self.coreTypes, core < types.count else { return nil }
        return types[core].isEmpty ? nil : types[core]   // "" = registry gap
    }

    var body: some View {
        if coreHistory.isEmpty {
            // First tick hasn't produced a per-core sample yet (CPUSampler
            // needs two reads for a delta). Honest placeholder, no fake data.
            Text("Waiting for per-core CPU samples…")
                .font(.system(size: 12))
                .foregroundStyle(Fluent.secondaryText)
                .frame(height: 64, alignment: .center)
                .frame(maxWidth: .infinity)
        } else {
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 170, maximum: 320),
                                             spacing: 8)],
                          spacing: 8) {
                    ForEach(coreHistory.indices, id: \.self) { core in
                        PerCoreTile(index: core,
                                    series: coreHistory[core],
                                    livePercent: core < livePercent.count ? livePercent[core] : nil,
                                    clusterType: cluster(for: core))
                    }
                }
                .padding(.vertical, 2)
            }
            .frame(maxHeight: 380)
        }
    }
}

/// One core's tile in the per-core grid.
private struct PerCoreTile: View {
    let index: Int
    /// Oldest → newest samples for this core (≤60).
    let series: [Double]
    /// Live percent for the label; nil → dash (never fabricate a readout).
    let livePercent: Double?
    /// 'P'/'E' cluster of this logical core; nil → no suffix.
    let clusterType: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline) {
                Text(clusterType.map { "Core \(index) (\($0))" } ?? "Core \(index)")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Fluent.perfTextPrimary)
                Spacer(minLength: 4)
                Text(WinFormat.percent0(livePercent))
                    .font(.system(size: 11))
                    .foregroundStyle(Fluent.secondaryText)
            }
            Sparkline(values: series, line: Fluent.graphCPU,
                      area: Fluent.perfCPUArea.opacity(0.55), fixedScale: 100)
                .frame(height: 44)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(Fluent.perfGraphPanel)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .strokeBorder(Fluent.perfTileBorder, lineWidth: 1)
        )
    }
}

// MARK: - Detail graph (large 60-second window)

private struct DetailGraph: View {
    let series: [Double]
    /// Second curve (Ethernet receive); drawn dashed when present.
    let secondSeries: [Double]?
    let line: Color
    let area: Color
    let isPercent: Bool
    /// Axis label format for non-percent graphs (network bits/sec by default).
    var axisFmt: (Double) -> String = { WinFormat.bitsPerSec($0) }

    /// Hover x-position in graph points; nil when the pointer is outside.
    @State private var hoverX: CGFloat? = nil

    var body: some View {
        Canvas { ctx, size in
            // Faint gray grid drawn UNDER the translucent area fill:
            // horizontal quarter-lines + vertical fifths (refs show the grid
            // reading through the fill).
            var grid = Path()
            for i in 1..<4 {
                let y = size.height * CGFloat(i) / 4
                grid.move(to: CGPoint(x: 0, y: y))
                grid.addLine(to: CGPoint(x: size.width, y: y))
            }
            for i in 1..<5 {
                let x = size.width * CGFloat(i) / 5
                grid.move(to: CGPoint(x: x, y: 0))
                grid.addLine(to: CGPoint(x: x, y: size.height))
            }
            ctx.stroke(grid, with: .color(Fluent.hairline), lineWidth: 0.8)

            let maxY = axisMax()
            guard maxY > 0 else { return }

            drawCurve(ctx: ctx, size: size, values: series,
                      fillColor: area.opacity(0.6),
                      width: 1.75, dash: nil, maxY: maxY)

            if let second = secondSeries {
                drawCurve(ctx: ctx, size: size, values: second,
                          fillColor: .clear,
                          width: 1.25, dash: [4, 3], maxY: maxY)
            }

            // Hover crosshair + markers on both curves at the nearest sample.
            if let hx = hoverX, !series.isEmpty {
                let n = series.count
                let stepX = size.width / CGFloat(max(n - 1, 1))
                let index = min(max(Int(round(hx / max(size.width, 1) * Double(n - 1))), 0), n - 1)
                let x = CGFloat(index) * stepX

                var cross = Path()
                cross.move(to: CGPoint(x: x, y: 0))
                cross.addLine(to: CGPoint(x: x, y: size.height))
                ctx.stroke(cross, with: .color(Fluent.hairline), lineWidth: 1)

                func dot(_ v: Double) {
                    let clamped = min(max(v, 0), maxY)
                    let y = size.height * (1 - CGFloat(clamped / maxY))
                    ctx.fill(Path(ellipseIn: CGRect(x: x - 3, y: y - 3, width: 6, height: 6)),
                             with: .color(line))
                }
                dot(series[index])
                if let second = secondSeries, !second.isEmpty {
                    dot(second[min(index, second.count - 1)])
                }
            }
        }
        .frame(height: 300)
        .overlay(alignment: .bottomLeading) {
            Text("60 seconds")
                .font(.system(size: 11))
                .foregroundStyle(Fluent.secondaryText)
                .padding(.leading, 2)
                .padding(.top, 4)
        }
        // Y-axis labels: five ticks (0/¼/½/¾/full of axis max) centered on the
        // gridline fractions, drawn at the left edge.
        .overlay {
            GeometryReader { geo in
                ForEach(0..<5, id: \.self) { i in
                    let value = axisMax() * Double(i) / 4.0
                    Text(isPercent ? "\(Int(value))%" : axisFmt(value))
                        .font(.system(size: 10))
                        .foregroundStyle(Fluent.secondaryText)
                        .padding(.leading, 3)
                        .offset(y: geo.size.height * (1 - CGFloat(i) / 4) - 6)
                }
            }
        }
        // Hover readout card (time-ago + value at the hovered sample).
        .overlay {
            if let hx = hoverX, !series.isEmpty {
                GeometryReader { geo in
                    let n = series.count
                    let index = min(max(Int(round(hx / max(geo.size.width, 1) * Double(n - 1))), 0), n - 1)
                    let secondsAgo = n > 1 ? Int(round(Double(n - 1 - index) / Double(n - 1) * 60)) : 0
                    VStack(alignment: .leading, spacing: 2) {
                        Text("T-\(secondsAgo)s")
                            .font(.system(size: 10))
                            .foregroundStyle(Fluent.secondaryText)
                        Text("val: \(axisFmt(series[index]))")
                            .font(.system(size: 10))
                            .foregroundStyle(Fluent.perfTextPrimary)
                        if let second = secondSeries, !second.isEmpty {
                            Text("val2: \(axisFmt(second[min(index, second.count - 1)]))")
                                .font(.system(size: 10))
                                .foregroundStyle(Fluent.secondaryText)
                        }
                    }
                    .padding(6)
                    .background(
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .fill(Win11Tokens.surface)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .strokeBorder(Fluent.hairline, lineWidth: 1)
                    )
                    .offset(x: min(hx + 10, geo.size.width - 140), y: 6)
                }
            }
        }
        .onContinuousHover { phase in
            if case .active(let p) = phase { hoverX = p.x } else { hoverX = nil }
        }
    }

    private func axisMax() -> Double {
        if isPercent { return 100 }
        let all = series + (secondSeries ?? [])
        let rawMax = all.max() ?? 1
        guard rawMax > 0 else { return 1 }
        return niceMax(rawMax * 1.1)
    }

    private func drawCurve(ctx: GraphicsContext, size: CGSize, values: [Double],
                           fillColor: Color, width: Double,
                           dash: [CGFloat]?, maxY: Double) {
        guard values.count > 1 else { return }
        let stepX = size.width / CGFloat(values.count - 1)

        var path = Path()
        for (i, v) in values.enumerated() {
            let clamped = min(max(v, 0), maxY)
            let x = CGFloat(i) * stepX
            let y = size.height * (1 - CGFloat(clamped / maxY))
            if i == 0 { path.move(to: CGPoint(x: x, y: y)) }
            else { path.addLine(to: CGPoint(x: x, y: y)) }
        }

        if fillColor != .clear {
            var fill = path
            fill.addLine(to: CGPoint(x: size.width, y: size.height))
            fill.addLine(to: CGPoint(x: 0, y: size.height))
            fill.closeSubpath()
            ctx.fill(fill, with: .color(fillColor))
        }

        if let dash {
            ctx.stroke(path, with: .color(line),
                       style: StrokeStyle(lineWidth: width, dash: dash))
        } else {
            ctx.stroke(path, with: .color(line),
                       style: StrokeStyle(lineWidth: width, lineJoin: .round))
        }
    }

    /// Round up to a "nice" axis maximum (1/2/5 × 10^n steps).
    private func niceMax(_ v: Double) -> Double {
        guard v > 0 else { return 1 }
        let magnitude = pow(10, floor(log10(v)))
        let normalized = v / magnitude
        let nice: Double
        if normalized <= 1 { nice = 1 }
        else if normalized <= 2 { nice = 2 }
        else if normalized <= 5 { nice = 5 }
        else { nice = 10 }
        return nice * magnitude
    }
}
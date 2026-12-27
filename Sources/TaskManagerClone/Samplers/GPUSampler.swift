import Foundation
import IOKit
import Metal

/// GPU utilization snapshot (Windows GPU-page parity: single "Utilization" + renderer split).
public struct GPUSample: Sendable {
    /// Overall GPU busy %, from IORegistry key "Device Utilization %".
    public var utilizationPercent: Double
    /// Renderer-specific % when the driver exposes it. Never fabricated.
    public var rendererPercent: Double?
    /// Tiler % ("Tiler Utilization %"), live-present on AGX drivers.
    public var tilerPercent: Double?
    /// Live GPU memory pressure: AGX PerformanceStatistics "In use system memory"
    /// (Apple Silicon unified pool bytes actually held by GPU allocations).
    public var memoryInUseBytes: UInt64?

    public init(utilizationPercent: Double, rendererPercent: Double?, tilerPercent: Double? = nil,
                memoryInUseBytes: UInt64? = nil) {
        self.utilizationPercent = utilizationPercent
        self.rendererPercent = rendererPercent
        self.tilerPercent = tilerPercent
        self.memoryInUseBytes = memoryInUseBytes
    }
}

/// Static Metal device facts (probe once; live-verified unprivileged).
public struct GPUHardwareInfo: Sendable {
    public var deviceName: String          // e.g. "Apple M4 Pro"
    public var maxWorkingSetBytes: UInt64  // Metal recommendedMaxWorkingSetSize
    public var metal3: Bool
}

/// GPU utilization from the AGX accelerator's IOKit "PerformanceStatistics" dict.
///
/// Live-verified 2026-12-09 on this M4 Pro host: `IOServiceMatching("AGXAccelerator")`
/// resolves; its "PerformanceStatistics" property is a dict containing
/// `"Device Utilization %"` and `"Renderer Utilization %"` (CFNumber values, e.g. 58/66).
/// Non-AGX hosts (VMs, Intel) have no such service → `sample()` returns nil gracefully.
/// Call off the main actor (IORegistry + possible ioreg subprocess).
public enum GPUSampler {
    // Exact registry keys (live-verified; do not rename):
    private static let keyPerfStats = "PerformanceStatistics"
    private static let keyDeviceUtil = "Device Utilization %"
    private static let keyRendererUtil = "Renderer Utilization %"
    private static let keyTileRendererUtil = "Tile Renderer Utilization %"
    private static let keyTilerUtil = "Tiler Utilization %"

    /// Static Metal facts, probed once (device creation is cheap but cached).
    public static let hardwareInfo: GPUHardwareInfo? = {
        guard let dev = MTLCreateSystemDefaultDevice() else { return nil }
        return GPUHardwareInfo(deviceName: dev.name,
                               maxWorkingSetBytes: dev.recommendedMaxWorkingSetSize,
                               metal3: dev.supportsFamily(.metal3))
    }()

    /// One-shot GPU sample: IOKit C API first, `ioreg` parse second, the
    /// root powermetrics helper's “GPU HW active residency” third.
    ///
    /// Negative caching: once a full probe pass has shown the `ioreg` spawn
    /// tier is useless (non-AGX host: no service AND empty ioreg output), the
    /// selected fallback tier is remembered, so later ticks skip the 4 s-
    /// budgeted `/usr/bin/ioreg` subprocess entirely. The cheap IOKit lookup
    /// stays first every tick so a host that later grows an AGX service
    /// cached away for the lifetime of the process (upward self-heal via the
    /// IOKit path remains; a host whose AGX service appears later resumes via
    /// tier 1 without needing ioreg).
    public static func sample() -> GPUSample? {
        if let s = iokitSample() { return s }

        tierLock.lock()
        let skipIoreg = ioregUseless
        tierLock.unlock()

        if !skipIoreg {
            if let s = ioregFallbackSample() { return s }
            // No IOKit service (checked above) AND no parsable ioreg output ⇒
            // this host has no AGX accelerator; stop spawning ioreg per tick.
            tierLock.lock()
            ioregUseless = true
            tierLock.unlock()
        }
        // readCached: mtime-keyed, so ticks between daemon writes skip parsing.
        if let busy = PowerMetricsBridge.readCached()?.systemGpuBusy {
            return GPUSample(utilizationPercent: busy, rendererPercent: nil)
        }
        return nil
    }

    /// True once a probe pass proved `/usr/bin/ioreg` yields nothing (non-AGX
    /// host). Guards the subprocess tier; NSLock-guarded for Swift 6.
    private static let tierLock = NSLock()
    nonisolated(unsafe) private static var ioregUseless = false

    // MARK: - IOKit C API path (primary)

    private static func iokitSample() -> GPUSample? {
        let svc = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AGXAccelerator"))
        guard svc != 0 else { return nil }
        defer { IOObjectRelease(svc) }
        guard let raw = IORegistryEntryCreateCFProperty(svc, keyPerfStats as CFString,
                                                        kCFAllocatorDefault, 0)?.takeRetainedValue(),
              let dict = raw as? [String: Any],
              let util = (dict[keyDeviceUtil] as? NSNumber)?.doubleValue else { return nil }
        let renderer = (dict[keyRendererUtil] as? NSNumber)?.doubleValue
            ?? (dict[keyTileRendererUtil] as? NSNumber)?.doubleValue
        let tiler = (dict[keyTilerUtil] as? NSNumber)?.doubleValue
        // Key names verified live on this AGX host 2026-12-11: the in-use byte
        // counter is literally "In use system memory" (earlier 'no public API'
        // verdict was wrong — it never said vram/mem in the searched spellings).
        let memInUse = (dict["In use system memory"] as? NSNumber)?.uint64Value
        return GPUSample(utilizationPercent: min(max(util, 0), 100),
                         rendererPercent: renderer, tilerPercent: tiler,
                         memoryInUseBytes: memInUse)
    }

    // MARK: - ioreg fallback (bridge pattern, like TopBridge)

    /// Runs `/usr/bin/ioreg -c AGXAccelerator` and parses the same dict textually.
    /// NOTE: `-rn AGXAccelerator` (name regex) is EMPTY on this host — the registry
    /// class is "AGXAcceleratorG16X"; `-c` (class match) works. Live-verified 2026-12-09.
    private static func ioregFallbackSample(timeoutSeconds: Double = 4) -> GPUSample? {
        // Shared runner (Subprocess): enforced deadline with SIGKILL escalation.
        guard let (data, _) = Subprocess.runSync(
            path: "/usr/bin/ioreg", args: ["-c", "AGXAccelerator"], timeout: timeoutSeconds
        ), !data.isEmpty else { return nil }
        return parseIOReg(String(decoding: data, as: UTF8.self))
    }

    /// Pure parser over real `ioreg -c AGXAccelerator` output (live-verified shape):
    ///   `"PerformanceStatistics" = {...,"Renderer Utilization %"=58,...,"Device Utilization %"=58,...}`
    /// ioreg prints dict values unquoted (`"key"=58`); accepts optional spaces and
    /// decimal values. Returns nil when no utilization key is present.
    public static func parseIOReg(_ text: String) -> GPUSample? {
        func pattern(for key: String) -> String {
            "\"" + key + "\"\\s*=\\s*(\\d+(?:\\.\\d+)?)"
        }
        guard let utilStr = firstCapture(in: text, pattern: pattern(for: keyDeviceUtil)),
              let util = Double(utilStr) else { return nil }
        let renderer = firstCapture(in: text, pattern: pattern(for: keyRendererUtil))
            .flatMap(Double.init)
            ?? firstCapture(in: text, pattern: pattern(for: keyTileRendererUtil))
                .flatMap(Double.init)
        return GPUSample(utilizationPercent: min(max(util, 0), 100), rendererPercent: renderer)
    }

    /// First capture group of `pattern` in `text`, nil when absent.
    private static func firstCapture(in text: String, pattern: String) -> String? {
        guard let re = try? NSRegularExpression(pattern: pattern),
              let m = re.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              m.numberOfRanges >= 2,
              let r = Range(m.range(at: 1), in: text) else { return nil }
        return String(text[r])
    }
}
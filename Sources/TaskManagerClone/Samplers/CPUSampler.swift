import Foundation
import Darwin
import IOKit

/// Cluster type per logical CPU index from IOPlatformDevice nodes ("cpuN@X"
/// with "cluster-type" data 'P'/'E'). Index n equals the host_processor_info
/// slot order (verified on M4 Pro: cpu0–3 = E, cpu4+ = P). nil when the
/// registry layout is unexpected (Intel/VM) → callers fall back to plain labels.
public enum CoreTopology {
    public static func clusterTypes() -> [String]? {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault,
                                           IOServiceMatching("IOPlatformDevice"),
                                           &iterator) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(iterator) }
        var map: [Int: String] = [:]
        var svc = IOIteratorNext(iterator)
        while svc != 0 {
            // NOTE: no `defer` here — defer captures the *variable*, so releasing
            // svc at body-end would release the value reassigned below (killing
            // every node after the first). Explicit release instead.
            var nameBuf = [CChar](repeating: 0, count: 128)
            if IORegistryEntryGetName(svc, &nameBuf) == KERN_SUCCESS {
                let name = String(cString: nameBuf)          // "cpu0" (name; '@reg' is display-only)
                if name.hasPrefix("cpu") {
                    let digits = name.dropFirst(3).prefix(while: \.isNumber)
                    if let idx = Int(digits),
                       let data = IORegistryEntryCreateCFProperty(svc, "cluster-type" as CFString,
                                                                  kCFAllocatorDefault, 0)?
                            .takeRetainedValue() as? Data,
                       let byte = data.first {
                        map[idx] = String(Unicode.Scalar(byte))
                    }
                }
            }
            IOObjectRelease(svc)
            svc = IOIteratorNext(iterator)
        }
        // Registry indices are NOT guaranteed to equal logical CPU slots (this
        // M4 Pro has cpu0–8 + cpu10–14 — no 'cpu9' node — yet 14 logical CPUs).
        // When node count equals the active logical CPU count, positional order
        // of the sorted nodes is the true slot alignment; otherwise fall back to
        // index-dense with "" for unknowns.
        let ordered = map.keys.sorted().compactMap { map[$0] }
        if ordered.count == ProcessInfo.processInfo.processorCount { return ordered }
        let count = (map.keys.max() ?? -1) + 1
        guard count > 0 else { return nil }
        return (0..<count).map { map[$0] ?? "" }
    }
}

/// Per-core + total CPU utilization from Mach scheduler ticks (same source as top).
public struct CPUSnapshot: Sendable {
    public var perCorePercent: [Double]
    public var totalPercent: Double
    public init(perCorePercent: [Double], totalPercent: Double) {
        self.perCorePercent = perCorePercent
        self.totalPercent = totalPercent
    }
}

/// Stateful delta sampler — call `sample()` once per interval; first call returns nil
/// (no baseline yet). Tick→percent math lives in the PURE `percents(from:now:)`.
public struct CPUSampler {
    /// [core][CPU_STATE_USER, SYSTEM, IDLE, NICE] from the previous sample.
    private var lastTicks: [[UInt32]]?

    public init() {}

    public mutating func sample() -> CPUSnapshot? {
        guard let ticks = Self.readTicks() else { return nil }
        defer { lastTicks = ticks }
        guard let prev = lastTicks, prev.count == ticks.count else { return nil }
        let perCore = Self.percents(from: prev, now: ticks)
        let total = perCore.isEmpty ? 0 : perCore.reduce(0, +) / Double(perCore.count)
        return CPUSnapshot(perCorePercent: perCore, totalPercent: total)
    }

    /// Reset baseline (e.g. after resume from sleep, where ticks keep counting but
    /// the wall interval would be huge).
    public mutating func reset() { lastTicks = nil }

    // MARK: - Pure math

    /// prev/now are [core][4] tick matrices (USER, SYSTEM, IDLE, NICE).
    /// Returns busy% per core. Guards: zero total delta → 0; any counter going
    /// backwards (reset) → 0 for that core.
    public static func percents(from prev: [[UInt32]], now: [[UInt32]]) -> [Double] {
        guard prev.count == now.count else { return [] }
        return zip(prev, now).map { p, c in
            guard p.count == 4, c.count == 4 else { return 0 }
            var deltas: [Double] = []
            deltas.reserveCapacity(4)
            for i in 0..<4 {
                guard c[i] >= p[i] else { return 0 }   // counter reset
                deltas.append(Double(c[i] - p[i]))
            }
            let busy = deltas[0] + deltas[1] + deltas[3]   // user + system + nice
            let idle = deltas[2]
            let total = busy + idle
            guard total > 0 else { return 0 }
            return min(busy / total * 100.0, 100.0)
        }
    }

    // MARK: - Live read

    /// kern.hv_vmm_present → true when running inside a hypervisor VM.
    /// Live-verified 2026-12-09 (0 on bare M4 Pro; VMs report 1).
    public static func isVirtualMachine() -> Bool {
        var v: Int32 = 0
        var len = MemoryLayout<Int32>.stride
        guard sysctlbyname("kern.hv_vmm_present", &v, &len, nil, 0) == 0 else { return false }
        return v != 0
    }

    // MARK: - Cache sizes (Windows "Cache" rows parity)

    /// L1/L2/L3 instruction+data cache sizes in KiB from sysctl, nil when the key
    /// is absent (e.g. hw.l3cachesize is missing on this M4 Pro — verified live
    /// 2026-12-09: l1icachesize=131072, l2cachesize=4194304 bytes; no l3 key).
    /// Bytes → KiB by /1024; values are reported as-is by the kernel (no guessing).
    public static func cacheSizes() -> (l1KB: Int?, l2KB: Int?, l3KB: Int?) {
        func sysctlKiB(_ name: String) -> Int? {
            var v: UInt64 = 0
            var len = MemoryLayout<UInt64>.stride
            guard sysctlbyname(name, &v, &len, nil, 0) == 0, len == MemoryLayout<UInt64>.stride else { return nil }
            guard v > 0, v % 1024 == 0 else { return nil }   // never report a fabricated size
            return Int(v / 1024)
        }
        return (sysctlKiB("hw.l1icachesize"), sysctlKiB("hw.l2cachesize"), sysctlKiB("hw.l3cachesize"))
    }

    /// Raw ticks for every logical core, or nil on KERN failure.
    public static func readTicks() -> [[UInt32]]? {
        var cpuCount: natural_t = 0
        var info: processor_info_array_t?
        var infoCount: mach_msg_type_number_t = 0
        let kr = host_processor_info(mach_host_self(), PROCESSOR_CPU_LOAD_INFO,
                                     &cpuCount, &info, &infoCount)
        guard kr == KERN_SUCCESS, let info, cpuCount > 0 else { return nil }
        defer {
            vm_deallocate(mach_task_self_, vm_address_t(UInt(bitPattern: info)),
                          vm_size_t(Int(infoCount) * MemoryLayout<integer_t>.stride))
        }
        let cores = Int(cpuCount)
        var out: [[UInt32]] = []
        out.reserveCapacity(cores)
        info.withMemoryRebound(to: processor_cpu_load_info.self, capacity: cores) { arr in
            for core in 0..<cores {
                let t = arr[core].cpu_ticks   // tuple (USER, SYSTEM, IDLE, NICE), already UInt32
                out.append([t.0, t.1, t.2, t.3])
            }
        }
        return out
    }
}

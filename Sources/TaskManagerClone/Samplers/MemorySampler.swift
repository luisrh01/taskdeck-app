import Foundation
import Darwin

/// RAM + swap snapshot. Byte fields, except documented page-count inputs.
/// Windows-parity mapping documented at each derivation (never fabricated).
public struct MemoryStats: Sendable {
    public var totalBytes: UInt64
    public var inUseBytes: UInt64       // active + wired + compressed (Activity Monitor formula)
    public var availableBytes: UInt64   // total - inUse
    public var compressedBytes: UInt64
    public var cachedBytes: UInt64      // external (file-backed) pages ≈ Windows Cached
    public var wiredBytes: UInt64
    public var activeBytes: UInt64
    public var inactiveBytes: UInt64
    public var freeBytes: UInt64
    public var swapUsedBytes: UInt64
    public var swapTotalBytes: UInt64

    // Windows rows with no defensible macOS source (left out of the UI per PLAN §3):
    // committed / paged pool / non-paged pool / hardware reserved → shown as '—'.
}

public enum MemorySampler {
    /// Kernel page size. vm_kernel_page_size is a C global (not Swift-6 safe).
    /// sysctl hw.pagesize == kernel page size on macOS for both arches
    /// (16384 arm64 / 4096 x86_64) — verified live 2026-12-08 (vm_stat agrees).
    public static func pageSize() -> UInt64 {
        var size: Int = 0
        var len = MemoryLayout<Int>.stride
        if sysctlbyname("hw.pagesize", &size, &len, nil, 0) == 0, size > 0 {
            return UInt64(size)
        }
        #if arch(arm64)
        return 16384
        #else
        return 4096
        #endif
    }

    public static func physicalMemBytes() -> UInt64? {
        var size: UInt64 = 0
        var len = MemoryLayout<UInt64>.stride
        guard sysctlbyname("hw.memsize", &size, &len, nil, 0) == 0, size > 0 else { return nil }
        return size
    }

    /// Live vm_statistics64 snapshot, in PAGES.
    public static func rawPageCounters()
        -> (free: UInt64, active: UInt64, inactive: UInt64, wired: UInt64,
            compressed: UInt64, external: UInt64)? {
        var stats = vm_statistics64()
        var count = mach_msg_type_number_t(
            MemoryLayout<vm_statistics64_data_t>.stride / MemoryLayout<integer_t>.stride)
        let kr = withUnsafeMutablePointer(to: &stats) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return nil }
        return (UInt64(stats.free_count), UInt64(stats.active_count),
                UInt64(stats.inactive_count), UInt64(stats.wire_count),
                UInt64(stats.compressor_page_count), UInt64(stats.external_page_count))
    }

    public static func swapUsage() -> (used: UInt64, total: UInt64)? {
        var usage = xsw_usage()
        var len = MemoryLayout<xsw_usage>.stride
        guard sysctlbyname("vm.swapusage", &usage, &len, nil, 0) == 0 else { return nil }
        return (usage.xsu_used, usage.xsu_total)
    }

    // MARK: - Pure math

    /// Activity Monitor "Memory Used" ≈ active + wired + compressed.
    /// (Activity Monitor also folds in some app-footprint accounting we cannot
    /// replicate from public counters; documented deviation, closest honest formula.)
    public static func inUseBytes(active: UInt64, wired: UInt64, compressed: UInt64,
                                  pageSize: UInt64) -> UInt64 {
        (active + wired + compressed) * pageSize
    }

    public static func percent(part: UInt64, of total: UInt64) -> Double {
        total == 0 ? 0 : min(Double(part) / Double(total) * 100.0, 100.0)
    }

    // MARK: - Aggregate

    public static func stats() -> MemoryStats? {
        guard let c = rawPageCounters(), let total = physicalMemBytes(),
              let swap = swapUsage() else { return nil }
        let ps = pageSize()
        let inUse = inUseBytes(active: c.active, wired: c.wired,
                               compressed: c.compressed, pageSize: ps)
        return MemoryStats(
            totalBytes: total,
            inUseBytes: inUse,
            availableBytes: total > inUse ? total - inUse : 0,
            compressedBytes: c.compressed * ps,
            cachedBytes: c.external * ps,
            wiredBytes: c.wired * ps,
            activeBytes: c.active * ps,
            inactiveBytes: c.inactive * ps,
            freeBytes: c.free * ps,
            swapUsedBytes: swap.used,
            swapTotalBytes: swap.total
        )
    }
}

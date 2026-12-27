import Foundation
import Darwin
import IOKit
import IOKit.storage

/// Cumulative IOKit block-driver counters for one drive.
public struct DiskCounters: Sendable {
    public var readBytes: UInt64
    public var writeBytes: UInt64
    public var readOps: UInt64
    public var writeOps: UInt64
    public var readNS: UInt64
    public var writeNS: UInt64
    public init(readBytes: UInt64, writeBytes: UInt64, readOps: UInt64,
                writeOps: UInt64, readNS: UInt64, writeNS: UInt64) {
        self.readBytes = readBytes; self.writeBytes = writeBytes
        self.readOps = readOps; self.writeOps = writeOps
        self.readNS = readNS; self.writeNS = writeNS
    }
}

/// Rates for one interval (Windows Disk page parity).
public struct DiskRates: Sendable {
    public var activeTimePercent: Double
    public var readBytesPerSec: Double
    public var writeBytesPerSec: Double
    /// Combined response time (ops-weighted average of both directions);
    /// nil = no operations in interval.
    public var responseTimeMS: Double?
    /// Δ Total Time (Read) / Δ Operations (Read); nil = no reads in interval.
    public var avgReadResponseTimeMS: Double?
    /// Δ Total Time (Write) / Δ Operations (Write); nil = no writes in interval.
    public var avgWriteResponseTimeMS: Double?

    public init(activeTimePercent: Double, readBytesPerSec: Double,
                writeBytesPerSec: Double, responseTimeMS: Double?,
                avgReadResponseTimeMS: Double? = nil,
                avgWriteResponseTimeMS: Double? = nil) {
        self.activeTimePercent = activeTimePercent
        self.readBytesPerSec = readBytesPerSec
        self.writeBytesPerSec = writeBytesPerSec
        self.responseTimeMS = responseTimeMS
        self.avgReadResponseTimeMS = avgReadResponseTimeMS
        self.avgWriteResponseTimeMS = avgWriteResponseTimeMS
    }
}

/// Static drive descriptors (capacity/media/SSD — Windows "Type / Capacity" rows).
public struct DiskInfo: Sendable {
    public var mediaName: String?
    public var capacityBytes: UInt64
    public var isSSD: Bool
    public var isSystemDisk: Bool
}

/// One full snapshot = info + rates (rates nil on first sample).
public struct DiskSample: Sendable {
    public var info: DiskInfo
    public var rates: DiskRates?
}

public enum DiskSampler {
    // IOKit block-driver statistics (live-verified 2026-12-08 via ioreg on this
    // machine): dictionary key "Statistics"; byte counters "Bytes (Read)" /
    // "Bytes (Write)"; ops "Operations (…)"; busy time "Total Time (…)" in NANOSECONDS.
    static let statsDictKey = "Statistics"
    private static let keyBytesRead = "Bytes (Read)"
    private static let keyBytesWritten = "Bytes (Write)"
    private static let keyOpsRead = "Operations (Read)"
    private static let keyOpsWritten = "Operations (Write)"
    private static let keyDurationReadNS = "Total Time (Read)"
    private static let keyDurationWrittenNS = "Total Time (Write)"

    // MARK: - Pure delta math (unit-testable)

    /// Counter-reset clamped interval rates.
    /// activeTime = (ΔTotalTimeRead + ΔTotalTimeWrite) / interval — can exceed 100 %
    /// with parallel queueing; clamped to 100 with this documented approximation note.
    public static func rates(prev: DiskCounters, cur: DiskCounters, intervalMS: Double) -> DiskRates {
        func d(_ a: UInt64, _ b: UInt64) -> Double { b >= a ? Double(b - a) : 0 }
        let sec = intervalMS > 0 ? intervalMS / 1000.0 : 1
        let busyMs = (d(prev.readNS, cur.readNS) + d(prev.writeNS, cur.writeNS)) / 1_000_000.0
        let ops = d(prev.readOps, cur.readOps) + d(prev.writeOps, cur.writeOps)
        // Per-direction response times: Δbusy / Δops (clamped deltas above);
        // nil when that direction did no work in the interval.
        let readBusyMs = d(prev.readNS, cur.readNS) / 1_000_000.0
        let writeBusyMs = d(prev.writeNS, cur.writeNS) / 1_000_000.0
        let readOps = d(prev.readOps, cur.readOps)
        let writeOps = d(prev.writeOps, cur.writeOps)
        return DiskRates(
            activeTimePercent: intervalMS > 0 ? min(busyMs / intervalMS * 100.0, 100.0) : 0,
            readBytesPerSec: d(prev.readBytes, cur.readBytes) / sec,
            writeBytesPerSec: d(prev.writeBytes, cur.writeBytes) / sec,
            responseTimeMS: ops > 0 ? busyMs / ops : nil,
            avgReadResponseTimeMS: readOps > 0 ? readBusyMs / readOps : nil,
            avgWriteResponseTimeMS: writeOps > 0 ? writeBusyMs / writeOps : nil
        )
    }

    // MARK: - Live enumeration

    /// The whole disk backing the system volume ('/'), or the first whole disk found.
    /// Returns nil when no block-storage driver exposes statistics (e.g. pure NVMe
    /// debug configs — UI shows '—').
    public static func systemDriveInfo() -> DiskInfo? {
        let systemBsd = systemWholeDiskBSDName()
        var matching: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault,
                                           IOServiceMatching("IOBlockStorageDriver"),
                                           &matching) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(matching) }

        var fallback: DiskInfo?
        var driver = IOIteratorNext(matching)
        while driver != 0 {
            defer { IOObjectRelease(driver) }
            if let info = describe(driver: driver) {
                if info.isSystemDisk { return info }
                if fallback == nil { fallback = info }
            }
            driver = IOIteratorNext(matching)
        }
        return fallback
    }

    /// Cumulative counters for the PHYSICAL disk backing the system volume.
    /// On APFS the root lives on a volume/driver like disk3 while the real
    /// NVMe statistics belong to whole disk0 — DADiskCopyWholeDisk resolves it.
    public static func systemCounters() -> DiskCounters? {
        counters(bsdName: systemPhysicalBSDName() ?? "")
    }

    /// BSD name of the physical whole disk under the system volume. APFS roots
    /// (disk3/disk3s1) have no driver statistics; the internal NVMe whole-disk
    /// driver (disk0, Whole=true media) owns them. Disambiguated by the largest
    /// cumulative byte counter — live-verified this host: disk0 12.7 TB vs 0.
    public static func systemPhysicalBSDName() -> String? {
        guard let vol = systemWholeDiskBSDName() else { return nil }
        if countersRaw(bsdName: vol) != nil { return vol }   // already physical
        var best: (bsd: String, bytes: UInt64)? = nil
        var it: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault,
                                           IOServiceMatching("IOBlockStorageDriver"), &it) == KERN_SUCCESS
        else { return vol }
        defer { IOObjectRelease(it) }
        while true {
            let d = IOIteratorNext(it)
            if d == 0 { break }
            defer { IOObjectRelease(d) }
            guard let media = childMedia(of: d) else { continue }
            defer { IOObjectRelease(media) }
            guard (property(media, "Whole") as? Bool) == true,
                  let bsd = property(media, "BSD Name") as? String,
                  let c = counters(driver: d) else { continue }
            let total = c.readBytes + c.writeBytes
            if best == nil || total > best!.bytes { best = (bsd, total) }
        }
        return best?.bsd ?? vol
    }

    /// counters() variant that does not re-enter systemPhysicalBSDName.
    static func countersRaw(bsdName: String) -> DiskCounters? { countersAny(bsdName: bsdName) }

    /// Cumulative counters for a given BSD disk name (e.g. "disk3"); nil if absent.
    public static func counters(bsdName: String) -> DiskCounters? { countersAny(bsdName: bsdName) }

    private static func countersAny(bsdName: String) -> DiskCounters? {
        var matching: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault,
                                           IOServiceMatching("IOBlockStorageDriver"),
                                           &matching) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(matching) }
        var driver = IOIteratorNext(matching)
        defer { if driver != 0 { IOObjectRelease(driver) } }
        while driver != 0 {
            if owns(driver: driver, bsdName: bsdName), let c = counters(driver: driver) {
                return c
            }
            IOObjectRelease(driver)
            driver = IOIteratorNext(matching)
        }
        return nil
    }

    // MARK: - Internals

    private static func counters(driver: io_object_t) -> DiskCounters? {
        guard let dict = property(driver, statsDictKey) as? [String: Any] else { return nil }
        func u64(_ key: String) -> UInt64 { (dict[key] as? UInt64) ?? 0 }
        return DiskCounters(readBytes: u64(keyBytesRead), writeBytes: u64(keyBytesWritten),
                            readOps: u64(keyOpsRead), writeOps: u64(keyOpsWritten),
                            readNS: u64(keyDurationReadNS), writeNS: u64(keyDurationWrittenNS))
    }

    private static func describe(driver: io_object_t) -> DiskInfo? {
        guard let media = childMedia(of: driver) else { return nil }
        defer { IOObjectRelease(media) }
        let whole = (property(media, "Whole") as? Bool) ?? false
        guard whole else { return nil }   // skip partitions; Windows lists per-disk too (later)

        // Live-verified key names on this machine: "BSD Name", size = "Size".
        // Display name is the IORegistry entry name (e.g. "APPLE SSD AP1024Z").
        let bsd = (property(media, "BSD Name") as? String)
            ?? (property(media, kIOBSDNameKey as String) as? String)
        var nameBuf = [CChar](repeating: 0, count: 128)
        let name = IORegistryEntryGetName(media, &nameBuf) == KERN_SUCCESS
            ? String(cString: nameBuf) : nil
        let size = (property(media, "Size") as? UInt64) ?? 0
        // Rotation Rate: absent (Apple Silicon/NVMe) or 0 → solid state; >0 → HDD.
        let rotation = (property(media, "Rotation Rate") as? UInt64)
            ?? (property(driver, "Rotation Rate") as? UInt64)
        // System disk = the PHYSICAL whole disk under the root volume (APFS:
        // volume driver is disk3s1/disk3; whole NVMe is disk0).
        let isSystem = bsd != nil && bsd == systemPhysicalBSDName()

        return DiskInfo(mediaName: name, capacityBytes: size,
                        isSSD: (rotation ?? 0) == 0, isSystemDisk: isSystem)
    }

    private static func owns(driver: io_object_t, bsdName: String) -> Bool {
        guard let media = childMedia(of: driver) else { return false }
        defer { IOObjectRelease(media) }
        let bsd = (property(media, "BSD Name") as? String)
            ?? (property(media, kIOBSDNameKey as String) as? String)
        return bsd == bsdName
    }

    private static func childMedia(of driver: io_object_t) -> io_object_t? {
        var iter: io_iterator_t = 0
        guard IORegistryEntryCreateIterator(driver, "IOService",
                                            IOOptionBits(kIORegistryIterateRecursively),
                                            &iter) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(iter) }
        var child = IOIteratorNext(iter)
        defer { if child != 0 { IOObjectRelease(child) } }
        while child != 0 {
            if let cls = className(child), cls == "IOMedia" {
                // retake a +1 reference for the caller
                var dup = child
                IOObjectRetain(dup)
                return dup
            }
            IOObjectRelease(child)
            child = IOIteratorNext(iter)
        }
        return nil
    }

    private static func className(_ obj: io_object_t) -> String? {
        var buf = [CChar](repeating: 0, count: 128)
        guard IOObjectGetClass(obj, &buf) == KERN_SUCCESS else { return nil }
        return String(cString: buf)
    }

    private static func property(_ obj: io_object_t, _ key: String) -> Any? {
        IORegistryEntryCreateCFProperty(obj, key as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue()
    }

    /// '/dev/disk3s3s1' → 'disk3' (whole disk backing the root volume).
    public static func systemWholeDiskBSDName() -> String? {
        var st = statfs()
        guard statfs("/", &st) == 0 else { return nil }
        let dev: String = withUnsafeBytes(of: st.f_mntfromname) { raw in
            String(cString: raw.bindMemory(to: CChar.self).baseAddress!)
        }
        guard let last = dev.split(separator: "/").last else { return nil }
        let name = String(last)
        guard let m = name.range(of: #"^disk\d+"#, options: .regularExpression) else { return nil }
        return String(name[m])
    }

    /// Filesystem type of the ROOT volume via statfs f_fstypename
    /// (live-verified 2026-12-09: mount shows "/dev/disk3s1s1 on / (apfs, …)").
    /// 'apfs' is displayed as 'APFS' (Windows-parity casing); other types are
    /// returned verbatim. nil when statfs fails or the field is empty.
    public static func fileSystemName() -> String? {
        var st = statfs()
        guard statfs("/", &st) == 0 else { return nil }
        let raw: String = withUnsafeBytes(of: st.f_fstypename) { bytes in
            String(cString: bytes.bindMemory(to: CChar.self).baseAddress!)
        }
        guard !raw.isEmpty else { return nil }
        return raw == "apfs" ? "APFS" : raw
    }
}

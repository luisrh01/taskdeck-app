import Foundation
import Darwin
#if APP_STORE_VARIANT
import AppKit   // NSWorkspace — the sandbox-legal enumeration source below
#endif

/// Live process enumeration via libproc. No entitlements needed for same-user or
/// metadata-only reads; proc_pid_rusage on OTHER users' processes returns EPERM
/// (rendered as 0/— downstream, never fabricated).
public enum ProcessSampler {
    /// All processes via sysctl KERN_PROC_ALL (same unrestricted view `ps` uses —
    /// proc_pidinfo/proc_pidpath are same-owner-only, sysctl is not). kernel_task
    /// (pid 0) is absent from KERN_PROC_ALL, matching ps.
    public static func allProcs() -> [ProcBasic] {
        #if APP_STORE_VARIANT
        // App Sandbox: sysctl KERN_PROC_ALL sees ≤10 own-related pids (measured
        // 2026-12-26; 1057 unsandboxed) and /bin/ps spawn is EPERM — the full
        // table does not exist here. NSWorkspace.runningApplications IS legal
        // (12 regular GUI apps visible on the same host/OS). Every listed row is
        // a current-user app, so uid/euid honestly carry getuid(); ppid is 0
        // because lineage is not observable under the sandbox (no foreign-pid
        // sysctl), never guessed. Per-pid metrics then ride the probe-verified
        // sandbox-legal paths (PROC_PIDTASKINFO, RUSAGE_INFO_V4) unchanged.
        return NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular }
            .compactMap { app -> ProcBasic? in
                let pid = app.processIdentifier
                guard pid > 0 else { return nil }
                return ProcBasic(pid: pid, ppid: 0,
                                 uid: getuid(), path: app.bundleURL?.path ?? "",
                                 // localizedName ?? BSD-ish exec name (NSRunningApplication
                                 // has no processName; executableURL last path is the same string)
                                 name: app.localizedName ?? app.executableURL?.lastPathComponent ?? "pid \(pid)",
                                 stopped: false, euid: getuid())
            }
        #else
        let kinfos = allKinfoProcs()
        var result: [ProcBasic] = []
        result.reserveCapacity(kinfos.count)
        for kp in kinfos {
            let pid = kp.kp_proc.p_pid
            guard pid > 0 else { continue }
            let path = exePath(pid: pid) ?? ""   // best effort; empty for other owners
            let comm = commString(kp.kp_proc.p_comm)
            let name: String
            if !path.isEmpty {
                name = (path as NSString).lastPathComponent
            } else {
                name = comm.isEmpty ? "pid \(pid)" : comm
            }
            result.append(ProcBasic(pid: pid, ppid: kp.kp_eproc.e_ppid,
                                    uid: kp.kp_eproc.e_pcred.p_ruid, path: path, name: name,
                                    stopped: kp.kp_proc.p_stat == 4,   // SSTOP (SDK sys/proc.h:151)
                                    euid: kp.kp_eproc.e_ucred.cr_uid))  // effective uid, same pass
        }
        return result
        #endif
    }

    private static func allKinfoProcs() -> [kinfo_proc] {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_ALL]
        var size = 0
        guard sysctl(&mib, u_int(mib.count), nil, &size, nil, 0) == 0, size > 0 else { return [] }
        let stride = MemoryLayout<kinfo_proc>.stride
        var procs = [kinfo_proc](repeating: kinfo_proc(), count: (size + stride - 1) / stride)
        guard sysctl(&mib, u_int(mib.count), &procs, &size, nil, 0) == 0 else { return [] }
        return Array(procs.prefix(size / stride))
    }

    /// Kind string of the pid's executable, mirroring macOS System Information's
    /// "Kind" ("Apple Silicon", "Apple Silicon (Universal)", "Intel",
    /// "Intel (Universal)"); nil when unresolvable or magic unknown. The path is
    /// resolved via proc_pidpath, falling back to `/bin/ps` for cross-euid pids.
    public static func architecture(pid: pid_t) -> String? {
        archInfo(path: "", pid: pid)?.kind
    }

    /// Same lookup but accepting an ALREADY-resolved executable path (ProcBasic.path
    /// from the allProcs pass) — avoids a second proc_pidpath syscall per pid per
    /// tick. When `path` is empty the resolution chain is proc_pidpath → /bin/ps
    /// (cross-euid fallback, see psExePath). Returns just the Kind; per-slice names
    /// for tooltips come from archInfoCached(pid:).
    public static func architecture(path: String, pid: pid_t) -> String? {
        archInfo(path: path, pid: pid)?.kind
    }

    /// Full decode (Kind + slice names). Same resolution chain as
    /// architecture(path:pid:); cached per-path (arch never changes) and mirrored
    /// per-pid. Never call on the main actor for pids whose path is only
    /// ps-reachable — that step self-skips on main (honest nil → dash); Engine's
    /// off-main sampling loop is the resolution point.
    public static func archInfo(path: String = "", pid: pid_t) -> ArchInfo? {
        let resolved: String
        if !path.isEmpty {
            resolved = path
        } else if let p = exePath(pid: pid), !p.isEmpty {
            resolved = p
        } else if let p = psExePath(pid: pid), !p.isEmpty {
            resolved = p
        } else {
            return nil
        }
        archLock.lock(); defer { archLock.unlock() }
        let r: ArchInfo?
        if let hit = archPathCache[resolved] {
            r = hit
        } else {
            r = readArch(resolved)
            archPathCache[resolved] = r
        }
        archPidCache[pid] = r   // pid mirror for the main-thread tooltip lookup
        return r
    }

    /// Cache-ONLY ArchInfo lookup for the UI (main-thread safe): no file I/O, no
    /// subprocess. nil simply means "not resolved yet this launch" — Engine's tick
    /// resolves every live pid through architecture(path:pid:).
    public static func archInfoCached(pid: pid_t) -> ArchInfo? {
        archLock.lock(); defer { archLock.unlock() }
        return archPidCache[pid] ?? nil   // dict subscript is ArchInfo?? — flatten
    }

    /// Decoder result: the displayed Kind string plus the recognized per-slice CPU
    /// names (fat header order) so rows can surface them in a .help tooltip.
    public struct ArchInfo: Sendable, Equatable {
        public let kind: String
        public let slices: [String]
        public init(kind: String, slices: [String]) { self.kind = kind; self.slices = slices }
    }

    private static let archLock = NSLock()
    nonisolated(unsafe) private static var archPathCache: [String: ArchInfo?] = [:]  // guarded by archLock
    nonisolated(unsafe) private static var archPidCache: [pid_t: ArchInfo?] = [:]    // guarded by archLock

    /// Header window for the pure decoder: fat_magic + nfats (8 B) + 20 B per
    /// fat_arch ⇒ covers up to 51 slices; real system binaries carry ≤4.
    private static let headerWindowBytes = 1024

    private static func readArch(_ path: String) -> ArchInfo? {
        guard let h = FileHandle(forReadingAtPath: path),
              let d = try? h.read(upToCount: Self.headerWindowBytes) else { return nil }
        try? h.close()
        return archInfo(header: d)
    }

    /// Pure Mach-O decode of the header window (internal for unit tests — no I/O).
    /// Kind semantics mirror macOS System Information's "Kind" — derived from the
    /// SET of architectures present, never from the host or the first slice:
    ///   thin arm64/arm64e → "Apple Silicon", thin x86_64 → "Intel",
    ///   fat with any arm slice + x86_64 → "Apple Silicon (Universal)",
    ///   fat with only Intel slices → "Intel (Universal)".
    /// `slices` lists recognized slice names in fat-header order; unknown cputypes
    /// are skipped, and if nothing is recognized → nil (honest dash). < 12 bytes
    /// or unknown magic → nil. A truncated window still decodes every fully
    /// readable fat_arch entry (cputype alone suffices; subtype → arm64 when cut).
    static func archInfo(header data: Data) -> ArchInfo? {
        guard data.count >= 12 else { return nil }
        let b = [UInt8](data)
        func u32le(_ o: Int) -> UInt32 { UInt32(b[o]) | UInt32(b[o + 1]) << 8 | UInt32(b[o + 2]) << 16 | UInt32(b[o + 3]) << 24 }
        func u32be(_ o: Int) -> UInt32 { UInt32(b[o]) << 24 | UInt32(b[o + 1]) << 16 | UInt32(b[o + 2]) << 8 | UInt32(b[o + 3]) }
        // CPU_TYPE_ARM64 (12) subtype map: 0 = plain arm64, 2 = ARM64E,
        // 2|0xA = arm64e.x1 perf-core variant (live-verified on /usr/sbin/mdnsresponder).
        func arm64Name(_ sub: UInt32) -> String {
            switch sub {
            case 2:  return "arm64e"
            case 12: return "arm64e.x1"
            default: return "arm64"
            }
        }
        switch u32le(0) {
        case 0xfeed_facf:                       // MH_MAGIC_64 thin (little-endian header)
            switch u32le(4) {                   // cputype LE
            case 0x0100_000c: return ArchInfo(kind: "Apple Silicon", slices: [arm64Name(u32le(8))])
            case 0x0100_0007: return ArchInfo(kind: "Intel", slices: ["x86_64"])
            default: return nil
            }
        case 0xbeba_feca:                       // FAT_MAGIC stored big-endian
            let nfats = Int(u32be(4))
            guard nfats > 0, nfats <= 51 else { return nil }
            var slices: [String] = []
            var hasArm = false, hasIntel = false
            for i in 0..<nfats {
                let e = 8 + 20 * i              // fat_arch entry start
                guard e + 4 <= b.count else { break }            // window cut mid-entry
                let cpu = u32be(e)              // fat_arch.cputype BE (live-verified on
                                                // /usr/sbin/mdnsresponder: real binaries use
                                                // the ABI64 form 0x01000007 x86_64 /
                                                // 0x0100000C arm64 — otool prints these raw;
                                                // the bare 7/12 legacy forms are accepted too,
                                                // which folds ancient i386/armv7 into the same
                                                // family — harmless for Kind, see nil rule)
                let subRaw = e + 8 <= b.count ? u32be(e + 4) : 0   // cpusubtype BE —
                                                    // low byte is the real CPU_SUBTYPE_*;
                                                    // upper bytes carry fat capability bits
                                                    // (live-verified: arm64e = 0x80000002,
                                                    // otool splits "capabilities 0x80").
                switch cpu {
                case 7, 0x0100_0007: slices.append("x86_64"); hasIntel = true
                case 12, 0x0100_000C: slices.append(arm64Name(subRaw & 0xFF)); hasArm = true
                default: break                                   // unknown — not listed
                }
            }
            guard !slices.isEmpty else { return nil }   // nothing recognized — dash honestly
            if hasArm {
                return ArchInfo(kind: hasIntel ? "Apple Silicon (Universal)" : "Apple Silicon",
                                slices: slices)
            }
            return ArchInfo(kind: "Intel (Universal)", slices: slices)
        default: return nil                     // 32-bit/fat64/unknown — dash honestly
        }
    }

    /// Cross-euid path fallback for architecture resolution: proc_pidpath fails on
    /// pids with a different effective uid (Details dashed every root-owned row).
    /// `/bin/ps -o comm= -p PID` prints the executable path for ALL pids even
    /// unprivileged (live-verified: uid 501 reading root-owned pid 1 → /sbin/launchd).
    /// Cached per-pid INCLUDING failures, so a pid costs at most one ps spawn per
    /// launch (pid reuse can keep a stale path — display-only impact, same lifetime
    /// class as the per-path arch cache). Spawns a child and blocks the CALLER:
    /// Subprocess.runSync asserts off-main, and main-thread callers skip this step
    /// entirely (honest nil → dash).
    private static func psExePath(pid: pid_t) -> String? {
        psLock.lock()
        let cached = psPathCache[pid]
        psLock.unlock()
        if let cached { return cached }                 // .some(nil) = known dead-end
        guard !Thread.isMainThread else { return nil }  // never block main / spawn from main
        guard let (data, _) = Subprocess.runSync(path: "/bin/ps",
                                                 args: ["-o", "comm=", "-p", String(pid)],
                                                 timeout: 2) else { return nil }
        // The runner merges stderr after stdout; only accept a real path line.
        let first = String(decoding: data, as: UTF8.self)
            .split(separator: "\n").first?.trimmingCharacters(in: .whitespaces)
        let resolved = (first?.hasPrefix("/") ?? false) ? first : nil
        psLock.lock(); psPathCache[pid] = resolved; psLock.unlock()
        return resolved
    }

    private static let psLock = NSLock()
    nonisolated(unsafe) private static var psPathCache: [pid_t: String?] = [:]  // guarded by psLock

    /// pid → effective uid map from one sysctl KERN_PROC_ALL pass (e_ucred.cr_uid —
    /// the effective uid, unlike ProcBasic.uid which carries p_ruid). RETAINED for
    /// the one-off dump-check in Engine.setTaskPriority ONLY — the per-tick loop
    /// reads ProcBasic.euid instead (same value, no second full sysctl pass).
    public static func euidByPid() -> [pid_t: UInt32] {
        var map: [pid_t: UInt32] = [:]
        map.reserveCapacity(512)
        for kp in allKinfoProcs() {
            let pid = kp.kp_proc.p_pid
            guard pid > 0 else { continue }
            map[pid] = kp.kp_eproc.e_ucred.cr_uid
        }
        return map
    }

    private static func commString(_ comm: (CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar)) -> String {
        withUnsafeBytes(of: comm) { raw in
            String(cString: raw.bindMemory(to: CChar.self).baseAddress!)
        }
    }

    /// proc_bsdinfo: lineage + start time. nil = process vanished mid-scan.
    public static func bsdInfo(pid: pid_t) -> (ppid: Int32, uid: UInt32, startTime: Date?)? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.stride)
        let got = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size)
        guard got == size else { return nil }
        let start = info.pbi_start_tvsec > 0
            ? Date(timeIntervalSince1970: TimeInterval(info.pbi_start_tvsec)
                   + TimeInterval(info.pbi_start_tvusec) / 1_000_000)
            : nil
        return (Int32(bitPattern: info.pbi_ppid), info.pbi_uid, start)
    }

    /// Total accumulated CPU time (user + system) in ms. Windows Details "CPU time" column.
    public static func cpuTimeMS(pid: pid_t) -> Double? {
        guard let r = rusage(pid: pid) else { return nil }
        return Double(r.ri_user_time + r.ri_system_time) / 1_000_000.0   // ns → ms
    }

    /// Cumulative CPU time (user+system) in nanoseconds via proc_pidinfo PROC_PIDTASKINFO.
    /// Returns nil on failure (other-user/root processes, permission denied).
    public static func cpuTimeNS(pid: pid_t) -> UInt64? {
        var ti = proc_taskinfo()
        let size = Int32(MemoryLayout<proc_taskinfo>.stride)
        let got = proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &ti, size)
        guard got == size else { return nil }
        return ti.pti_total_user + ti.pti_total_system   // both in nanoseconds
    }

    /// Resident set size (RSS) in bytes via the SAME PROC_PIDTASKINFO struct.
    /// This is the App Store variant's Memory column source: in-app measurement
    /// (2026-12-26) showed proc_pid_rusage denied for pids outside the sandbox
    /// container (the earlier probe's "PASS" was a same-session child), while
    /// PROC_PIDTASKINFO succeeds for all visible foreign pids (13/13 rows).
    /// RSS is Windows' working-set analog — a real kernel value, a different
    /// measure than Activity Monitor's footprint (documented in the variant doc).
    public static func residentBytes(pid: pid_t) -> UInt64? {
        var ti = proc_taskinfo()
        let size = Int32(MemoryLayout<proc_taskinfo>.stride)
        let got = proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &ti, size)
        guard got == size else { return nil }
        return ti.pti_resident_size
    }

    /// Best-effort thread count via task_for_pid + task_threads. Without root or the
    /// debugger entitlement this succeeds ONLY for our own task (verified on macOS 26);
    /// every other pid returns nil. Guarded so failures are silent — never crash, never log.
    /// FAILED PIDS ARE MEMOIZED PERMANENTLY: task_for_pid permission is a property of
    /// the caller's entitlements, not of the process — once a pid fails it can only
    /// fail again (pid reuse lands on another foreign process → still EPERM), so we
    /// never pay the mach round-trip twice for a dead-end pid.
    public static func threadCount(pid: pid_t) -> Int? {
        threadFailLock.lock()
        let knownDeadEnd = threadFailedPids.contains(pid)
        threadFailLock.unlock()
        if knownDeadEnd { return nil }

        var task: task_t = 0
        guard task_for_pid(mach_task_self_, pid, &task) == KERN_SUCCESS else {
            markThreadCountUnresolvable(pid); return nil
        }
        defer { _ = mach_port_deallocate(mach_task_self_, task) }
        var threads: thread_act_array_t?
        var count: mach_msg_type_number_t = 0
        guard task_threads(task, &threads, &count) == KERN_SUCCESS, let list = threads else {
            markThreadCountUnresolvable(pid); return nil
        }
        vm_deallocate(mach_task_self_,
                      vm_address_t(UInt(bitPattern: UnsafeRawPointer(list))),
                      vm_size_t(count) * vm_size_t(MemoryLayout<thread_t>.stride))
        return Int(count)
    }

    private static let threadFailLock = NSLock()
    nonisolated(unsafe) private static var threadFailedPids: Set<pid_t> = []  // guarded by threadFailLock

    private static func markThreadCountUnresolvable(_ pid: pid_t) {
        threadFailLock.lock(); defer { threadFailLock.unlock() }
        threadFailedPids.insert(pid)
    }

    /// Resolve uid → short username via getpwuid, cached per-uid across ticks so we
    /// never hit the directory service for every pid on every tick. getpwuid returns a
    /// pointer to static storage and is not thread-safe, so access is serialized; the
    /// lock is only held for the (fast, once-per-uid) lookup. Failures cache as nil → dash.
    public static func userName(uid: UInt32) -> String? {
        pwCacheLock.lock()
        defer { pwCacheLock.unlock() }
        if let cached = pwNameCache[uid] { return cached }   // cached is String? (nil = known-unresolvable)
        let name: String?
        if let pw = getpwuid(uid) {
            name = String(cString: pw.pointee.pw_name)
        } else {
            name = nil
        }
        pwNameCache[uid] = name
        return name
    }

    private static let pwCacheLock = NSLock()
    nonisolated(unsafe) private static var pwNameCache: [UInt32: String?] = [:]  // guarded by pwCacheLock
    nonisolated(unsafe) private static var pwUidCache: [String: UInt32?] = [:]   // guarded by pwCacheLock

    /// Reverse lookup username → uid via getpwnam, locked + cached exactly like
    /// userName(uid:) — getpwuid and getpwnam share the SAME static passwd buffer,
    /// so both directions must serialize on the same lock. This is the single
    /// sanctioned path (UsersSampler.uidForUsername delegates here); never call
    /// getpwnam directly elsewhere. Failures cache as nil → dash.
    public static func uidForUserName(_ name: String) -> UInt32? {
        pwCacheLock.lock(); defer { pwCacheLock.unlock() }
        if let cached = pwUidCache[name] { return cached }
        let uid: UInt32? = getpwnam(name).map { UInt32($0.pointee.pw_uid) }
        pwUidCache[name] = uid
        return uid
    }

    /// Physical footprint — the number Activity Monitor and Windows Task Manager show.
    public static func physFootprintBytes(pid: pid_t) -> UInt64? {
        rusage(pid: pid)?.ri_phys_footprint
    }

    /// Cumulative disk I/O (bytes). rusage_info_v4 field — best-effort per Apple;
    /// EPERM (other users) → nil.
    public static func diskBytes(pid: pid_t) -> (read: UInt64, written: UInt64)? {
        guard let r = rusage(pid: pid) else { return nil }
        return (r.ri_diskio_bytesread, r.ri_diskio_byteswritten)
    }

    // MARK: - Pure math (unit-testable)

    /// Windows per-process CPU: 100 % == one full core over the interval.
    /// - cpuDeltaMS: process CPU-ms consumed in the interval
    /// - intervalMS: wall interval in ms
    /// NOTE: Windows Task Manager divides by core count only for the TOTAL bar;
    /// per-process stays core-relative, matching our ProcUsage doc.
    public static func percentOfOneCore(cpuDeltaMS: Double, intervalMS: Double) -> Double {
        guard intervalMS > 0, cpuDeltaMS >= 0 else { return 0 }
        return min(cpuDeltaMS / intervalMS * 100.0, 100.0 * Double(coreCount()))
    }

    /// Rate with counter-reset clamp (cur < prev → 0, never negative).
    public static func ratePerSec(prev: UInt64, cur: UInt64, intervalMS: Double) -> Double {
        guard intervalMS > 0, cur >= prev else { return 0 }
        return Double(cur - prev) / (intervalMS / 1000.0)
    }

    public static func coreCount() -> Int {
        var n: Int32 = 0
        var size = MemoryLayout<Int32>.stride
        guard sysctlbyname("hw.ncpu", &n, &size, nil, 0) == 0, n > 0 else { return 1 }
        return Int(n)
    }

    // MARK: - Internals

    private static func rusage(pid: pid_t) -> rusage_info_v4? {
        var ri = rusage_info_v4()
        // C: proc_pid_rusage(pid, flavor, rusage_info_t *out) — rusage_info_t is itself
        // an opaque struct pointer; bit-cast our &v4 storage to what the import expects.
        let kr = withUnsafeMutablePointer(to: &ri) { ptr in
            proc_pid_rusage(pid, RUSAGE_INFO_V4,
                            unsafeBitCast(ptr, to: UnsafeMutablePointer<rusage_info_t?>.self))
        }
        return kr == 0 ? ri : nil
    }

    private static func exePath(pid: pid_t) -> String? {
        // PROC_PIDPATHINFO_MAXSIZE (4 × MAXPATHLEN = 4096) is not imported into Swift.
        // One shared scratch buffer instead of a fresh 4 KB allocation per pid per
        // tick (allProcs calls this ~700×/pass); proc_pidpath NUL-terminates, so
        // stale tail bytes can't leak into the String.
        exePathLock.lock(); defer { exePathLock.unlock() }
        let n = proc_pidpath(pid, &exePathBuf, UInt32(exePathBuf.count))
        guard n > 0 else { return nil }
        return String(cString: exePathBuf)
    }

    private static let exePathLock = NSLock()
    nonisolated(unsafe) private static var exePathBuf: [CChar] =
        Array(repeating: 0, count: 4096)   // guarded by exePathLock

    private static func procName(pid: pid_t) -> String? {
        var buf = [CChar](repeating: 0, count: Int(MAXCOMLEN) + 1)
        let n = proc_name(pid, &buf, UInt32(buf.count))
        return n > 0 ? String(cString: buf) : nil
    }
}

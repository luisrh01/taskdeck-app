import Foundation
import AppKit
import Observation

/// Windows Task Manager priority classes — honest macOS analogs.
/// nice values: normal 0, high -10, realtime -15 (negative nice requires same-user;
/// realtime additionally wants root — setTaskPriority only attempts same-uid pids).
public enum TMTaskPriority: String, CaseIterable {
    case normal
    case high
    case realtime
}

/// Live per-process numbers for the Processes/Details tables. nil renders "—"
/// (no real value available for that pid at that moment).
public struct LiveUsage: Sendable {
    public var cpuPercent: Double?       // % of ONE core (Windows convention)
    public var memBytes: UInt64?
    public var diskBytesPerSec: Double?  // read + write
    public var netInBps: Double?
    public var netOutBps: Double?
    /// % of GPU time from the powermetrics helper (nil = daemon/OS no data).
    public var gpuPercent: Double?
    /// powermetrics Energy Impact (unitless); sums across subtree like Windows.
    public var energyImpact: Double?
    /// Cumulative CPU time (user+system) in nanoseconds; nil if unavailable.
    public var cpuTimeNs: UInt64?
    /// Short username for process owner; nil if uid unresolvable.
    public var userName: String?
    /// Thread count (best-effort; nil unless task_for_pid succeeds).
    public var threadCount: Int?
    /// Windows "Status" column analog. HONEST: proc_pidinfo PROC_PIDTBSDINFO's
    /// pbi_status only carries P_TRACED/P_STOPPED-class bits — there is NO public
    /// "not responding" signal on macOS (that's a WindowServer/AppKit concept, not
    /// per-pid kernel state). So this is ALWAYS nil; the UI dashes it. Never fabricate.
    public var statusNote: String?
    /// Mach-O architecture of the pid's executable — System-Information-style Kind
    /// ('Apple Silicon', 'Apple Silicon (Universal)', 'Intel'); nil = unresolvable
    /// (unreadable path/no perms, or unknown magic). Fat binaries decode ALL slices.
    public var architecture: String?

    public init(cpuPercent: Double? = nil, memBytes: UInt64? = nil,
                diskBytesPerSec: Double? = nil, netInBps: Double? = nil,
                netOutBps: Double? = nil, gpuPercent: Double? = nil,
                energyImpact: Double? = nil, cpuTimeNs: UInt64? = nil,
                userName: String? = nil, threadCount: Int? = nil,
                statusNote: String? = nil, architecture: String? = nil) {
        self.cpuPercent = cpuPercent; self.memBytes = memBytes
        self.diskBytesPerSec = diskBytesPerSec
        self.netInBps = netInBps; self.netOutBps = netOutBps
        self.gpuPercent = gpuPercent; self.energyImpact = energyImpact
        self.cpuTimeNs = cpuTimeNs; self.userName = userName
        self.threadCount = threadCount
        self.statusNote = statusNote; self.architecture = architecture
    }
}

/// 60-sample @ 1 s series for the Performance graphs (Windows rail parity).
public struct PerfHistory: Sendable {
    public var cpu = RingBuffer<Double>(capacity: 60)
    public var memoryPercent = RingBuffer<Double>(capacity: 60)
    public var diskActivePercent = RingBuffer<Double>(capacity: 60)
    public var netSendBps = RingBuffer<Double>(capacity: 60)
    public var netRecvBps = RingBuffer<Double>(capacity: 60)
    public var gpu = RingBuffer<Double>(capacity: 60)

    public init() {}

    public mutating func push(cpu: Double?, memPercent: Double?, diskActive: Double?,
                              netSendBps: Double?, netRecvBps: Double?, gpu: Double? = nil) {
        if let cpu { self.cpu.append(cpu) }
        if let memPercent { self.memoryPercent.append(memPercent) }
        if let diskActive { self.diskActivePercent.append(diskActive) }
        if let netSendBps { self.netSendBps.append(netSendBps) }
        if let netRecvBps { self.netRecvBps.append(netRecvBps) }
        if let gpu { self.gpu.append(gpu) }
    }
}

/// Heavy per-tick sampling result (produced off the main actor).
struct TickOut: Sendable {
    var at: Date
    var procs: [ProcBasic] = []
    var cpuTicksNow: [[UInt32]]?
    var perCore: [Double]?
    var cpuTotal: Double?
    var memory: MemoryStats?
    var diskInfo: DiskInfo?
    var diskCounters: DiskCounters?
    var diskRates: DiskRates?
    var ifaces: [InterfaceCounter] = []
    var top: TopSnapshot?
    /// Same-owner cumulative disk I/O (rusage) — diffs become the Disk column.
    var diskCum: [pid_t: (read: UInt64, written: UInt64)] = [:]
    /// Same-owner cumulative CPU ms (rusage) — feeds App-history accumulation.
    var cpuCumMS: [pid_t: Double] = [:]
    /// Fresh nettop cumulative rows when a nettop pass completed this tick.
    var netRows: [ProcNetIO]?
    /// AGX GPU utilization % (nil on non-AGX hosts / before first read).
    var gpuPercent: Double?
    var gpuRendererPercent: Double?
    var gpuTilerPercent: Double?
    /// AGX "In use system memory" bytes (GPU page footer).
    var gpuMemoryInUseBytes: UInt64?
    /// Per-pid cumulative CPU time (ns) from PROC_PIDTASKINFO; nil for other-user pids.
    var cpuTimeNSByPid: [pid_t: UInt64] = [:]
    /// Per-pid Memory column bytes for the App Store variant ONLY (always empty
    /// otherwise — zero cost elsewhere): pti_resident_size via PROC_PIDTASKINFO.
    /// NOT ri_phys_footprint — proc_pid_rusage proved denied for out-of-container
    /// pids in the sandboxed app context (in-app measurement 2026-12-26), while
    /// PROC_PIDTASKINFO returns data for every visible pid.
    var memBytesByPid: [pid_t: UInt64] = [:]
    /// Per-pid resolved username (getpwuid, cached); absent key = unresolvable → dash.
    var userNameByPid: [pid_t: String] = [:]
    /// Per-pid thread count (best-effort task_for_pid; absent key = unavailable → dash).
    var threadCountByPid: [pid_t: Int] = [:]
    /// Mach-O arch per pid ('arm64'/'x86_64'); absent = dash.
    var architectureByPid: [pid_t: String] = [:]
    /// Fresh per-adapter STATIC details (display name/IPs/link state/speed — rates
    /// excluded) sampled off-main; nil = not refreshed this tick (Engine reuses its
    /// cache). Refreshed only when the candidate interface set changed or on the
    /// every-4th-tick cadence — SCDynamicStore/CoreWLAN queries are not free.
    var adapterDetails: [String: NetInterfaceSample]?
    /// System DNS servers when the periodic resolver query ran (every 4th tick).
    var dnsServers: [String]?
    /// utmpx login sessions when the periodic pass ran (every 5th tick).
    var userSessions: [UserSession]?
}

/// Central sampling clock + published state for every page.
@MainActor
@Observable
public final class Engine {
    // MARK: Published (main-actor) state — mutated only at tick boundaries.

    public private(set) var procs: [ProcBasic] = []
    public private(set) var usageByPid: [pid_t: LiveUsage] = [:]
    /// Per-pid SUBTREE totals (parent+descendants) — Processes-tab rows display
    /// and sort on these; Details/Users keep per-process usageByPid.
    public private(set) var aggByPid: [pid_t: LiveUsage] = [:]
    /// Latest powermetrics helper snapshot (nil until daemon produces data).
    public private(set) var pmSnapshot: PowerMetricsSnapshot?
    public private(set) var appsBytes: UInt64 = 0   // Activity Monitor 'App Memory'
    public private(set) var cpuTotalPercent: Double?
    public private(set) var perCorePercent: [Double] = []
    /// Shared per-core CPU ring (M5a follow-up): outer = cores, inner =
    /// oldest → newest samples capped at 60 per core; appended once per
    /// published per-core tick in apply(out) so it survives page switches.
    /// Newest last; empty until the first per-core sample is published.
    public private(set) var perCoreHistory: [[Double]] = []
    public private(set) var memory: MemoryStats?
    public private(set) var diskInfo: DiskInfo?
    public private(set) var diskRates: DiskRates?
    public private(set) var adapters: [NetInterfaceSample] = []
    /// AGX GPU utilization % (nil before first read or on non-AGX hosts).
    public private(set) var gpuPercent: Double?
    public private(set) var gpuRendererPercent: Double?
    public private(set) var gpuTilerPercent: Double?
    /// Live GPU memory in use (AGX unified-pool bytes); nil until first sample.
    public private(set) var gpuMemoryInUseBytes: UInt64?
    /// Static Metal device facts (nil where no Metal device exists).
    public var gpuHardwareInfo: GPUHardwareInfo? { GPUSampler.hardwareInfo }
    /// System DNS resolver addresses (SCDynamicStore; refreshed periodically).
    public private(set) var dnsServers: [String] = []
    /// Root volume filesystem name ('APFS'), read once.
    public private(set) var rootFSName: String?
    /// Live login sessions (utmpx), refreshed every 5th tick.
    public private(set) var userSessions: [UserSession] = []
    /// launchd startup types (label → Automatic/Manual/Disabled), populated on
    /// demand when the Services page first appears (budgeted, never blocks).
    public private(set) var serviceTypes: [String: ServiceStartupType] = [:]
    public private(set) var totalProcesses: Int?
    public private(set) var totalThreads: Int?
    public private(set) var history = PerfHistory()
    public let historyStore = HistoryStore()

    // MARK: Sampling bookkeeping (never observed)

    @ObservationIgnored private var cpuTicksPrev: [[UInt32]]?
    @ObservationIgnored private var diskPrev: DiskCounters?
    @ObservationIgnored private var ifacePrev: [String: InterfaceCounter] = [:]
    @ObservationIgnored private var netProcPrev: [pid_t: ProcNetIO] = [:]
    @ObservationIgnored private var lastNetDate: Date?
    @ObservationIgnored private var diskCumPrev: [pid_t: (read: UInt64, written: UInt64)] = [:]
    @ObservationIgnored private var cpuCumPrev: [pid_t: Double] = [:]
    /// Carried top snapshot: the bridge runs every other tick (-l 2 costs
    /// ~1.7 s); between passes the last CPU/mem values stay displayed.
    @ObservationIgnored private var topCache: TopSnapshot?
    /// Carried per-pid net rates for the ticks between nettop passes (nettop
    /// runs every 4th tick; usageByPid rebuilds each tick, so without this the
    /// Net column would blink to dashes ~3/4 of the time).
    @ObservationIgnored private var netRatesCache: [pid_t: (Double, Double)] = [:]
    #if APP_STORE_VARIANT
    /// Previous-tick PROC_PIDTASKINFO cumulative ns — the CPU% interval base for
    /// the sandbox variant (no top bridge; see apply()'s APP_STORE_VARIANT arm).
    @ObservationIgnored private var cpuNSTicksPrev: [pid_t: UInt64] = [:]
    #endif
    /// True after the first successful nettop pass. Processes ABSENT from
    /// nettop -P have no network connections at all — zero sockets means zero
    /// throughput — so once any pass exists they honestly display 0, matching
    /// Windows (which shows 0 for every idle process). Before the first pass
    /// there is no evidence yet, so those rows stay dashes.
    @ObservationIgnored private var netPassDone = false
    @ObservationIgnored private var lastTickDate: Date?
    @ObservationIgnored private var tickCount = 0
    @ObservationIgnored private var running = false
    @ObservationIgnored private var loopTask: Task<Void, Never>?
    /// Latest per-adapter STATIC details (no rates) from the detached tick job;
    /// replaced wholesale whenever out.adapterDetails arrives (refresh ticks).
    @ObservationIgnored private var adapterDetailCache: [String: NetInterfaceSample] = [:]
    /// pids of regular (Dock) applications — refreshed from NSWorkspace per tick.
    public private(set) var appPIDs: Set<pid_t> = []

    public init() {}

    // MARK: Lifecycle

    /// Tick generation: bumped by start()/stop() (and therefore setInterval,
    /// which sequences stop→start). A detached tick captures the generation it
    /// started in; if it no longer matches when the (up to ~25 s) sampling
    /// finishes, the result belongs to a dead run and is discarded — never
    /// applied over a fresh one.
    @ObservationIgnored private var generation = 0

    /// Start the sampling loop. `intervalMS` is the target cadence; a tick costs
    /// ~1 s (top bridge) + 2 s nettop on alternating ticks (bridges run inside
    /// one detached job), so effective refresh is ~1–3 s. Documented v1 tradeoff.
    public func start(intervalMS ms: Int = 1000) {
        guard !running else { return }
        intervalMS = max(500, ms)
        running = true
        generation += 1
        let myGen = generation
        loopTask = Task { [weak self] in
            while let self, await self.running {
                let started = Date()
                await self.tickOnce(generation: myGen)
                let spent = Int(Date().timeIntervalSince(started) * 1000)
                let wait = max(50, await self.intervalMS - spent)
                try? await Task.sleep(for: .milliseconds(wait))
            }
        }
    }

    public func stop() { running = false; generation += 1; loopTask?.cancel(); flushHistory() }

    /// Flush debounced app-history deltas to disk (termination path —
    /// saveIfNeeded() only writes every 10 s, forceSave covers the tail).
    public func flushHistory() { historyStore.forceSave() }

    /// Change refresh cadence (Settings ⋮ "Update speed": 1/2/4 s). ALWAYS
    /// restarts the loop — a cadence change while stopped must take effect on
    /// relaunch AND sampling must resume, so a user who changed the speed sees
    /// live data again (the old `guard running else { return }` silently kept a
    /// stopped engine stopped). stop()→start() bumps the generation so any
    /// in-flight tick's result is discarded instead of landing on the new run.
    public func setInterval(_ ms: Int) {
        intervalMS = max(500, ms)
        stop()
        start(intervalMS: intervalMS)
    }

    @ObservationIgnored private var intervalMS = 1000

    // MARK: Tick

    private func tickOnce(generation myGen: Int) async {
        tickCount += 1
        // nettop (-L 1 ≈ 5 s) every fourth tick; top (-l 2 ≈ 1.7 s) on the
        // other ticks, so one tick never pays for both bridges. In the App
        // Store variant BOTH spawns are sandbox-dead (nettop exit 70, top
        // EPERM — probe 2026-12-26), so the top bridge never runs (nettop is
        // a no-op inside NetworkSampler.runNettop) and CPU/mem are derived
        // from proc_pidinfo/rusage deltas in apply() instead.
        #if APP_STORE_VARIANT
        let wantNettop = tickCount % 4 == 1   // runNettop returns nil here — cadence kept for code identity
        #else
        let wantNettop = tickCount % 4 == 1
        let wantTop = !wantNettop
        #endif
        // Adapter details (SCDynamicStore/CoreWLAN) + DNS: every 4th tick, on
        // the first tick, or when the candidate interface set changed since the
        // previous tick. utmpx sessions: every 5th tick (first tick included).
        // All of these used to run on the MAIN actor inside apply().
        let wantIfaceDetails = tickCount == 1 || tickCount % 4 == 0
        let wantSessions = tickCount == 1 || tickCount % 5 == 1
        let prevCandidateNames = Set(ifacePrev.keys.filter(Self.isPhysicalCandidate))
        let prevT = cpuTicksPrev
        let prevD = diskPrev
        let lastTick = lastTickDate
        let myUID = getuid()
        let now = Date()

        let out = await Task.detached(priority: .userInitiated) { () -> TickOut in
            var o = TickOut(at: now)
            o.procs = ProcessSampler.allProcs()

            if let ticks = CPUSampler.readTicks() {
                o.cpuTicksNow = ticks
                if let p = prevT, p.count == ticks.count {
                    let perCore = CPUSampler.percents(from: p, now: ticks)
                    o.perCore = perCore
                    if !perCore.isEmpty { o.cpuTotal = perCore.reduce(0, +) / Double(perCore.count) }
                }
            }

            o.memory = MemorySampler.stats()
            o.diskInfo = DiskSampler.systemDriveInfo()
            o.diskCounters = DiskSampler.systemCounters()
            if let p = prevD, let c = o.diskCounters {
                let ms = lastTick.map { now.timeIntervalSince($0) * 1000 } ?? 1000
                o.diskRates = DiskSampler.rates(prev: p, cur: c, intervalMS: ms)
            }
            o.ifaces = NetworkSampler.interfaceCounters()

            // Entitled-bridge CPU/MEM for every process (see TopBridge docs).
            #if !APP_STORE_VARIANT
            if wantTop { o.top = TopBridge.sample() }
            #endif

            // AGX GPU utilization (IORegistry property read; cheap, every tick).
            if let g = GPUSampler.sample() {
                o.gpuPercent = g.utilizationPercent
                o.gpuRendererPercent = g.rendererPercent
                o.gpuTilerPercent = g.tilerPercent
                o.gpuMemoryInUseBytes = g.memoryInUseBytes
            }

            // Same-owner cumulative counters (public API, no bridge needed).
            var disk: [pid_t: (UInt64, UInt64)] = [:]
            var cpuMS: [pid_t: Double] = [:]
            for pr in o.procs where Int(pr.uid) == Int(myUID) {
                if let d = ProcessSampler.diskBytes(pid: pr.pid) { disk[pr.pid] = (d.read, d.written) }
                if let c = ProcessSampler.cpuTimeMS(pid: pr.pid) { cpuMS[pr.pid] = c }
            }
            o.diskCum = disk
            o.cpuCumMS = cpuMS

            // Activity-Monitor inspector metrics (honest nils; all off-main syscalls).
            // ONE pass over o.procs: euid and path were resolved inside allProcs'
            // single sysctl/proc_pidpath pass (ProcBasic.euid/.path), so no second
            // kernel enumeration (old ProcessSampler.euidByPid) and no per-pid path
            // re-resolution for the arch lookup anymore.
            var cpuNS: [pid_t: UInt64] = [:]
            // threadCount: best-effort task_for_pid; unprivileged this only resolves
            // our own task, and FAILED pids are memoized in the sampler, so steady-
            // state ticks skip the mach round-trips for foreign pids entirely.
            var threads: [pid_t: Int] = [:]
            // architecture: Mach-O magic of the known exe path (cached per-path; nil
            // for other-owner pids whose path is unresolvable).
            var archs: [pid_t: String] = [:]
            // userName: effective uid (e_ucred.cr_uid) → locked+cached getpwuid.
            var names: [pid_t: String] = [:]
            for pr in o.procs {
                if let t = ProcessSampler.cpuTimeNS(pid: pr.pid) { cpuNS[pr.pid] = t }
                if let t = ProcessSampler.threadCount(pid: pr.pid) { threads[pr.pid] = t }
                if let a = ProcessSampler.architecture(path: pr.path, pid: pr.pid) { archs[pr.pid] = a }
                if let n = ProcessSampler.userName(uid: pr.euid) { names[pr.pid] = n }
            }
            o.cpuTimeNSByPid = cpuNS
            o.threadCountByPid = threads
            o.architectureByPid = archs
            o.userNameByPid = names
            #if APP_STORE_VARIANT
            // Memory column source in the absence of the top bridge: RSS from
            // PROC_PIDTASKINFO (pti_resident_size) — the one per-pid memory
            // number the sandbox lets us read for foreign pids (13/13 live-
            // verified 2026-12-26; ri_phys_footprint via rusage is denied
            // out-of-container, honest dashes there instead of guessing).
            var phys: [pid_t: UInt64] = [:]
            for pr in o.procs {
                if let f = ProcessSampler.residentBytes(pid: pr.pid) { phys[pr.pid] = f }
            }
            o.memBytesByPid = phys
            #endif

            if wantNettop, let raw = NetworkSampler.runNettop(timeoutSeconds: 25) {
                o.netRows = NetworkSampler.parseNettop(raw)
            }

            // Adapter static details + DNS (moved off the main actor; previously
            // every apply() re-queried SCDynamicStore/CoreWLAN for every adapter).
            // Byte counters change constantly but say NOTHING about details, so the
            // trigger is the candidate-SET changing (plug/unplug) or the 4-tick
            // cadence (addresses/link-speed changes without a set change).
            let candidateNames = o.ifaces.map(\.name).filter(Engine.isPhysicalCandidate)
            if wantIfaceDetails || Set(candidateNames) != prevCandidateNames {
                var details: [String: NetInterfaceSample] = [:]
                for name in candidateNames {
                    var sample = NetworkSampler.adapterDetails(name: name)
                    sample.linkSpeedMbps = NetworkSampler.linkSpeedMbps(ifName: name)
                    details[name] = sample
                }
                o.adapterDetails = details
            }
            if wantIfaceDetails { o.dnsServers = NetworkSampler.dnsServers() }
            // utmpx uses process-global state; the detached job is the single
            // caller now (one job at a time — tickOnce awaits before starting the next).
            if wantSessions { o.userSessions = UsersSampler.sessions() }
            return o
        }.value

        // Discard results from a dead generation (stop()/setInterval happened
        // while this up-to-25 s sample ran) — never publish stale data over a
        // fresh run's first tick.
        guard myGen == generation, !Task.isCancelled else { return }
        apply(out)
    }

    // MARK: Apply (main actor): diffs against stored prev state, then publish.

    private func apply(_ out: TickOut) {
        let intervalMS = max(1, lastTickDate.map { out.at.timeIntervalSince($0) * 1000 } ?? 1000)

        // ----- adapters: interface deltas over CACHED static details ---------
        // Static details (name/IPs/link/speed) come from the detached job only
        // when refreshed (out.adapterDetails != nil); between refreshes the
        // cached copy is reused, so SCDynamicStore/CoreWLAN are queried every
        // 4th tick (or on interface-set change) instead of every apply().
        if let fresh = out.adapterDetails { adapterDetailCache = fresh }
        var adapterSamples: [NetInterfaceSample] = []
        var sendTotal = 0.0, recvTotal = 0.0
        for cur in out.ifaces {
            guard Self.isPhysicalCandidate(cur.name) else { continue }
            guard var sample = out.adapterDetails?[cur.name]
                    ?? adapterDetailCache[cur.name] else { continue }  // no details yet (first tick pre-refresh)
            if let prev = ifacePrev[cur.name] {
                let r = NetworkSampler.rates(prev: prev, cur: cur, intervalMS: intervalMS)
                sample.sendBytesPerSec = r.send
                sample.receiveBytesPerSec = r.receive
            }
            // Only expose adapters that are up or have an address (hide dormant).
            if sample.linkUp || sample.ipv4 != nil {
                adapterSamples.append(sample)
                sendTotal += sample.sendBytesPerSec
                recvTotal += sample.receiveBytesPerSec
            }
        }
        adapters = adapterSamples

        // ----- per-process disk & net rates ---------------------------------
        var netRates: [pid_t: (Double, Double)] = [:]
        if let rows = out.netRows {
            let netInterval = max(1, lastNetDate.map { out.at.timeIntervalSince($0) * 1000 } ?? intervalMS)
            for row in rows {
                // First sighting: Windows lists a fresh idle process as 0 Mbps —
                // show 0, not a dash (no interval measured yet either way).
                guard let prev = netProcPrev[row.pid] else { netRates[row.pid] = (0, 0); continue }
                let dIn = row.inBytes >= prev.inBytes ? Double(row.inBytes - prev.inBytes) : 0
                let dOut = row.outBytes >= prev.outBytes ? Double(row.outBytes - prev.outBytes) : 0
                netRates[row.pid] = (dIn / netInterval * 1000, dOut / netInterval * 1000)
            }
            netProcPrev = Dictionary(rows.map { ($0.pid, $0) }, uniquingKeysWith: { _, new in new })
            lastNetDate = out.at
            netRatesCache = netRates
            netPassDone = true
        } else {
            // Between nettop passes hold the last measured rates (Windows does
            // the same between its ~1 s samples) instead of dashing.
            netRates = netRatesCache
        }

        var usage: [pid_t: LiveUsage] = [:]
        // top runs on alternate ticks; carry the last snapshot so CPU/mem
        // columns hold their values instead of blinking to dashes.
        if let t = out.top { topCache = t }
        let top = out.top ?? topCache
        // Windows 'Status' parity: kernel SSTOP (public kinfo p_stat) maps to
        // Windows 'Suspended'. The third Windows value, 'Not Responding' (GUI
        // event-loop hang), has NO public API on macOS — SkyLight-private only
        // (verified against the macOS 27 SDK) — so it is deliberately absent.
        for pr in out.procs {
            var u = LiveUsage()
            #if APP_STORE_VARIANT
            // No top bridge under sandbox (spawn EPERM). CPU % derives from two
            // consecutive proc_pidinfo PROC_PIDTASKINFO cumulative samples —
            // both probe-verified sandbox-legal on foreign pids (2026-12-26) —
            // with the same Windows semantics the unsandboxed path uses
            // (percent of ONE core). Memory = pti_resident_size gathered in the
            // tick. pid-reuse (counter went backwards) → no value, honest dash.
            if let cur = out.cpuTimeNSByPid[pr.pid], let prev = cpuNSTicksPrev[pr.pid], cur >= prev {
                u.cpuPercent = ProcessSampler.percentOfOneCore(
                    cpuDeltaMS: Double(cur - prev) / 1_000_000.0,   // ns → ms
                    intervalMS: Double(intervalMS))
            }
            u.memBytes = out.memBytesByPid[pr.pid]
            #else
            if let t = top?.usage[pr.pid] {
                u.cpuPercent = t.cpuPercent
                u.memBytes = t.memBytes == 0 ? nil : t.memBytes
            }
            #endif
            if let cur = out.diskCum[pr.pid] {
                if let prev = diskCumPrev[pr.pid] {
                    let dr = ProcessSampler.ratePerSec(prev: prev.read, cur: cur.read, intervalMS: intervalMS)
                    let dw = ProcessSampler.ratePerSec(prev: prev.written, cur: cur.written, intervalMS: intervalMS)
                    u.diskBytesPerSec = dr + dw
                } else {
                    // First sighting of a process we CAN read (same-owner
                    // rusage): Windows shows 0 MB/s for idle, not a dash.
                    u.diskBytesPerSec = 0
                }
            }
            if let n = netRates[pr.pid] { u.netInBps = n.0; u.netOutBps = n.1 }
            else if netPassDone { u.netInBps = 0; u.netOutBps = 0 }   // absent from nettop ⇒ no sockets ⇒ no traffic
            // Inspector fields (sampled off-main in the tick; nil → dash).
            u.cpuTimeNs = out.cpuTimeNSByPid[pr.pid]
            u.architecture = out.architectureByPid[pr.pid]
            u.userName = out.userNameByPid[pr.pid]
            u.threadCount = out.threadCountByPid[pr.pid]
            u.statusNote = pr.stopped ? "Suspended" : nil
            usage[pr.pid] = u
        }

        // ----- powermetrics helper merge (per-pid GPU%, Energy Impact) -------
        // readCached(): mtime-keyed cache in PowerMetricsBridge (Lane 3) — file
        // re-parse happens at most once per daemon write, not once per tick.
        if let pm = PowerMetricsBridge.readCached() {
            pmSnapshot = pm
            for (pid, v) in pm.gpuByPid { usage[pid]?.gpuPercent = v }
            for (pid, v) in pm.energyByPid { usage[pid]?.energyImpact = v }
        }

        // ----- App history accumulation (same-owner GUI apps) ---------------
        appPIDs = Set(NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular }
            .map(\.processIdentifier))
        accumulateAppHistory(out: out)
        // record() is memory-only + dirty-flagged (HistoryStore): one cheap
        // main-actor check flushes at most once per 10 s instead of rewriting
        // history.json per app per tick. forceSave() covers termination.
        historyStore.saveIfNeeded(now: out.at)

        // Activity Monitor 'App memory': sum of memBytes across GUI app pids.
        appsBytes = appPIDs.reduce(UInt64(0)) { $0 + (usage[$1]?.memBytes ?? 0) }

        // ----- publish -------------------------------------------------------
        procs = out.procs
        usageByPid = usage
        aggByPid = UsageAggregation.aggregateUsage(procs: out.procs, usage: usage)
        cpuTotalPercent = out.cpuTotal ?? cpuTotalPercent   // hold first tick's nil→nil, later keep last
        if let pc = out.perCore {
            perCorePercent = pc
            // Shared per-core ring (M5a follow-up): append one sample per
            // published tick, newest last, capped at 60. Core-count change
            // (sleep/resume, hotplug) rebuilds rows so they stay aligned
            // with the live core set — same semantics as the old view ring.
            if !pc.isEmpty {
                if perCoreHistory.count != pc.count {
                    perCoreHistory = pc.map { [$0] }
                } else {
                    for i in perCoreHistory.indices {
                        perCoreHistory[i].append(pc[i])
                        if perCoreHistory[i].count > 60 {
                            perCoreHistory[i].removeFirst()
                        }
                    }
                }
            }
        }
        if let m = out.memory { memory = m }
        diskInfo = out.diskInfo ?? diskInfo
        if let r = out.diskRates { diskRates = r }
        totalProcesses = top?.totalProcesses ?? procs.count
        totalThreads = top?.totalThreads
        gpuPercent = out.gpuPercent ?? gpuPercent   // hold last on transient nil
        gpuMemoryInUseBytes = out.gpuMemoryInUseBytes ?? gpuMemoryInUseBytes
        gpuRendererPercent = out.gpuRendererPercent ?? gpuRendererPercent
        gpuTilerPercent = out.gpuTilerPercent ?? gpuTilerPercent
        if rootFSName == nil { rootFSName = DiskSampler.fileSystemName() }
        // DNS + utmpx sessions sampled off-main (tick job), delivered on their
        // refresh ticks; between refreshes the published values simply hold.
        if let dns = out.dnsServers { dnsServers = dns }
        if let sessions = out.userSessions { userSessions = sessions }
        history.push(cpu: out.cpuTotal,
                     memPercent: memory.map { WinMemory.percentOfUsed($0) },
                     diskActive: out.diskRates?.activeTimePercent,
                     netSendBps: adapters.isEmpty ? nil : sendTotal,
                     netRecvBps: adapters.isEmpty ? nil : recvTotal,
                     gpu: out.gpuPercent)

        // ----- prev state ----------------------------------------------------
        if let t = out.cpuTicksNow { cpuTicksPrev = t }
        if let d = out.diskCounters { diskPrev = d }
        ifacePrev = Dictionary(out.ifaces.map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })
        diskCumPrev = out.diskCum
        cpuCumPrev = out.cpuCumMS
        #if APP_STORE_VARIANT
        cpuNSTicksPrev = out.cpuTimeNSByPid   // CPU% interval base for the next tick
        #endif
        lastTickDate = out.at
    }

    // MARK: App history (Windows "App history" honest substitute — PLAN §3)

    private func accumulateAppHistory(out: TickOut) {
        // Names + per-day bucket; CPU ms from rusage diffs, net bytes from nettop.
        guard !appPIDs.isEmpty else { return }
        let day = Self.dayString(out.at)
        for pr in out.procs where appPIDs.contains(pr.pid) {
            let cpuDelta: Double = {
                guard let cur = out.cpuCumMS[pr.pid], let prev = cpuCumPrev[pr.pid], cur >= prev
                else { return 0 }
                return cur - prev
            }()
            let netDelta: Int64 = {
                guard let rows = out.netRows,
                      let cur = rows.first(where: { $0.pid == pr.pid }),
                      let prev = netProcPrev[pr.pid] else { return 0 }
                let din = cur.inBytes >= prev.inBytes ? cur.inBytes - prev.inBytes : 0
                let dout = cur.outBytes >= prev.outBytes ? cur.outBytes - prev.outBytes : 0
                return din + dout
            }()
            guard cpuDelta > 0 || netDelta > 0 else { continue }
            let display = NSRunningApplication(processIdentifier: pr.pid)?.localizedName ?? pr.name
            historyStore.record(app: display, day: day, cpuMS: cpuDelta, netBytes: netDelta)
        }
    }

    static func dayString(_ date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f.string(from: date)
    }

    /// Physical NIC candidates on macOS: en0/en1/… minus Apple virtual roles
    /// (ap1 hotspot, awdl, anpi* cellular basebands appear as separate classes).
    /// nonisolated: called from the detached tick job (detail-refresh decision)
    /// as well as apply().
    nonisolated static func isPhysicalCandidate(_ name: String) -> Bool {
        guard name.hasPrefix("en") else { return false }
        return !name.hasPrefix("ap") && name != "awdl0"
    }

    // MARK: Actions

    /// Populate `serviceTypes` once (Services page .task). Two budgeted
    /// launchctl passes off-main; second call is a no-op once populated/started.
    @ObservationIgnored private var serviceTypesStarted = false
    public func refreshServiceTypes() async {
        guard !serviceTypesStarted else { return }
        serviceTypesStarted = true
        let sys = await Task.detached(priority: .utility) {
            ServiceTypeSampler.startupTypes(userDomain: false)
        }.value
        let gui = await Task.detached(priority: .utility) {
            ServiceTypeSampler.startupTypes(userDomain: true)
        }.value
        var merged = sys
        for (k, v) in gui { merged[k] = v }   // user-domain jobs win on clash
        serviceTypes = merged
    }

    /// Windows "End task": close the app tree (graceful → SIGKILL after 1.5 s).
    public func endTask(_ pid: pid_t) {
        let tree = Self.tree(ofRootedAt: pid, in: ProcessSampler.allProcs()) + [pid]
        if let app = NSRunningApplication(processIdentifier: pid), app.activationPolicy == .regular {
            app.forceTerminate()
        } else {
            kill(pid, SIGTERM)
        }
        for d in tree where d != pid { kill(d, SIGKILL) }

        Task {
            try? await Task.sleep(for: .milliseconds(1500))
            if kill(pid, 0) == 0 { kill(pid, SIGKILL) }   // still alive → escalate
        }
    }

    /// All descendants of pid within the current snapshot (tree kill parity with
    /// Windows ending an app takes its helper processes).
    private func descendantsTree(ofRootedAt pid: pid_t) -> [pid_t] {
        Self.tree(ofRootedAt: pid, in: procs)
    }

    /// Tree built from a FRESH kernel pass: children spawned after the last tick
    /// must still be caught (Windows walks the live tree, not a stale snapshot).
    private static func tree(ofRootedAt root: pid_t, in procs: [ProcBasic]) -> [pid_t] {
        var childrenOf: [pid_t: [pid_t]] = [:]
        for p in procs { childrenOf[p.ppid, default: []].append(p.pid) }
        var result: [pid_t] = []
        var stack = childrenOf[root] ?? []
        while let cur = stack.popLast() {
            result.append(cur)
            stack.append(contentsOf: childrenOf[cur] ?? [])
        }
        return result
    }

    /// Windows "End process tree": kills pid + its entire descendant subtree,
    /// escalating TERM→KILL like endTask. Returns the number of processes killed.
    @discardableResult
    public func endProcessTree(_ pid: pid_t) -> Int {
        let tree = Self.tree(ofRootedAt: pid, in: ProcessSampler.allProcs()) + [pid]
        if let app = NSRunningApplication(processIdentifier: pid), app.activationPolicy == .regular {
            app.forceTerminate()
        } else {
            kill(pid, SIGTERM)
        }
        for d in tree where d != pid { kill(d, SIGKILL) }
        Task {
            try? await Task.sleep(for: .milliseconds(1500))
            if kill(pid, 0) == 0 { kill(pid, SIGKILL) }
        }
        return tree.count
    }

    /// Windows "Create dump file" honest analog: /usr/bin/sample captures ~1 s of
    /// call stacks to a .sample file (same-owner pids only — fails honestly for
    /// others). Runs off-main so the UI never blocks; returns the file path.
    public func createDumpFile(_ pid: pid_t) async -> String? {
        let out = FileManager.default.temporaryDirectory
            .appendingPathComponent("tm-dump-\(pid)-\(UUID().uuidString.prefix(8)).sample")
        return await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .utility).async {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: "/usr/bin/sample")
                p.arguments = [String(pid), "1", "-f", out.path]
                p.standardError = FileHandle.nullDevice
                p.standardOutput = FileHandle.nullDevice
                do { try p.run() } catch { cont.resume(returning: nil); return }
                p.waitUntilExit()   // ~1-2 s; already off the main actor
                let ok = p.terminationStatus == 0 && FileManager.default.fileExists(atPath: out.path)
                cont.resume(returning: ok ? out.path : nil)
            }
        }
    }

    /// Windows priority-class analog via setpriority(2). Honest macOS mapping:
    /// normal→nice 0, high→-10, realtime→-15. Negative nice needs privileges —
    /// unprivileged calls typically return false (UI shows no change; never lies).
    @discardableResult
    public func setTaskPriority(_ pid: pid_t, level: TMTaskPriority) -> Bool {
        let nice: Int32
        switch level {
        case .normal:   nice = 0
        case .high:     nice = -10
        case .realtime: nice = -15
        }
        #if APP_STORE_VARIANT
        // No euid pre-check here: the sandbox variant only ever lists the
        // current user's own GUI apps (NSWorkspace enumeration), and its
        // KERN_PROC_ALL pass cannot see foreign pids at all, so the map lookup
        // below would always fail. setpriority() on same-user pids is
        // sandbox-legal (probe 2026-12-26: PASS); a cross-user call would
        // return false honestly anyway.
        #else
        // Only attempt same-uid targets (cross-user would EPERM anyway).
        guard ProcessSampler.euidByPid()[pid] == getuid() else { return false }
        #endif
        return setpriority(PRIO_PROCESS, UInt32(pid), nice) == 0
    }
}

/// Memory percent helper (kept out of WinFormat which is display-only).
enum WinMemory {
    static func percentOfUsed(_ m: MemoryStats) -> Double {
        guard m.totalBytes > 0 else { return 0 }
        return Double(m.inUseBytes) / Double(m.totalBytes) * 100.0
    }
}

// MARK: - Subtree aggregation (Windows Processes-tab semantics)

/// Nonisolated pure logic so it is callable from the sampling loop and unit
/// tests without actor hops.
public enum UsageAggregation {
    /// Nil-tolerant sum: nil only when BOTH sides are nil (a known parent value
    /// with '—' children still shows its own number, like Windows).
    public static func sumOptional(_ a: Double?, _ b: Double?) -> Double? {
        if a == nil && b == nil { return nil }
        return (a ?? 0) + (b ?? 0)
    }

    public static func combine(_ a: LiveUsage, _ b: LiveUsage) -> LiveUsage {
        LiveUsage(
            cpuPercent: sumOptional(a.cpuPercent, b.cpuPercent),
            memBytes: { () -> UInt64? in
                if a.memBytes == nil && b.memBytes == nil { return nil }
                return (a.memBytes ?? 0) + (b.memBytes ?? 0)
            }(),
            diskBytesPerSec: sumOptional(a.diskBytesPerSec, b.diskBytesPerSec),
            netInBps: sumOptional(a.netInBps, b.netInBps),
            netOutBps: sumOptional(a.netOutBps, b.netOutBps),
            gpuPercent: sumOptional(a.gpuPercent, b.gpuPercent),
            energyImpact: sumOptional(a.energyImpact, b.energyImpact),
            cpuTimeNs: { () -> UInt64? in
                if a.cpuTimeNs == nil && b.cpuTimeNs == nil { return nil }
                return (a.cpuTimeNs ?? 0) + (b.cpuTimeNs ?? 0)
            }(),
            userName: a.userName ?? b.userName,   // parent wins; child identity survives only when the parent row itself is unknown (honest: dash only when BOTH unknown)
            threadCount: { () -> Int? in
                if a.threadCount == nil && b.threadCount == nil { return nil }
                return (a.threadCount ?? 0) + (b.threadCount ?? 0)
            }(),
            statusNote: a.statusNote ?? b.statusNote,          // parent wins, like userName
            architecture: a.architecture ?? b.architecture
        )
    }

    /// Aggregate every parent's SUBTREE metrics onto the parent (Windows
    /// Processes tab: an app row shows total impact incl. helpers; Details
    /// stays per-process). Cycle-safe; memoized bottom-up in one pass.
    public static func aggregateUsage(procs: [ProcBasic], usage: [pid_t: LiveUsage])
        -> [pid_t: LiveUsage] {
        var childrenOf: [pid_t: [pid_t]] = [:]
        for p in procs where p.pid != p.ppid {
            childrenOf[p.ppid, default: []].append(p.pid)
        }
        var memo: [pid_t: LiveUsage] = [:]
        memo.reserveCapacity(procs.count)

        func agg(_ pid: pid_t, _ path: inout Set<pid_t>) -> LiveUsage {
            if let hit = memo[pid] { return hit }
            guard path.insert(pid).inserted else {
                return usage[pid] ?? LiveUsage()   // cycle guard: self only
            }
            var acc = usage[pid] ?? LiveUsage()
            for c in childrenOf[pid] ?? [] {
                acc = combine(acc, agg(c, &path))
            }
            path.remove(pid)
            memo[pid] = acc
            return acc
        }

        var path = Set<pid_t>()
        for p in procs where memo[p.pid] == nil { _ = agg(p.pid, &path) }
        return memo
    }
}

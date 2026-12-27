import Foundation

/// One running process, identity + lineage only (metrics come from samplers).
public struct ProcBasic: Identifiable, Hashable, Sendable {
    public let pid: Int32
    public let ppid: Int32
    public let uid: UInt32
    /// Effective uid (kinfo e_ucred.cr_uid) resolved in the same sysctl pass as
    /// uid (p_ruid). The username column keys on this — avoiding a second full
    /// sysctl walk (ProcessSampler.euidByPid) per tick. Falls back to uid when
    /// constructed outside the kernel pass (tests).
    public let euid: uid_t
    public let path: String   // proc_pidpath result; "" for unresolvable (other owners)
    public let name: String
    /// Kernel state was SSTOP at sample time (debugger stop / SIGSTOP) — the
    /// closest public analog to Windows Task Manager's "Suspended" status.
    public let stopped: Bool

    public var id: Int32 { pid }

    public init(pid: Int32, ppid: Int32, uid: UInt32, path: String, name: String,
                stopped: Bool = false, euid: uid_t? = nil) {
        self.pid = pid
        self.ppid = ppid
        self.uid = uid
        self.euid = euid ?? uid   // outside the kernel pass, ruid is the honest stand-in
        self.path = path
        self.name = name
        self.stopped = stopped
    }
}

/// Per-process resource usage for one sampling interval.
/// Windows semantics: cpuPercent is % of ONE full core (multi-core apps can exceed 100 %).
public struct ProcUsage: Hashable, Sendable {
    public var cpuPercent = 0.0
    public var physFootprintBytes: UInt64 = 0
    public var diskReadBytesPerSec = 0.0
    public var diskWriteBytesPerSec = 0.0
    public var netInBytesPerSec = 0.0
    public var netOutBytesPerSec = 0.0

    public init() {}
}

/// Forest node for parent/child process trees (Details tab + expandable Apps rows).
public indirect enum TreeNode<Node>: Sendable where Node: Sendable {
    case leaf(Node)
    case branch(Node, [TreeNode<Node>])

    public var value: Node {
        switch self {
        case .leaf(let n): return n
        case .branch(let n, _): return n
        }
    }

    public var children: [TreeNode<Node>] {
        switch self {
        case .leaf: return []
        case .branch(_, let c): return c
        }
    }
}

/// Build a process forest: roots are processes whose parent is absent from the list
/// (ppid 0, ppid == self, or ppid not in the set). Children sort by name using the
/// same order Windows uses (case-insensitive numeric-aware). Cycles (should not
/// happen, but ppid data from mixed sources is untrusted) are broken linearly —
/// every node appears exactly once, and every node is reachable.
public func buildProcessTree(_ procs: [ProcBasic]) -> [TreeNode<ProcBasic>] {
    let pidSet = Set(procs.map(\.pid))

    var childrenOf: [Int32: [ProcBasic]] = [:]
    for p in procs where p.ppid != p.pid && pidSet.contains(p.ppid) {
        childrenOf[p.ppid, default: []].append(p)
    }
    for key in childrenOf.keys {
        childrenOf[key]?.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    var seen = Set<Int32>()

    func node(_ p: ProcBasic) -> TreeNode<ProcBasic> {
        seen.insert(p.pid)
        let kids = (childrenOf[p.pid] ?? []).filter { !seen.contains($0.pid) }.map(node)
        return kids.isEmpty ? .leaf(p) : .branch(p, kids)
    }

    let byName: (ProcBasic, ProcBasic) -> Bool = {
        $0.name.localizedStandardCompare($1.name) == .orderedAscending
    }

    let roots = procs
        .filter { $0.ppid == 0 || $0.ppid == $0.pid || !pidSet.contains($0.ppid) }
        .sorted(by: byName)
    var result = roots.map(node)

    // Anything unreached (pure cycle) becomes an extra root, deterministically.
    // Re-check `seen` as we go: node() may have pulled later leftovers into an
    // earlier subtree, and appending them again would duplicate nodes.
    let leftovers = procs.filter { !seen.contains($0.pid) }.sorted(by: byName)
    for p in leftovers where !seen.contains(p.pid) {
        result.append(node(p))
    }
    return result
}

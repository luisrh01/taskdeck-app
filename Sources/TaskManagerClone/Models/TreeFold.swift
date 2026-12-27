import Foundation

/// Pure Windows-Task-Manager tree folding, free of SwiftUI and Engine state.
///
/// Semantics: a row is visible iff EVERY ancestor up to its listed root is in
/// `expanded`; collapsing a middle level hides that subtree but never siblings.
/// Output is pre-order DFS (parent, its expanded subtree, then next sibling)
/// with each row's tree depth so callers can indent per level.
enum TreeFold {
    /// One visible node plus its depth below the root it was reached from.
    struct Placed<Node> {
        let node: Node
        let depth: Int
    }

    /// - Parameters:
    ///   - roots: already-sorted top-level nodes of one section.
    ///   - pidOf: extracts a node's process id (identity for the expand set).
    ///   - childrenOf: node's direct children in display order ([] for leaves).
    ///   - expanded: pids whose disclosure triangle is open.
    /// Cycle-safe: each pid is emitted at most once (first visit wins), so
    /// corrupt ppid loops terminate instead of spinning.
    static func visibleOrder<Node>(roots: [Node],
                                   pidOf: (Node) -> pid_t,
                                   childrenOf: (pid_t) -> [Node],
                                   expanded: Set<pid_t>) -> [Placed<Node>] {
        var out: [Placed<Node>] = []
        var seen: Set<pid_t> = []
        // Iterative DFS: children pushed reversed so the first child pops first.
        var stack: [(node: Node, depth: Int)] = roots.reversed().map { ($0, 0) }
        while let (node, depth) = stack.popLast() {
            let pid = pidOf(node)
            guard seen.insert(pid).inserted else { continue }
            out.append(Placed(node: node, depth: depth))
            guard expanded.contains(pid) else { continue }   // collapsed: subtree stays hidden
            for child in childrenOf(pid).reversed() {
                stack.append((child, depth + 1))
            }
        }
        return out
    }
}

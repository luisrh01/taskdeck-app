import Testing
import Foundation
@testable import TaskDeck

// TreeFold is pure and nonisolated; fixtures are raw pid trees so the tests
// exercise the algorithm without Engine, SwiftUI, or ProcBasic.

/// pid-keyed children map as the traversal's childrenOf closure.
private func kids(_ map: [pid_t: [pid_t]]) -> (pid_t) -> [pid_t] {
    { map[$0] ?? [] }
}

/// Flat pid view of a visibleOrder result (order + identity).
private func pids(_ placed: [TreeFold.Placed<pid_t>]) -> [pid_t] {
    placed.map(\.node)
}

/// Depth view of a visibleOrder result (indent source).
private func depths(_ placed: [TreeFold.Placed<pid_t>]) -> [Int] {
    placed.map(\.depth)
}

@Suite("TreeFold.visibleOrder")
struct TreeFoldTests {
    @Test("child hidden until parent expanded")
    func childHiddenUntilParentExpanded() {
        let map: [pid_t: [pid_t]] = [10: [11, 12]]
        let collapsed = TreeFold.visibleOrder(roots: [10], pidOf: { $0 },
                                              childrenOf: kids(map), expanded: [])
        #expect(pids(collapsed) == [10])
        let opened = TreeFold.visibleOrder(roots: [10], pidOf: { $0 },
                                           childrenOf: kids(map), expanded: [10])
        #expect(pids(opened) == [10, 11, 12])
        #expect(depths(opened) == [0, 1, 1])
    }

    @Test("grandchild visible only when BOTH ancestors expanded")
    func grandchildNeedsBothAncestors() {
        let map: [pid_t: [pid_t]] = [1: [2], 2: [3]]
        // Parent collapsed: child and grandchild both hidden.
        #expect(pids(TreeFold.visibleOrder(roots: [1], pidOf: { $0 },
                                           childrenOf: kids(map), expanded: [])) == [1])
        // Middle pid expanded but its parent is not: subtree unreachable.
        #expect(pids(TreeFold.visibleOrder(roots: [1], pidOf: { $0 },
                                           childrenOf: kids(map), expanded: [2])) == [1])
        // Only the direct parent open: child shows, grandchild stays hidden.
        #expect(pids(TreeFold.visibleOrder(roots: [1], pidOf: { $0 },
                                           childrenOf: kids(map), expanded: [1])) == [1, 2])
        // Both open: full chain with per-level depth.
        let all = TreeFold.visibleOrder(roots: [1], pidOf: { $0 },
                                        childrenOf: kids(map), expanded: [1, 2])
        #expect(pids(all) == [1, 2, 3])
        #expect(depths(all) == [0, 1, 2])
    }

    @Test("collapsing middle level hides grandchildren but not siblings")
    func collapseMiddleKeepsSiblings() {
        // 1 → {2 → {4}, 3}; 5 is an independent root.
        let map: [pid_t: [pid_t]] = [1: [2, 3], 2: [4]]
        let opened = TreeFold.visibleOrder(roots: [1, 5], pidOf: { $0 },
                                           childrenOf: kids(map), expanded: [1, 2])
        // Pre-order DFS: subtree sits between parent and next sibling.
        #expect(pids(opened) == [1, 2, 4, 3, 5])
        #expect(depths(opened) == [0, 1, 2, 1, 0])
        // Collapse 2 only: grandchild 4 gone; sibling 3 (and its depth) intact.
        let collapsed = TreeFold.visibleOrder(roots: [1, 5], pidOf: { $0 },
                                              childrenOf: kids(map), expanded: [1])
        #expect(pids(collapsed) == [1, 2, 3, 5])
        #expect(depths(collapsed) == [0, 1, 1, 0])
    }

    @Test("cycle in children data terminates; each pid emitted once")
    func cycleSafe() {
        // 20 → 21 → 20 loop, plus a legitimate sibling of each.
        let map: [pid_t: [pid_t]] = [20: [21, 22], 21: [20, 23]]
        let out = TreeFold.visibleOrder(roots: [20], pidOf: { $0 },
                                        childrenOf: kids(map), expanded: [20, 21])
        #expect(Set(pids(out)).count == out.count)          // no duplicates
        #expect(Set(pids(out)) == [20, 21, 22, 23])         // everything reachable shown once
        // Self-parenting root cannot spin either.
        let selfLoop = TreeFold.visibleOrder(roots: [7], pidOf: { $0 },
                                             childrenOf: kids([7: [7]]), expanded: [7])
        #expect(pids(selfLoop) == [7])
    }
}

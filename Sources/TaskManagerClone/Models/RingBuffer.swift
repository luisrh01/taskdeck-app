import Foundation

/// Fixed-capacity FIFO for time-series graphs (Windows parity: 60 samples at 1 s).
/// Backed by a plain array with front-eviction: at n ≤ 60 the O(n) shift is
/// irrelevant, and value semantics stay trivially correct/Sendable.
public struct RingBuffer<Element: Sendable>: Sendable {
    public let capacity: Int
    private var items: [Element] = []

    public init(capacity: Int) {
        precondition(capacity > 0)
        self.capacity = capacity
    }

    public var count: Int { items.count }
    public var isEmpty: Bool { items.isEmpty }
    public var isFull: Bool { items.count == capacity }

    /// Oldest → newest.
    public var elements: [Element] { items }

    public var latest: Element? { items.last }

    public mutating func append(_ element: Element) {
        items.append(element)
        if items.count > capacity {
            items.removeFirst(items.count - capacity)
        }
    }

    public mutating func clear() { items.removeAll(keepingCapacity: true) }
}

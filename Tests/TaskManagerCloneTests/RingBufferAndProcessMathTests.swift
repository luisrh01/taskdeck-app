import Testing
import Foundation
@testable import TaskDeck

/// RingBuffer FIFO semantics for the 60-sample Performance graphs.

@Suite("RingBuffer")
struct RingBufferTests {
    @Test("fills to capacity oldest→newest, latest tracks newest end")
    func fill() {
        var r = RingBuffer<Int>(capacity: 3)
        #expect(r.isEmpty && !r.isFull && r.latest == nil)
        r.append(1); r.append(2)
        #expect(r.elements == [1, 2] && r.latest == 2 && r.count == 2 && !r.isFull)
        r.append(3)
        #expect(r.isFull && r.elements == [1, 2, 3])
    }

    @Test("overflow evicts oldest first (FIFO), never exceeds capacity")
    func eviction() {
        var r = RingBuffer<Int>(capacity: 3)
        for i in 1...7 { r.append(i) }              // 7 pushes into cap-3
        #expect(r.count == 3 && r.elements == [5, 6, 7] && r.latest == 7)
        r.append(8)                                 // batch overshoot stays exact too
        #expect(r.elements == [6, 7, 8])
    }

    @Test("clear empties while keeping the buffer reusable")
    func clear() {
        var r = RingBuffer<String>(capacity: 60)
        r.append("cpu")
        r.clear()
        #expect(r.isEmpty && r.latest == nil)
        r.append("mem")
        #expect(r.elements == ["mem"])
    }
}

/// ProcessSampler pure rate math (same file as the Mach-O decoder).

@Suite("ProcessSampler rate math")
struct ProcessMathTests {
    @Test("percentOfOneCore: 100 % == one full core over the interval")
    func percent() {
        #expect(ProcessSampler.percentOfOneCore(cpuDeltaMS: 500, intervalMS: 1_000) == 50)
        #expect(ProcessSampler.percentOfOneCore(cpuDeltaMS: 1_000, intervalMS: 1_000) == 100)
        // Multi-core apps legitimately exceed 100 % (Windows per-process rule):
        let cores = ProcessSampler.coreCount()
        #expect(ProcessSampler.percentOfOneCore(cpuDeltaMS: 2_000, intervalMS: 1_000)
                == min(200.0, Double(cores) * 100))
    }

    @Test("percentOfOneCore: cap is cores×100; zero/negative interval and delta → 0")
    func percentGuards() {
        let cap = Double(ProcessSampler.coreCount()) * 100
        #expect(ProcessSampler.percentOfOneCore(cpuDeltaMS: 1_000_000, intervalMS: 1_000) == cap)
        #expect(ProcessSampler.percentOfOneCore(cpuDeltaMS: 100, intervalMS: 0) == 0)
        #expect(ProcessSampler.percentOfOneCore(cpuDeltaMS: 100, intervalMS: -5) == 0)
        #expect(ProcessSampler.percentOfOneCore(cpuDeltaMS: -1, intervalMS: 1_000) == 0)
        #expect(ProcessSampler.coreCount() >= 1)
    }

    @Test("ratePerSec: normal math, counter-reset clamp, zero-interval guard")
    func rate() {
        #expect(ProcessSampler.ratePerSec(prev: 0, cur: 1_000, intervalMS: 1_000) == 1_000)
        #expect(ProcessSampler.ratePerSec(prev: 500, cur: 1_500, intervalMS: 500) == 2_000)
        #expect(ProcessSampler.ratePerSec(prev: 10, cur: 5, intervalMS: 1_000) == 0)   // reset
        #expect(ProcessSampler.ratePerSec(prev: 7, cur: 7, intervalMS: 1_000) == 0)    // idle
        #expect(ProcessSampler.ratePerSec(prev: 0, cur: 99, intervalMS: 0) == 0)       // zero Δt
        #expect(ProcessSampler.ratePerSec(prev: 0, cur: 99, intervalMS: -1) == 0)
    }
}

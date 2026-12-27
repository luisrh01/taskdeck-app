import Foundation

// MARK: - Shared subprocess runner (replaces the hand-rolled Process loops)

/// ONE deadline-enforcing subprocess runner for every CLI bridge in the app
/// (top, nettop, ioreg, launchctl, …). Replaces the hand-rolled Process +
/// `availableData` loops whose documented flaws were (PLAN-SHIP P1):
///   1. unenforced deadlines — `availableData` blocks forever on a stalled
///      child, so the between-read deadline check is never reached;
///   2. SIGTERM only — a child ignoring terminate() kept running forever;
///   3. stdout-only pipes — a chatty stderr child fills the pipe buffer and
///      blocks in write() while we block in read(): deadlock.
///
/// Guarantees of this runner:
///   • stdout AND stderr go to pipes drained concurrently on detached
///     cooperative threads; blocking waits never run on the caller's thread,
///     and neither pipe can starve the other (no deadlock via full buffers).
///   • a real deadline: a DispatchSourceTimer watchdog fires at `timeout` →
///     terminate() (SIGTERM) → 1 s grace → kill(pid, SIGKILL). Killing the
///     child closes its pipe fds ⇒ EOF ⇒ the drains finish.
///   • run() itself returns no later than timeout + 1 s grace + 2 s drain
///     grace even if a grandchild inherited the pipe write ends and holds
///     them open: the completion race falls back to whatever data was
///     collected so far (with terminationStatus −1 when the exit status is
///     not in yet). In that pathological case the detached drain tasks may
///     linger until the last writer dies — documented and accepted, none of
///     our call sites (top/nettop/ioreg/launchctl) daemonizes.
///   • nil ONLY on spawn failure; otherwise (combinedData, terminationStatus).
///     stderr is MERGED into the returned Data after stdout (documented
///     choice; every parser here skips unparsable lines).
///   • the parent's copies of both pipe write ends are closed immediately
///     after spawn, so EOF depends solely on the child side.
public struct Subprocess: Sendable {

    /// Runs `path args…` with merged stdout+stderr and a hard stop at
    /// `timeout`. Async; all blocking waits (pipe reads, waitUntilExit)
    /// happen on Task.detached cooperative threads, never on the caller.
    public static func run(path: String, args: [String],
                           timeout: TimeInterval) async -> (Data, Int32)? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = args
        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe
        do { try process.run() } catch { return nil }   // the only nil path
        let pid = process.processIdentifier

        // Process and FileHandle are Sendable in the macOS 27 SDK; these are
        // plain lets shared with the detached drain/exit tasks.
        let proc = process
        let outFH = outPipe.fileHandleForReading
        let errFH = errPipe.fileHandleForReading

        // Our copies of the write ends must not keep the pipes open.
        try? outPipe.fileHandleForWriting.close()
        try? errPipe.fileHandleForWriting.close()

        let box = RunBox()

        // Watchdog on its own serial queue (fires regardless of how many
        // cooperative threads are parked in drains): SIGTERM → 1 s grace →
        // SIGKILL. isRunning guards both steps so a just-exited child (or an
        // already-reaped one, where isRunning flips false) is never signalled.
        let watchdogQueue = DispatchQueue(label: "Subprocess.watchdog.\(pid)")
        let watchdog = DispatchSource.makeTimerSource(queue: watchdogQueue)
        watchdog.schedule(deadline: .now() + max(0.1, timeout))
        watchdog.setEventHandler {
            guard proc.isRunning else { return }
            proc.terminate()
            watchdogQueue.asyncAfter(deadline: .now() + 1) {   // grace period
                if proc.isRunning { kill(pid, SIGKILL) }
            }
        }
        watchdog.resume()

        // Chunk-drain loops until EOF; data lands in the shared box so it is
        // readable at any moment (including on the hard-cap fallback path).
        let outDrain = Task.detached(priority: .userInitiated) {
            while true {
                let chunk = outFH.availableData
                if chunk.isEmpty { break }        // EOF — child closed the pipe
                box.append(.out, chunk)
            }
            box.markEOF(.out)
        }
        let errDrain = Task.detached(priority: .userInitiated) {
            while true {
                let chunk = errFH.availableData
                if chunk.isEmpty { break }
                box.append(.err, chunk)
            }
            box.markEOF(.err)
        }
        let exitTask = Task.detached(priority: .userInitiated) {
            proc.waitUntilExit()                  // watchdog bounds this
            box.setStatus(proc.terminationStatus) // only after waitUntilExit
        }

        // Completion race: box-poller (cheap cancellable sleeps — the detached
        // tasks above ignore cancellation, so we NEVER await them unbounded)
        // versus the hard cap timeout + 1 s grace + 2 s drain grace. Both
        // group children are cancellation-responsive sleeps ⇒ run() always
        // returns on time and the group deinit never hangs.
        let hardCap = max(0.1, timeout) + 1 + 2
        enum Outcome: Sendable { case done, cap }
        let outcome = await withTaskGroup(of: Outcome.self) { group -> Outcome in
            group.addTask {
                while !Task.isCancelled {
                    if box.isComplete { return .done }
                    try? await Task.sleep(for: .milliseconds(20))
                }
                return .cap
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(hardCap))
                return .cap
            }
            let first = await group.next() ?? .cap
            group.cancelAll()
            return first
        }
        watchdog.cancel()

        if outcome == .done {
            // Everything already finished (flags set ⇒ task bodies are at
            // their last instruction); joining here cannot block.
            _ = await outDrain.value
            _ = await errDrain.value
            _ = await exitTask.value
        }
        let snap = box.snapshot()
        return (snap.data, snap.status ?? -1)     // −1 only on the cap path
    }

    /// Synchronous bridge for the existing off-main call sites (TopBridge,
    /// NetworkSampler.runNettop, GPUSampler's ioreg fallback, ServiceType-
    /// Sampler's launchctl helper) whose signatures stay sync for Engine and
    /// tools/live-check. Blocks the CALLING thread for at most timeout +
    /// grace — the same contract the runners it replaces had (they were all
    /// documented "call off the main actor"). The dispatch precondition is
    /// the enforcement of that never-block-the-main-thread rule.
    public static func runSync(path: String, args: [String],
                               timeout: TimeInterval) -> (Data, Int32)? {
        dispatchPrecondition(condition: .notOnQueue(.main))
        let sem = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var result: (Data, Int32)? = nil
        Task.detached(priority: .userInitiated) {
            result = await Subprocess.run(path: path, args: args, timeout: timeout)
            sem.signal()
        }
        sem.wait()
        return result
    }
}

// MARK: - Shared collector for one run

private enum DrainStream { case out, err }

/// Lock-protected accumulator: drains append from their detached threads,
/// the run() flow snapshots from its async context. @unchecked Sendable via
/// the NSLock (Swift 6 strict-concurrency-safe pattern).
private final class RunBox: @unchecked Sendable {
    private let lock = NSLock()
    private var outData = Data()
    private var errData = Data()
    private var outEOF = false
    private var errEOF = false
    private var exitStatus: Int32?

    func append(_ stream: DrainStream, _ data: Data) {
        lock.lock(); defer { lock.unlock() }
        if stream == .out { outData.append(data) } else { errData.append(data) }
    }
    func markEOF(_ stream: DrainStream) {
        lock.lock(); defer { lock.unlock() }
        if stream == .out { outEOF = true } else { errEOF = true }
    }
    func setStatus(_ status: Int32) {
        lock.lock(); defer { lock.unlock() }
        exitStatus = status
    }
    var isComplete: Bool {
        lock.lock(); defer { lock.unlock() }
        return outEOF && errEOF && exitStatus != nil
    }
    func snapshot() -> (data: Data, status: Int32?) {
        lock.lock(); defer { lock.unlock() }
        var combined = outData            // documented order: stdout, then stderr
        combined.append(errData)
        return (combined, exitStatus)
    }
}

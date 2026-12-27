import Foundation
import Darwin

// MARK: - Mechanism choice (documented, verified live 2026-12-09)
//
// Two candidate sources for the Windows-parity Users page session list:
//   1. `who` subprocess — text output, e.g.:
//        luis             console      Nov 26 08:52
//        luis             ttys000      Nov 29 00:05
//      Problems: locale-dependent time text WITHOUT year (must guess year from
//      "future date => last year" heuristics), column padding, and no pid.
//   2. utmpx via Darwin (setutxent/getutxent/endutxent) — verified on this host
//      to return EXACTLY the same three entries as `who`:
//        USER_PROCESS user='luis' line='console' pid=428   tv=1795697572 (Nov 26 08:52)
//        USER_PROCESS user='luis' line='ttys000' pid=21394 tv=1795925145 (Nov 29 00:05)
//        USER_PROCESS user='luis' line='ttys002' pid=79173 tv=1796403559 (Dec  4 12:59)
//      utmpx gives a machine-readable timeval (Date for free), pid, and needs no
//      subprocess or entitlements from a non-sandboxed app (/var/run/utmpx is
//      world-readable: -rw-r--r-- root daemon).
// CHOICE: utmpx primary. No parenthetical state exists in macOS `who` output
// (Linux-style "(console)" markers are absent), so session kind is derived from
// the terminal line: 'console' = GUI/Fast-user-switching console session,
// ttysNNN = local tty, ssh-style remote logins also appear as ttys entries.

/// One logged-in user session (Windows Users-page row parity).
public struct UserSession: Sendable {
    public var uid: UInt32
    public var username: String
    /// True for the physical/GUI console session (utmpx line == "console").
    public var consoleSession: Bool
    /// Login time from the utmpx timeval (ut_tv.tv_sec). nil if unparseable.
    public var loginTime: Date?
    /// "Active" | "Disconnected".
    /// Documented deviation: macOS utmpx carries no disconnect state and `who`
    /// shows no parenthetical marker, so the console session maps to "Active"
    /// and other (tty/ssh) sessions to "Disconnected" — the honest closest
    /// mapping, never fabricated idle data.
    public var state: String

    public init(uid: UInt32, username: String, consoleSession: Bool,
                loginTime: Date?, state: String) {
        self.uid = uid
        self.username = username
        self.consoleSession = consoleSession
        self.loginTime = loginTime
        self.state = state
    }
}

public enum UsersSampler {
    // MARK: - Pure helpers (unit-testable, no I/O)

    /// Sum per-process CPU% and memory bytes by uid.
    /// Caller feeds raw per-process rows (e.g. from ProcessSampler); this stays
    /// pure so it can be tested without any system state.
    public static func perUIDUsage(
        rows: [(uid: UInt32, cpuPercent: Double, memBytes: UInt64)]
    ) -> [UInt64: (cpu: Double, memBytes: UInt64)] {
        var out: [UInt64: (cpu: Double, memBytes: UInt64)] = [:]
        for row in rows {
            let key = UInt64(row.uid)
            if var acc = out[key] {
                acc.cpu += row.cpuPercent
                acc.memBytes &+= row.memBytes
                out[key] = acc
            } else {
                out[key] = (cpu: row.cpuPercent, memBytes: row.memBytes)
            }
        }
        return out
    }

    /// Map a utmpx terminal line to (consoleSession, state). Pure.
    public static func classifyLine(_ line: String) -> (consoleSession: Bool, state: String) {
        let isConsole = (line == "console")
        return (isConsole, isConsole ? "Active" : "Disconnected")
    }

    /// Resolve a numeric uid string (if any) — pure; returns nil when empty.
    public static func parseUID(_ text: String) -> UInt32? {
        UInt32(text)
    }

    // MARK: - uid <-> username (routed through ProcessSampler's locked+cached paths)

    /// Username for a uid. Delegates to ProcessSampler.userName — raw getpwuid
    /// here raced the sampler's calls on libc's shared static passwd buffer
    /// (getpwuid/getpwnam return pointers to the SAME storage; concurrent calls
    /// can hand each other torn strings). ProcessSampler serializes + caches.
    public static func usernameForUID(_ uid: UInt32) -> String? {
        ProcessSampler.userName(uid: uid)
    }

    /// Numeric uid for a username. Delegates to ProcessSampler.uidForUserName
    /// (locked + cached getpwnam) for the same buffer-race reason.
    public static func uidForUsername(_ name: String) -> UInt32? {
        ProcessSampler.uidForUserName(name)
    }

    // MARK: - Live read (optionals on failure, sampler style)

    /// Live login sessions from utmpx. An empty array is the honest answer for
    /// "nobody logged in": getutxent cannot distinguish end-of-file from a read
    /// error, so no nil/failure signal exists (documented deviation from the
    /// optional-returning sampler style; every other Sampler's nil means a real
    /// sysctl/mach failure, which is detectable here — this one isn't).
    ///
    /// Note: setutxent/getutxent use process-global state — call from a single
    /// sampling thread (coordinator's timer), not concurrently.
    public static func sessions() -> [UserSession] {
        setutxent()
        defer { endutxent() }

        var result: [UserSession] = []
        var seenKeys: Set<String> = []

        while let ptr = getutxent() {
            // Copy INSIDE the loop: the returned pointer is reused per call.
            let entry = ptr.pointee

            // USER_PROCESS == 7 (utmpx.h); skip BOOT_TIME/RUN_LVL/etc.
            guard entry.ut_type == 7 else { continue }

            let username = cString(entry.ut_user)
            guard !username.isEmpty else { continue }

            let line = cString(entry.ut_line)
            // Dedupe identical (user, line) records; utmpx can hold stale dupes.
            let key = "\(username)|\(line)"
            guard seenKeys.insert(key).inserted else { continue }

            let uid = uidForUsername(username) ?? 0
            let loginTime = entry.ut_tv.tv_sec > 0 ? Date(timeIntervalSince1970: TimeInterval(entry.ut_tv.tv_sec)) : nil
            let cls = classifyLine(line)

            result.append(UserSession(
                uid: uid,
                username: username,
                consoleSession: cls.consoleSession,
                loginTime: loginTime,
                state: cls.state
            ))
        }

        return result
    }

    // MARK: - Internal

    /// NUL-terminated C fixed-size char array -> Swift String. Pure of I/O.
    private static func cString<T>(_ array: T) -> String {
        withUnsafeBytes(of: array) { raw in
            var bytes = Array(raw)
            if let zero = bytes.firstIndex(of: 0) { bytes = Array(bytes[..<zero]) }
            return String(decoding: bytes, as: UTF8.self)
        }
    }
}
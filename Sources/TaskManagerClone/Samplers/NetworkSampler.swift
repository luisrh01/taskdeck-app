import Foundation
import Darwin
import SystemConfiguration
import CoreWLAN

/// Cumulative per-interface byte counters (AF_LINK if_data).
public struct InterfaceCounter: Sendable {
    public var name: String          // BSD name, e.g. "en0"
    public var inBytes: UInt64
    public var outBytes: UInt64
    public init(name: String, inBytes: UInt64, outBytes: UInt64) {
        self.name = name; self.inBytes = inBytes; self.outBytes = outBytes
    }
}

/// Windows Ethernet-page fields for one adapter at one point in time.
public struct NetInterfaceSample: Sendable {
    public var displayName: String
    public var sendBytesPerSec: Double
    public var receiveBytesPerSec: Double
    public var ipv4: String?
    public var ipv6: String?
    /// ALL addresses (multi-homed adapters; Windows shows every assigned IP).
    public var ipv4s: [String] = []
    public var ipv6s: [String] = []
    /// Negotiated link speed (Mbps) when the system reports IOLinkSpeed
    /// (wired Ethernet; Wi-Fi has no public API → nil, never guessed).
    public var linkSpeedMbps: Double? = nil
    public var linkUp: Bool
    public init(displayName: String, sendBytesPerSec: Double, receiveBytesPerSec: Double,
                ipv4: String?, ipv6: String?, linkUp: Bool) {
        self.displayName = displayName
        self.sendBytesPerSec = sendBytesPerSec
        self.receiveBytesPerSec = receiveBytesPerSec
        self.ipv4 = ipv4; self.ipv6 = ipv6; self.linkUp = linkUp
    }
}

/// Per-process cumulative network I/O as reported by /usr/bin/nettop.
public struct ProcNetIO: Sendable {
    public var pid: Int32
    public var name: String
    public var inBytes: Int64
    public var outBytes: Int64
    public init(pid: Int32, name: String, inBytes: Int64, outBytes: Int64) {
        self.pid = pid; self.name = name; self.inBytes = inBytes; self.outBytes = outBytes
    }
}

public enum NetworkSampler {
    // MARK: - Interface counters (getifaddrs)

    /// All AF_LINK interfaces with byte counters. Includes lo0/utun/ap1 —
    /// the UI layer filters (Windows shows physical adapters only).
    public static func interfaceCounters() -> [InterfaceCounter] {
        var out: [InterfaceCounter] = []
        var ifap: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifap) == 0 else { return [] }
        defer { freeifaddrs(ifap) }
        var ptr = ifap
        while let cur = ptr {
            let ifa = cur.pointee
            if let addr = ifa.ifa_addr, addr.pointee.sa_family == UInt8(AF_LINK),
               let data = ifa.ifa_data {
                let d = data.assumingMemoryBound(to: if_data.self).pointee
                out.append(InterfaceCounter(name: String(cString: ifa.ifa_name),
                                            inBytes: UInt64(d.ifi_ibytes),
                                            outBytes: UInt64(d.ifi_obytes)))
            }
            ptr = ifa.ifa_next
        }
        return out
    }

    /// Counter delta → per-second rates; resets clamp to 0 (never negative).
    public static func rates(prev: InterfaceCounter, cur: InterfaceCounter,
                             intervalMS: Double) -> (send: Double, receive: Double) {
        let sec = intervalMS > 0 ? intervalMS / 1000.0 : 1
        let dIn = cur.inBytes >= prev.inBytes ? Double(cur.inBytes - prev.inBytes) : 0
        let dOut = cur.outBytes >= prev.outBytes ? Double(cur.outBytes - prev.outBytes) : 0
        return (dOut / sec, dIn / sec)
    }

    /// IPs + link state + user-facing adapter name (e.g. "Ethernet", "Wi-Fi").
    public static func adapterDetails(name bsdName: String) -> NetInterfaceSample {
        var ipv4: String?
        var ipv6: String?
        var allV4: [String] = []
        var allV6: [String] = []

        var ifap: UnsafeMutablePointer<ifaddrs>?
        if getifaddrs(&ifap) == 0 {
            defer { freeifaddrs(ifap) }
            var ptr = ifap
            while let cur = ptr {
                let ifa = cur.pointee
                if let addr = ifa.ifa_addr, String(cString: ifa.ifa_name) == bsdName {
                    switch Int32(addr.pointee.sa_family) {
                    case AF_INET:
                        if let v4 = socketAddressIPv4(addr) { allV4.append(v4); ipv4 = ipv4 ?? v4 }
                    case AF_INET6:
                        if let v6 = socketAddressIPv6(addr) { allV6.append(v6); ipv6 = ipv6 ?? v6 }
                    default: break
                    }
                }
                ptr = ifa.ifa_next
            }
        }

        // Media state: SC Link dict first (truth), IFF_UP ioctl fallback.
        let link = NetworkSampler.linkState(ifName: bsdName)

        var sample = NetInterfaceSample(displayName: displayAdapterName(bsdName: bsdName),
                                  sendBytesPerSec: 0, receiveBytesPerSec: 0,
                                  ipv4: ipv4, ipv6: ipv6,
                                  linkUp: link.active ?? interfaceIsUp(bsdName))
        sample.ipv4s = allV4
        sample.ipv6s = allV6
        return sample
    }

    /// Negotiated link speed Mbps (Windows parity): Ethernet via the SC Link
    /// dict; Wi-Fi via CoreWLAN transmitRate (the negotiated PHY rate — verified
    /// live 2026-12-11, works unprivileged with no location prompt). nil → dash.
    public static func linkSpeedMbps(ifName: String) -> Double? {
        if let s = linkState(ifName: ifName).speedMbps, s > 0 { return s }
        guard let iface = CWWiFiClient.shared().interface(withName: ifName) else { return nil }
        let rate = iface.transmitRate()
        return rate > 0 ? rate : nil
    }

    /// SIOCGIFFLAGS ioctl fallback (struct if_data carries no flags field).
    /// The exact 0xC0206911 was live-verified by compiling the C macro with cc;
    /// struct ifreq: char ifr_name[16], union at offset 16 → ifr_flags Int16.
    /// Media/link state from State:/Network/Interface/<ifName>/Link — the same
    /// SystemConfiguration dict that carries IOLinkSpeed. Live-verified
    /// 2026-12-09 (this host): en0 → [Active: 1, Expensive: 1]; en1…en6,
    /// bridge0 → [Active: 0]. IFF_UP lies for dormant Thunderbolt/USB ports
    /// (they are administratively UP while unplugged) — Active is the truth.
    public static func linkState(ifName: String) -> (active: Bool?, speedMbps: Double?) {
        guard let store = SCDynamicStoreCreate(nil, "TaskManagerClone.Link" as CFString, nil, nil),
              let v = SCDynamicStoreCopyValue(store, "State:/Network/Interface/\(ifName)/Link" as CFString),
              let dict = v as? [String: Any]
        else { return (nil, nil) }
        let active = (dict["Active"] as? NSNumber).map { $0.boolValue }
        var speed: Double? = nil
        if let bytesPerSec = (dict["IOLinkSpeed"] as? NSNumber)?.doubleValue, bytesPerSec > 0 {
            speed = bytesPerSec * 8.0 / 1_000_000.0
        }
        return (active, speed)
    }

    /// SIOCGIFFLAGS via ioctl: only a FALLBACK when the SC Link dict is absent
    /// (IFF_UP alone over-reports — dormant ports are administratively UP).
    private static func interfaceIsUp(_ name: String) -> Bool {
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var ifr = ifreq()
        name.withCString { cstr in
            withUnsafeMutableBytes(of: &ifr.ifr_name) { dst in
                let n = min(Int(strlen(cstr)), dst.count)
                _ = memcpy(dst.baseAddress!, cstr, n)
            }
        }
        let ok = withUnsafeMutablePointer(to: &ifr) { ptr in
            ioctl(fd, UInt(0xC020_6911), ptr) == 0   // live-verified via cc+printf of SIOCGIFFLAGS
        }
        guard ok else { return false }
        let flags = withUnsafeBytes(of: ifr) { raw in
            raw.load(fromByteOffset: 16, as: Int16.self)
        }
        return (Int32(flags) & IFF_UP) != 0
    }

    /// User-facing name via SystemConfiguration ("Wi-Fi"/"Ethernet"), BSD name fallback.
    public static func displayAdapterName(bsdName: String) -> String {
        guard let list = SCNetworkInterfaceCopyAll() as? [SCNetworkInterface] else { return bsdName }
        for iface in list {
            guard let bsd = SCNetworkInterfaceGetBSDName(iface) as String?, bsd == bsdName else { continue }
            if let display = SCNetworkInterfaceGetLocalizedDisplayName(iface) as String? {
                return display
            }
        }
        return bsdName
    }

    // MARK: - DNS servers + link speed (SCDynamicStore)

    /// DNS server IPs, Windows "DNS servers" parity.
    /// Live-verified 2026-12-09: State:/Network/Global/DNS exposes a
    /// "ServerAddresses" string array (e.g. ["100.100.100.100", "fd7a:115c:a1e0::53"]);
    /// some configurations use the older "Server" key — both are read.
    /// Falls back to per-service State:/Network/Service/*/DNS entries when the
    /// global record is empty (best effort; [] when nothing is configured).
    public static func dnsServers() -> [String] {
        guard let store = SCDynamicStoreCreate(nil, "TaskManagerClone.DNS" as CFString, nil, nil) else { return [] }
        func servers(in dict: [String: Any]) -> [String] {
            (dict["ServerAddresses"] as? [String]) ?? (dict["Server"] as? [String]) ?? []
        }
        let globalDict = (SCDynamicStoreCopyValue(store, "State:/Network/Global/DNS" as CFString) as? [String: Any]) ?? [:]
        let global = servers(in: globalDict)
        if !global.isEmpty { return global }
        // Per-service fallback: enumerate service keys, read each */DNS record.
        var out: [String] = []
        if let kl = SCDynamicStoreCopyKeyList(store, "State:/Network/Service/*" as CFString),
           let keys = (kl as NSArray) as? [String] {
            for key in keys where key.hasSuffix("/DNS") {
                guard let v = SCDynamicStoreCopyValue(store, key as CFString) else { continue }
                for s in servers(in: (v as? [String: Any]) ?? [:]) where !out.contains(s) {
                    out.append(s)
                }
            }
        }
        return out
    }

    // MARK: - nettop (per-process network bytes)

    /// Streams `/usr/bin/nettop -P -L 1 -x -J bytes_in,bytes_out` (self-exits
    /// after one pass; live-verified macOS 27: `-l` never self-exits, `-L N`
    /// does). Values are CUMULATIVE bytes per process.
    /// NOTE: `-t` is interface TYPE on macOS — not an interval; do not add it.
    /// Call off the main actor (blocking ~2–5 s). Returns nil on timeout/absence.
    public static func runNettop(timeoutSeconds: Double = 10.0) -> String? {
        #if APP_STORE_VARIANT
        // App Sandbox kills the nettop spawn (measured 2026-12-26: exit 70) —
        // per-app network does not exist here, and the Engine nil paths render
        // the Net column honestly as em dashes. System-wide TOTALS still come
        // from interfaceCounters() above (getifaddrs AF_LINK ifi_ibytes/
        // ifi_obytes — probe PASS: 5.7 GiB in / 4.1 GiB out), which is the
        // model's total-in/out source and needs no spawn. Never fabricate
        // per-app numbers from those totals.
        return nil
        #else
        // Shared runner (Subprocess): concurrent stdout+stderr drain and a real
        // deadline (SIGTERM → 1 s grace → SIGKILL) — the old loop only checked
        // its deadline between blocking availableData reads. Engine passes 25 s.
        guard let (data, status) = Subprocess.runSync(
            path: "/usr/bin/nettop",
            args: ["-P", "-L", "1", "-x", "-J", "bytes_in,bytes_out"],
            timeout: timeoutSeconds
        ) else {
            FileHandle.standardError.write(Data("nettop spawn failed\n".utf8))
            return nil
        }
        guard data.count > 40 else {
            FileHandle.standardError.write(Data("nettop produced \(data.count) bytes (exit=\(status))\n".utf8))
            return nil
        }
        return String(decoding: data, as: UTF8.self)
        #endif
    }

    /// Parse nettop `-L 1 -P -x -J bytes_in,bytes_out` rows.
    /// Header/blank/unparsable lines are skipped (never crash).
    public static func parseNettop(_ output: String) -> [ProcNetIO] {
        // macOS 27 (live-verified 2026-12-11): `-x -J` emits CSV rows with RAW
        // byte counts and a trailing comma — `mDNSResponder.482,7429824648,
        // 73374993,`. Older nettop released aligned columns with unit suffixes
        // (`name.pid 12.3 KiB 4.5 KiB`); the legacy path stays as a fallback.
        var out: [ProcNetIO] = []
        for lineSlice in output.split(whereSeparator: \.isNewline) {
            let s = lineSlice.trimmingCharacters(in: .whitespaces)
            if s.isEmpty || s.contains("bytes_in") { continue }
            let parts = s.split(separator: ",", omittingEmptySubsequences: false)
            if parts.count >= 3, let (name, pid) = splitNamePID(parts[0]),
               let inB = Int64(parts[1].trimmingCharacters(in: .whitespaces)),
               let outB = Int64(parts[2].trimmingCharacters(in: .whitespaces)) {
                out.append(ProcNetIO(pid: pid, name: name, inBytes: inB, outBytes: outB))
                continue
            }
            if let row = parseLegacyRow(s) { out.append(row) }
        }
        return out
    }

    /// `mDNSResponder.482` → ("mDNSResponder", 482); names may contain dots.
    private static func splitNamePID(_ token: Substring) -> (String, pid_t)? {
        guard let dot = token.lastIndex(of: ".") else { return nil }
        let name = String(token[token.startIndex..<dot])
        let pidText = token[token.index(after: dot)...]
        guard !name.isEmpty, let pid = Int32(pidText) else { return nil }
        return (name, pid)
    }

    private static func parseLegacyRow(_ s: String) -> ProcNetIO? {
        let pattern = #"^(.+?)\.(\d+)\s+([0-9.]+)\s*(B|KiB|MiB|GiB|TiB)\s+([0-9.]+)\s*(B|KiB|MiB|GiB|TiB)\s*$"#
        guard let re = try? NSRegularExpression(pattern: pattern),
              let m = re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)),
              m.numberOfRanges == 7,
              let rName = Range(m.range(at: 1), in: s),
              let rPid = Range(m.range(at: 2), in: s),
              let rInV = Range(m.range(at: 3), in: s),
              let rInU = Range(m.range(at: 4), in: s),
              let rOutV = Range(m.range(at: 5), in: s),
              let rOutU = Range(m.range(at: 6), in: s),
              let pid = Int32(s[rPid]),
              let inV = Double(s[rInV]),
              let outV = Double(s[rOutV]) else { return nil }
        return ProcNetIO(pid: pid, name: String(s[rName]),
                         inBytes: Int64(inV * unitMultiplier(s[rInU])),
                         outBytes: Int64(outV * unitMultiplier(s[rOutU])))
    }

    private static func unitMultiplier(_ u: Substring) -> Double {
        switch u {
        case "B": 1
        case "KiB": 1_024
        case "MiB": 1_048_576
        case "GiB": 1_073_741_824
        case "TiB": 1_099_511_627_776
        default: 1
        }
    }

    /// Per-process net rate from two nettop snapshots (Windows Net column parity).
    public static func procRates(prev: [Int32: ProcNetIO], cur: [ProcNetIO],
                                 intervalMS: Double) -> [Int32: (in_bps: Double, out_bps: Double)] {
        let sec = intervalMS > 0 ? intervalMS / 1000.0 : 1
        var out: [Int32: (Double, Double)] = [:]
        for c in cur {
            guard let p = prev[c.pid] else { continue }
            let dIn = c.inBytes >= p.inBytes ? Double(c.inBytes - p.inBytes) : 0
            let dOut = c.outBytes >= p.outBytes ? Double(c.outBytes - p.outBytes) : 0
            out[c.pid] = (dIn / sec, dOut / sec)
        }
        return out
    }

    // MARK: - sockaddr helpers

    private static func socketAddressIPv4(_ addr: UnsafePointer<sockaddr>) -> String? {
        let sa = addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
        var inAddr = sa.sin_addr
        var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        return inet_ntop(AF_INET, &inAddr, &buf, socklen_t(INET_ADDRSTRLEN))
            .map { String(cString: $0) }
    }

    private static func socketAddressIPv6(_ addr: UnsafePointer<sockaddr>) -> String? {
        let sa6 = addr.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee }
        var inAddr6 = sa6.sin6_addr
        var buf = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        return inet_ntop(AF_INET6, &inAddr6, &buf, socklen_t(INET6_ADDRSTRLEN))
            .map { String(cString: $0) }
    }
}

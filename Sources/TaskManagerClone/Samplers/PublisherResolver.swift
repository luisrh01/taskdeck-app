import Foundation
import Security

/// Resolves a launch-agent executable's real publisher from its code signature.
///
/// Truth source (Startup apps page): the agent's `Program` / first
/// `ProgramArguments` executable, or its enclosing `.app` bundle — verified
/// with Security.framework: `SecStaticCodeCreateWithPath` +
/// `SecCodeCopySigningInformation`. The dict PARSING lives in the pure
/// `publisher(signingInfo:)` below (unit-testable); the blocking Security
/// calls live in `resolve(_:)`, executed off the main actor through
/// `publisher(forPath:)` with a per-path cache.
public enum PublisherResolver {

    /// Windows-publisher string for Apple's own binaries (leaf CN
    /// 'macOS Software Signing' / legacy 'Software Signing', Apple Inc.).
    public static let appleIncPublisher = "Apple Inc."

    /// CodeDirectory adhoc bit. The dict `flags` value is the raw
    /// CodeDirectory flags word: `codesign -dvvv` prints bit 0x2 as "adhoc"
    /// (live-verified macOS 27.2 against ad-hoc, linker-signed and
    /// Developer-ID samples: adhoc=0x2|0x20000, Developer ID=0x10000).
    static let csAdhoc: UInt64 = 0x2

    // MARK: Pure dict parsing (no Security calls — tests feed normalized dicts)

    /// Maps a NORMALIZED signing-info dict to a publisher string, or nil when
    /// the publisher cannot be honestly named (UI renders `WinFormat.dash`).
    ///
    /// Normalized shape produced by `normalize(_:)`:
    ///   • "flags"        → NSNumber, raw CodeDirectory signature flags
    ///   • "certificates" → [String] subject summaries, LEAF FIRST (tests may
    ///                      pass the array directly; production flattens the
    ///                      [SecCertificate] the API returns).
    ///
    /// Mapping (per spec, with cert-chain facts verified live 2026-12-12):
    ///   • flags carry the adhoc bit                 → nil (ad-hoc has no accountable publisher)
    ///   • chain contains 'Developer ID'             → certificate common name (vendor portion)
    ///   • App Store leaf ('Apple Distribution: …')  → vendor portion of that CN
    ///   • Apple platform chain                      → 'Apple Inc.'
    ///   • no certificates key / empty (unsigned) or any other chain → nil, never a guess
    public static func publisher(signingInfo: [String: Any]) -> String? {
        let flags = (signingInfo["flags"] as? NSNumber)?.uint64Value ?? 0
        if flags & csAdhoc != 0 { return nil }

        guard let certs = signingInfo["certificates"] as? [String],
              let leaf = certs.first, !leaf.isEmpty else { return nil }
        let chain = certs.dropFirst()

        if leaf.localizedCaseInsensitiveContains("Developer ID")
            || chain.contains(where: { $0.localizedCaseInsensitiveContains("Developer ID") }) {
            return vendorName(fromCertificateCommonName: leaf)
        }
        // Mac App Store chain: the vendor lives in the leaf CN; the rest of
        // the chain is Apple WWDRC — NOT the platform-signing authority.
        if leaf.hasPrefix("Apple Distribution: ")
            || leaf.hasPrefix("3rd Party Mac Developer Application: ") {
            return vendorName(fromCertificateCommonName: leaf)
        }
        // Apple platform binaries. The Developer ID chain also ends at
        // 'Apple Root CA', so match the platform INTERMEDIATES, not the root.
        if chain.contains(where: { $0.localizedCaseInsensitiveContains("Apple Code Signing Certification Authority") })
            || certs.contains(where: {
                $0.localizedCaseInsensitiveContains("macOS Software Signing")
                    || $0.localizedCaseInsensitiveContains("Apple Software Signing") }) {
            return appleIncPublisher
        }
        return nil
    }

    /// Certificate common name → publisher string. Strips the boilerplate
    /// prefix and the trailing '(TEAMID)' from e.g.
    /// 'Developer ID Application: Kodeon Software (299YSU96J7)'; falls back to
    /// the raw CN when stripping would leave nothing.
    static func vendorName(fromCertificateCommonName cn: String) -> String {
        var s = cn
        for prefix in ["Developer ID Application: ", "Developer ID Installer: ",
                       "Apple Distribution: ", "3rd Party Mac Developer Application: "]
        where s.hasPrefix(prefix) {
            s.removeFirst(prefix.count)
            break
        }
        if let open = s.lastIndex(of: "("), open != s.startIndex, s.hasSuffix(")") {
            let trimmed = String(s[s.startIndex..<open]).trimmingCharacters(in: .whitespaces)
            if !trimmed.isEmpty { s = trimmed }
        }
        return s.isEmpty ? cn : s
    }

    // MARK: Cached resolver (blocking Security calls, never on the main actor)

    /// Per-path cache of resolved publishers (nil = resolved-but-undisplayable;
    /// cached too, so unreadable binaries are not re-hashed on every reload).
    /// Swift 6 static-mutable rule: nonisolated(unsafe) + NSLock (project
    /// convention, same as ProcessSampler's architecture cache).
    nonisolated(unsafe) private static var cache: [String: String?] = [:]
    private static let cacheLock = NSLock()

    /// Cached, async, off-main publisher lookup for one executable or .app path.
    public static func publisher(forPath path: String) async -> String? {
        if let hit = cachedLookup(path) { return hit }   // present (even if nil) → resolved
        let value = await Task.detached(priority: .utility) { resolve(path) }.value
        cachedStore(value, for: path)
        return value
    }

    // Swift 6 bans NSLock.lock() from async contexts — the locked sections
    // live in these sync helpers instead.

    /// Outer nil = cache miss; inner Optional = cached answer (nil = undisplayable).
    private static func cachedLookup(_ path: String) -> String?? {
        cacheLock.lock(); defer { cacheLock.unlock() }
        return cache[path]
    }

    private static func cachedStore(_ value: String?, for path: String) {
        cacheLock.lock(); defer { cacheLock.unlock() }
        cache[path] = value
    }

    /// Blocking resolution: SecStaticCode hashing reads the whole binary.
    /// Call only off the main actor (via `publisher(forPath:)`). Internal so
    /// tests can pin real chains without spawning the app.
    static func resolve(_ path: String) -> String? {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(URL(fileURLWithPath: path) as CFURL,
                                          SecCSFlags(), &code) == errSecSuccess,
              let code else { return nil }
        // kSecCSDefaultFlags returns NO chain on macOS 27.2 (live-verified:
        // only cdhashes/flags/identifier). The 'certificates' + 'teamid' keys
        // appear only with kSecCSSigningInformation (0x2).
        var infoRef: CFDictionary?
        guard SecCodeCopySigningInformation(code,
                                            SecCSFlags(rawValue: kSecCSSigningInformation),
                                            &infoRef) == errSecSuccess,
              let raw = infoRef as? [String: Any] else { return nil }
        return publisher(signingInfo: normalize(raw))
    }

    /// Flattens the API dict for the pure mapper: [SecCertificate] (documented
    /// element type of "certificates") → subject-summary strings, leaf first.
    static func normalize(_ raw: [String: Any]) -> [String: Any] {
        var out = raw
        if let certs = raw["certificates"] as? [Any] {
            out["certificates"] = certs.compactMap { e -> String? in
                if let s = e as? String { return s }        // already normalized (tests)
                if let d = e as? Data,
                   let c = SecCertificateCreateWithData(nil, d as CFData) {
                    return SecCertificateCopySubjectSummary(c) as String?
                }
                // Documented shape: raw SecCertificateRef elements.
                let cf = e as CFTypeRef
                guard CFGetTypeID(cf) == SecCertificateGetTypeID() else { return nil }
                return SecCertificateCopySubjectSummary(cf as! SecCertificate) as String?
            }
        }
        return out
    }
}

import Testing
import Foundation
@testable import TaskDeck

/// PublisherResolver: pure signing-info mapping (the spec's dict-parsing) plus
/// two live Security checks pinning real chains. Every nil expectation renders
/// WinFormat.dash in the UI — unsigned/adhoc/unknown are NEVER guessed.

private let devIDChain = [
    "Developer ID Application: Kodeon Software Korlatolt Felelossegu Tarsasag (299YSU96J7)",
    "Developer ID Certification Authority",
    "Apple Root CA",
]

private let applePlatformChain = [
    "macOS Software Signing",                      // live-verified macOS 27.2 leaf CN
    "Apple Code Signing Certification Authority",
    "Apple Root CA",
]

private let legacyAppleChain = [
    "Software Signing",                            // older OS releases used this leaf CN
    "Apple Code Signing Certification Authority",
    "Apple Root CA",
]

private let appStoreChain = [
    "Apple Distribution: Forked Penguin LLC (TEAM12345)",
    "Apple Worldwide Developer Relations Certification Authority",
    "Apple Root CA",
]

@Suite("PublisherResolver signing map")
struct PublisherResolverTests {

    // MARK: Pure mapping (normalized dict: "flags" NSNumber + "certificates" [String])

    @Test("Developer ID chain → certificate common name, boilerplate stripped")
    func developerID() {
        let info: [String: Any] = ["flags": 0x10000, "certificates": devIDChain]  // hardened runtime bit
        #expect(PublisherResolver.publisher(signingInfo: info)
                == "Kodeon Software Korlatolt Felelossegu Tarsasag")
    }

    @Test("Developer ID beats the Apple-root rule (chain also ends at Apple Root CA)")
    func developerIDPrecedence() {
        let info: [String: Any] = ["flags": NSNumber(value: UInt64(0)), "certificates": devIDChain]
        #expect(PublisherResolver.publisher(signingInfo: info) != PublisherResolver.appleIncPublisher)
    }

    @Test("Apple platform chain → 'Apple Inc.' (modern and legacy leaf names)")
    func applePlatform() {
        let modern: [String: Any] = ["flags": NSNumber(value: UInt64(0)), "certificates": applePlatformChain]
        let legacy: [String: Any] = ["flags": NSNumber(value: UInt64(0)), "certificates": legacyAppleChain]
        #expect(PublisherResolver.publisher(signingInfo: modern) == "Apple Inc.")
        #expect(PublisherResolver.publisher(signingInfo: legacy) == "Apple Inc.")
    }

    @Test("App Store chain → vendor, NOT 'Apple Inc.' (WWDRC is not the platform CA)")
    func appStore() {
        let info: [String: Any] = ["flags": NSNumber(value: UInt64(0x10000)), "certificates": appStoreChain]
        #expect(PublisherResolver.publisher(signingInfo: info) == "Forked Penguin LLC")
    }

    @Test("Ad-hoc flag bit (0x2, codesign CLI 'adhoc') → dash even with a chain")
    func adhoc() {
        let info: [String: Any] = ["flags": NSNumber(value: UInt64(0x2)), "certificates": applePlatformChain]
        #expect(PublisherResolver.publisher(signingInfo: info) == nil)
        let linker: [String: Any] = ["flags": NSNumber(value: UInt64(0x20002)), "certificates": devIDChain]
        #expect(PublisherResolver.publisher(signingInfo: linker) == nil)
    }

    @Test("Unsigned / empty / unknown chains → dash, never a guess")
    func undisplayable() {
        #expect(PublisherResolver.publisher(signingInfo: ["flags": NSNumber(value: UInt64(0))]) == nil)
        #expect(PublisherResolver.publisher(signingInfo: [:]) == nil)
        let empty: [String: Any] = ["flags": NSNumber(value: UInt64(0)), "certificates": [String]()]
        #expect(PublisherResolver.publisher(signingInfo: empty) == nil)
        let unknown: [String: Any] = ["flags": NSNumber(value: UInt64(0)),
                                      "certificates": ["Some Random Leaf", "Some Random CA"]]
        #expect(PublisherResolver.publisher(signingInfo: unknown) == nil)
    }

    @Test("vendorName: prefix + (TEAM) stripped; falls back to the raw CN")
    func vendorName() {
        #expect(PublisherResolver.vendorName(
            fromCertificateCommonName: "Developer ID Installer: Acme Inc (AB12CD34EF)") == "Acme Inc")
        #expect(PublisherResolver.vendorName(fromCertificateCommonName: "Weird CN") == "Weird CN")
    }

    // MARK: Live Security.framework checks (real chains, real filesystem)

    @Test("resolve('/bin/ls') → 'Apple Inc.' via SecStaticCode")
    func liveAppleBinary() {
        #expect(PublisherResolver.resolve("/bin/ls") == PublisherResolver.appleIncPublisher)
    }

    @Test("resolve(unreadable path) → dash")
    func liveMissingPath() {
        #expect(PublisherResolver.resolve("/nonexistent/agent/helper.tool") == nil)
    }
}

import Testing
import Foundation
@testable import TaskDeck

/// Mach-O header decoding for the Details "Architecture" column.
///
/// CONTRACT (Kind-semantics wave): `ProcessSampler.archInfo(header: Data)` — pure
/// decode of the header window, mirroring readArch in ProcessSampler.swift. Kind
/// mirrors macOS System Information's "Kind", derived from the SET of slices:
/// thin arm64/arm64e → "Apple Silicon"; thin x86_64 → "Intel"; fat with arm +
/// x86_64 → "Apple Silicon (Universal)"; fat only-Intel → "Intel (Universal)";
/// unknown magic/cputype or <12 bytes → nil (honest em dash). `slices` lists the
/// recognized CPU names in fat-header order (tooltip source). The old first-slice
/// rule is GONE — a fat x86_64-first binary is no longer reported by slice 0.

// File-private top-level fixtures (trio convention). Thin header: MH_MAGIC_64 LE
// + cputype LE @4 + cpusubtype LE @8 (+ filler). Fat header: CA FE BA BE + nfats
// BE @4, then 20-byte big-endian fat_arch entries {cputype, cpusubtype, offset,
// size, align} starting @8.

private let fatMagic: [UInt8] = [0xCA, 0xFE, 0xBA, 0xBE]
private let thinMagicLE: [UInt8] = [0xCF, 0xFA, 0xED, 0xFE]
private let thinArm64Header = Data(thinMagicLE + [0x0C, 0x00, 0x00, 0x01, 0, 0, 0, 0] + [0, 0, 0, 0])
private let thinArm64eHeader = Data(thinMagicLE + [0x0C, 0x00, 0x00, 0x01, 2, 0, 0, 0] + [0, 0, 0, 0])
private let thinX86_64Header = Data(thinMagicLE + [0x07, 0x00, 0x00, 0x01, 3, 0, 0, 0] + [0, 0, 0, 0])

/// One fat_arch entry (20 B): cputype BE, cpusubtype BE, offset/size/align filler.
private func fatEntry(_ cpu: UInt8, _ sub: UInt8) -> [UInt8] {
    [0, 0, 0, cpu, 0, 0, 0, sub, 0, 0, 0x40, 0, 0x00, 0x1B, 0xD0, 0x00, 0, 0, 0, 0x0E]
}
/// x86_64 first, then arm64e — the mdnsresponder slice order.
private let fatX86ThenArm64e = Data(fatMagic + [0, 0, 0, 2] + fatEntry(7, 3) + fatEntry(12, 2))
/// Two Intel slices (x86_64 ALL + x86_64h).
private let fatIntelOnly = Data(fatMagic + [0, 0, 0, 2] + fatEntry(7, 3) + fatEntry(7, 8))
/// Two arm slices only (plain arm64 + arm64e) — universal but no Intel half.
private let fatArmOnly = Data(fatMagic + [0, 0, 0, 2] + fatEntry(12, 0) + fatEntry(12, 2))
/// nfats=1, only a PPC slice — nothing the decoder recognizes.
private let fatPPCOnly = Data(fatMagic + [0, 0, 0, 1] + fatEntry(18, 0))

private let allKinds: Set<String> = ["Apple Silicon", "Apple Silicon (Universal)",
                                     "Intel", "Intel (Universal)"]

@Suite("ProcessSampler.archInfo(header:)")
struct ArchDecoderTests {

    @Test("thin arm64 → kind 'Apple Silicon', slices ['arm64']")
    func thinArm64() {
        let info = ProcessSampler.archInfo(header: thinArm64Header)
        #expect(info?.kind == "Apple Silicon")
        #expect(info?.slices == ["arm64"])
    }

    @Test("thin arm64e (subtype 2) → kind 'Apple Silicon', slices ['arm64e']")
    func thinArm64e() {
        let info = ProcessSampler.archInfo(header: thinArm64eHeader)
        #expect(info?.kind == "Apple Silicon")
        #expect(info?.slices == ["arm64e"])
    }

    @Test("thin x86_64 → kind 'Intel', slices ['x86_64']")
    func thinX86_64() {
        let info = ProcessSampler.archInfo(header: thinX86_64Header)
        #expect(info?.kind == "Intel")
        #expect(info?.slices == ["x86_64"])
    }

    @Test("fat x86_64-first + arm64e → 'Apple Silicon (Universal)' (first-slice rule gone)")
    func fatSetNotFirstSlice() {
        let info = ProcessSampler.archInfo(header: fatX86ThenArm64e)
        #expect(info?.kind == "Apple Silicon (Universal)")
        // Slice names keep fat-header order for the row tooltip.
        #expect(info?.slices == ["x86_64", "arm64e"])
    }

    @Test("fat only-Intel slices → 'Intel (Universal)'; fat arm-only → 'Apple Silicon'")
    func fatSingleFamily() {
        #expect(ProcessSampler.archInfo(header: fatIntelOnly)?.kind == "Intel (Universal)")
        #expect(ProcessSampler.archInfo(header: fatArmOnly)?.kind == "Apple Silicon")
        #expect(ProcessSampler.archInfo(header: fatArmOnly)?.slices == ["arm64", "arm64e"])
    }

    @Test("truncated window decodes every fully readable fat_arch entry")
    func truncatedWindow() {
        // 12 bytes: magic+nfats+first entry's cputype (x86_64) only → that slice
        // alone is listed; subtype cut off would default an arm entry to "arm64".
        let cut = Data(fatX86ThenArm64e.prefix(12))
        #expect(ProcessSampler.archInfo(header: cut)?.slices == ["x86_64"])
        // <12 bytes → nil even for a real fat magic prefix.
        #expect(ProcessSampler.archInfo(header: Data(fatMagic + [0, 0, 0, 2])) == nil)
    }

    @Test("truncated (<12 bytes), unknown magic, unknown cputype → nil")
    func nilCases() {
        #expect(ProcessSampler.archInfo(header: Data()) == nil)
        let eleven = Data(thinMagicLE + Array(repeating: 0, count: 8))   // 11 B
        #expect(ProcessSampler.archInfo(header: eleven) == nil)
        // MH_MAGIC (32-bit, 0xfeedface) — honest dash per source comment.
        let m32 = Data([0xCE, 0xFA, 0xED, 0xFE] + Array(repeating: 0, count: 12))
        #expect(ProcessSampler.archInfo(header: m32) == nil)
        // Thin with an unrecognized cputype (ppc-style) → nil.
        let thinPPC = Data(thinMagicLE + [0x0C, 0, 0, 0] + Array(repeating: UInt8(0), count: 8))
        #expect(ProcessSampler.archInfo(header: thinPPC) == nil)
        // Fat whose only slice is a cputype the decoder doesn't know → nil.
        #expect(ProcessSampler.archInfo(header: fatPPCOnly) == nil)
    }

    @Test("cross-check: this test host's own executable decodes identically both ways")
    func realBinaries() throws {
        // The running app binary (TEST_HOST) — ground truth without assuming
        // whether system binaries are fat and which slice comes first.
        let exePath = try #require(Bundle.main.executablePath)
        let raw = try #require(FileManager.default.contents(atPath: exePath))
        let fromHeader = try #require(ProcessSampler.archInfo(header: Data(raw.prefix(1024))))
        #expect(allKinds.contains(fromHeader.kind),
                "host binary should decode to a known kind, got \(fromHeader.kind)")
        #expect(!fromHeader.slices.isEmpty)
        // Pure == live path (thin or fat, same window readArch uses).
        #expect(fromHeader.kind == ProcessSampler.architecture(pid: getpid()))
        #expect(fromHeader.slices == ProcessSampler.archInfo(pid: getpid())?.slices)
    }
}

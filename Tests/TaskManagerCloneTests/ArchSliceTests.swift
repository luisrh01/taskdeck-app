import Testing
import Foundation
@testable import TaskDeck

/// Slice-set classification (Kind) for fat/thin Mach-O binaries plus live
/// cross-checks on real system binaries:
///   • fat with x86_64 FIRST + arm64e → "Apple Silicon (Universal)" — the old
///     first-slice rule would have reported x86_64 (wrong for mdnsresponder);
///   • thin passthrough unchanged in spirit: one slice, no "(Universal)" suffix;
///   • unknown slices/magic → nil (honest em dash);
///   • /usr/sbin/mdnsresponder (fat: x86_64, arm64e, arm64e.x1) →
///     "Apple Silicon (Universal)" with the arm64e slice named for the tooltip;
///   • cross-euid pids (proc_pidpath fails) resolve through the /bin/ps fallback.

// File-private top-level fixtures (trio convention). fat_arch entries are
// 20-byte big-endian {cputype, cpusubtype, offset, size, align} starting @8.

private let fatMagic: [UInt8] = [0xCA, 0xFE, 0xBA, 0xBE]
private let thinMagicLE: [UInt8] = [0xCF, 0xFA, 0xED, 0xFE]

private func fatEntry(_ cpu: UInt8, _ sub: UInt8) -> [UInt8] {
    [0, 0, 0, cpu, 0, 0, 0, sub, 0, 0, 0x40, 0, 0x00, 0x1B, 0xD0, 0x00, 0, 0, 0, 0x0E]
}

/// Same entry with CPU_ARCH_ABI64 (0x01000000) set on cputype — the REAL on-disk
/// spelling in every Apple fat binary (fatEntry's bare form is the legacy fixture).
private func fatEntryAbi64(_ cpu: UInt8, _ sub: UInt8) -> [UInt8] {
    [0x01, 0, 0, cpu, 0, 0, 0, sub, 0, 0, 0x40, 0, 0x00, 0x1B, 0xD0, 0x00, 0, 0, 0, 0x0E]
}

/// x86_64 (7/3) FIRST, then arm64e (12/2) — live-verified mdnsresponder order.
private let fatX86FirstArm64eSecond = Data(fatMagic + [0, 0, 0, 2]
    + fatEntry(7, 3) + fatEntry(12, 2))

/// Thin arm64e (MH_MAGIC_64 + cputype 0x0100000C LE + subtype 2 LE).
private let thinArm64eHeader = Data(thinMagicLE + [0x0C, 0x00, 0x00, 0x01, 2, 0, 0, 0] + [0, 0, 0, 0])
/// Thin x86_64 (cputype 0x01000007 LE, subtype 3).
private let thinX86_64Header = Data(thinMagicLE + [0x07, 0x00, 0x00, 0x01, 3, 0, 0, 0] + [0, 0, 0, 0])
/// Fat, only unrecognized slices (ppc) — nothing to classify.
private let fatUnknownOnly = Data(fatMagic + [0, 0, 0, 2] + fatEntry(18, 0) + fatEntry(21, 0))

@Suite("Arch slice-set → Kind classification")
struct ArchSliceTests {

    @Test("fat with x86_64 first + arm64e → 'Apple Silicon (Universal)', slices keep header order")
    func fatX86FirstStillUniversal() {
        let info = ProcessSampler.archInfo(header: fatX86FirstArm64eSecond)
        #expect(info?.kind == "Apple Silicon (Universal)")
        #expect(info?.slices == ["x86_64", "arm64e"])   // tooltip source, file order
    }

    @Test("thin passthrough: single slice → plain kind, no '(Universal)' suffix")
    func thinPassthrough() {
        let arm = ProcessSampler.archInfo(header: thinArm64eHeader)
        #expect(arm?.kind == "Apple Silicon")
        #expect(arm?.slices == ["arm64e"])
        let intel = ProcessSampler.archInfo(header: thinX86_64Header)
        #expect(intel?.kind == "Intel")
        #expect(intel?.slices == ["x86_64"])
    }

    @Test("unknown fat slices / unknown magic → nil (em dash), never a guess")
    func unknownToNil() {
        #expect(ProcessSampler.archInfo(header: fatUnknownOnly) == nil)
        let garbage = Data([0x7F, 0x45, 0x4C, 0x46] + Array(repeating: UInt8(0x41), count: 12))  // ELF
        #expect(ProcessSampler.archInfo(header: garbage) == nil)
    }

    @Test("arm64e.x1 perf-core variant (subtype 12) is named, classified as arm")
    func arm64eX1Slice() {
        let fat = Data(fatMagic + [0, 0, 0, 3] + fatEntry(7, 3) + fatEntry(12, 2) + fatEntry(12, 12))
        let info = ProcessSampler.archInfo(header: fat)
        #expect(info?.kind == "Apple Silicon (Universal)")
        #expect(info?.slices == ["x86_64", "arm64e", "arm64e.x1"])
    }

    @Test("real fat headers carry ABI64-form cputypes (0x01000007/0x0100000C)")
    func fatAbi64Cputypes() {
        // Live-verified: otool shows 16777223/16777228 — the fat_arch.cputype bytes
        // WITH CPU_ARCH_ABI64 set, exactly what mdnsresponder stores. Legacy bare
        // 7/12 fixtures above keep working (both spellings decode identically).
        let fat = Data(fatMagic + [0, 0, 0, 2]
            + fatEntryAbi64(7, 3) + fatEntryAbi64(12, 2))
        let info = ProcessSampler.archInfo(header: fat)
        #expect(info?.kind == "Apple Silicon (Universal)")
        #expect(info?.slices == ["x86_64", "arm64e"])
    }

    @Test("arm64e cpusubtype with fat capability high byte (real bytes: 80 00 00 02)")
    func fatCapsHighByte() {
        // Verbatim mdnsresponder slice-1 entry bytes (otool "cpusubtype 2,
        // capabilities 0x80"): the caps byte must not break subtype decoding.
        let arm64e: [UInt8] = [0x01, 0, 0, 0x0C, 0x80, 0, 0, 2,
                      0, 0x1B, 0x80, 0, 0, 0x1A, 0x73, 0x90, 0, 0, 0, 0x0E]
        let fat = Data(fatMagic + [0, 0, 0, 2] + fatEntryAbi64(7, 3) + arm64e)
        let info = ProcessSampler.archInfo(header: fat)
        #expect(info?.kind == "Apple Silicon (Universal)")
        #expect(info?.slices == ["x86_64", "arm64e"])
    }

    #if arch(arm64)
    @Test("live /usr/sbin/mdnsresponder → 'Apple Silicon (Universal)' carrying arm64e + x86_64")
    func mdnsresponderLive() throws {
        // Live-verified reference binary: fat slices x86_64(7/3), arm64e(12/2),
        // arm64e.x1(12/12); RUNS as arm64e. The old first-slice decoder said
        // "x86_64" — Kind semantics fix exactly this.
        let raw = try #require(FileManager.default.contents(atPath: "/usr/sbin/mdnsresponder"))
        let info = try #require(ProcessSampler.archInfo(header: Data(raw.prefix(1024))))
        #expect(info.kind == "Apple Silicon (Universal)")
        #expect(info.slices.contains("arm64e"))
        #expect(info.slices.contains("x86_64"))
        // Live path variant (explicit path → no ps, safe on any thread).
        #expect(ProcessSampler.architecture(path: "/usr/sbin/mdnsresponder", pid: getpid())
                == "Apple Silicon (Universal)")
    }

    @Test("live /sbin/launchd (root-owned thin arm64e) → 'Apple Silicon'")
    func launchdLive() throws {
        let raw = try #require(FileManager.default.contents(atPath: "/sbin/launchd"))
        let info = try #require(ProcessSampler.archInfo(header: Data(raw.prefix(1024))))
        #expect(info.kind == "Apple Silicon")
    }
    #endif

    @Test("root-owned pid resolves end-to-end from unprivileged app (ps fallback is defensive only)")
    func crossEuidPsFallback() async throws {
        // A root-owned pid resolved from our unprivileged process (e.g. launchd).
        // NOTE (live-verified macOS 27): proc_pidpath SUCCEEDS cross-euid, so the
        // historical Details dash was a fat-binary DECODER bug (ABI64 cputypes),
        // not a path failure — this test guards the whole end-to-end path.
        let rootPid = try #require(ProcessSampler.allProcs().first {
            $0.euid == 0 && Int($0.pid) != Int(getpid())
        }?.pid)
        // The fallback spawns /bin/ps through Subprocess.runSync, which asserts
        // non-main → resolve on a detached task, exactly like Engine's tick.
        let info = await Task.detached { ProcessSampler.archInfo(pid: rootPid) }.value
        let kind = try #require(info?.kind)
        #expect(["Apple Silicon", "Apple Silicon (Universal)",
                 "Intel", "Intel (Universal)"].contains(kind))
        // pid cache mirror feeds the main-thread tooltip without touching ps/IO.
        #expect(ProcessSampler.archInfoCached(pid: rootPid)?.kind == kind)
    }
}

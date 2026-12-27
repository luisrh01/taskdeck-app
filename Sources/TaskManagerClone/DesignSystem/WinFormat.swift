import Foundation

/// Windows 11 Task Manager number formats (verbatim from reference screenshots:
/// `25.1%`, `0.4%`, `0%`, `810.7 MB`, `43.2 MB`, `4.9 MB/s`).
/// All cells that have no real value show an em dash — never a fabricated 0.
enum WinFormat {
    static let dash = "—"

    /// CPU column: exactly `0%` at zero, one decimal otherwise ("0.4", "25.1",
    /// "105.9"). nil → dash.
    static func percent(_ value: Double?) -> String {
        guard let v = value else { return dash }
        if v <= 0.005 { return "0%" }
        return String(format: "%.1f%%", v)
    }

    /// Percent without decimals (Performance tile summaries: "71%").
    static func percent0(_ value: Double?) -> String {
        guard let v = value else { return dash }
        return "\(Int(v.rounded()))%"
    }

    /// Memory column: one decimal, unit steps B/KB/MB/GB/TB (Windows labels
    /// "KB/MB/GB" though the steps are 1024 — same convention as Task Manager).
    static func bytes(_ value: UInt64?) -> String {
        guard let v = value else { return dash }
        let kb = 1024.0, mb = kb * 1024, gb = mb * 1024, tb = gb * 1024
        let d = Double(v)
        switch d {
        case ..<kb:          return "\(v) B"
        case ..<mb:          return String(format: "%.1f KB", d / kb)
        case ..<gb:          return String(format: "%.1f MB", d / mb)
        case ..<tb:          return String(format: "%.1f GB", d / gb)
        default:             return String(format: "%.1f TB", d / tb)
        }
    }

    /// Two-decimal GB for Performance headers ("6.0 GB" style is one decimal).
    static func bytesGB(_ value: UInt64?) -> String {
        guard let v = value else { return dash }
        return String(format: "%.1f GB", Double(v) / 1_073_741_824)
    }

    /// Disk/Net columns: always MB/s with one decimal ("4.9 MB/s", "0 MB/s").
    static func bytesPerSec(_ value: Double?) -> String {
        guard let v = value else { return dash }
        let mb = 1024.0 * 1024
        if v < 1 { return "0 MB/s" }
        return String(format: "%.1f MB/s", v / mb)
    }

    /// Network adapter footer: Kbps/Mbps with one decimal ("96.0 Kbps", "1 Mbps").
    static func bitsPerSec(_ value: Double?) -> String {
        guard let v = value else { return dash }
        let bps = v * 8
        switch bps {
        case ..<1:             return "0 Kbps"
        case ..<1_000_000:   return String(format: "%.1f Kbps", bps / 1_000)
        case ..<1_000_000_000: return String(format: "%.1f Mbps", bps / 1_000_000)
        default:             return String(format: "%.1f Gbps", bps / 1_000_000_000)
        }
    }

    /// Uptime as Windows: "d:hh:mm:ss" (drop d when < 1 day → "hh:mm:ss").
    static func uptime(_ seconds: TimeInterval) -> String {
        let s = Int(seconds)
        let (d, rem) = (s / 86_400, s % 86_400)
        let (h, m, sec) = (rem / 3600, (rem % 3600) / 60, rem % 60)
        return d > 0 ? String(format: "%d:%02d:%02d:%02d", d, h, m, sec)
                     : String(format: "%d:%02d:%02d", h, m, sec)
    }

    /// Windows-style integer with thousands separators ("57 787" uses spaces on
    /// some locales; en-US keeps commas — match the en-US reference: "2 139" was
    /// shown without separators in refs, so plain digits).
    static func integer(_ value: Int?) -> String {
        guard let v = value else { return dash }
        return "\(v)"
    }
}

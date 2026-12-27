import SwiftUI
import AppKit

/// Fluent design tokens. Light values are pixel-sampled from the Windows 11
/// Task Manager reference screenshots in Build/ref/ (perf-*-light.png):
/// window/card #FFFFFF, soft panel #F0F4F9, selected-tile fill + Memory graph
/// area #CDE0FC, CPU graph area #CBEBF8, graph line blues #4071DB/#0078D4,
/// gridlines/hairlines ~#E0E0E0. Dark values follow Windows 11 dark conventions
/// (window #202020, surfaces #272727, borders #3A3A3A, text #FFFFFF/#CFCFCF,
/// brighter blue accents ~#4CC2FF).
///
/// RULE: existing token names are consumed by other pages — every name below
/// keeps working; values may be retuned and new tokens added, never removed.
enum Fluent {
    // MARK: Core surfaces

    static let accent = dynamic(light: 0x0078D4, dark: 0x4CC2FF)

    /// Window content background (Mica-ish). Refs sample #FFFFFF for the
    /// Performance page body; kept near-white so both read correctly.
    static let windowBG = dynamic(light: 0xFFFFFF, dark: 0x202020)
    /// Sidebar background. Ref sidebar panel samples #F0F4F9 (light).
    static let sidebarBG = dynamic(light: 0xF0F4F9, dark: 0x272727)
    /// Card / table surface.
    static let card = dynamic(light: 0xFFFFFF, dark: 0x272727)
    /// Hairline dividers and graph grid lines. Refs sample ~#E0E0E0.
    static let hairline = dynamic(light: 0xE0E0E0, dark: 0x3A3A3A)
    /// Secondary label color.
    static let secondaryText = dynamic(light: 0x5F5F5F, dark: 0xCFCFCF)
    /// Selected table row fill (kept for list pages).
    static let selectionFill = dynamic(light: 0xE5F1FC, dark: 0x2B3748)
    /// Hovered table row fill.
    static let hoverFill = dynamic(light: 0xEAEAEA, dark: 0x2E2E2E)

    // MARK: Performance page tokens (added for the Win11-matched rail/detail)

    /// Soft panel behind grouped content (ref #F0F4F9 light).
    static let perfPanel = dynamic(light: 0xF0F4F9, dark: 0x272727)
    /// Selected component tile fill (ref #CDE0FC light).
    static let perfTileSelected = dynamic(light: 0xCDE0FC, dark: 0x1E3A5F)
    /// Tile border hairline (slightly stronger than generic hairline in light).
    static let perfTileBorder = dynamic(light: 0xD6D6D6, dark: 0x3A3A3A)
    /// Primary text on perf surfaces.
    static let perfTextPrimary = dynamic(light: 0x1A1A1A, dark: 0xFFFFFF)
    /// Graph panel background behind the large chart (white in light, #272727 dark).
    static let perfGraphPanel = dynamic(light: 0xFFFFFF, dark: 0x272727)

    /// CPU graph area fill sampled from ref (#CBEBF8 light).
    static let perfCPUArea = dynamic(light: 0xCBEBF8, dark: 0x173A4D)
    /// Memory graph area fill sampled from ref (#CDE0FC light).
    static let perfMemoryArea = dynamic(light: 0xCDE0FC, dark: 0x1C3350)
    /// Disk graph area fill (green family, Win11 convention).
    static let perfDiskArea = dynamic(light: 0xDDF3BB, dark: 0x1E3311)
    /// Network graph area fill (warm/pink family as seen in ref sparkline).
    static let perfNetworkArea = dynamic(light: 0xF7EBF0, dark: 0x3A1F2B)
    /// GPU graph area fill (neutral; GPU page has no data on macOS).
    static let perfGPUArea = dynamic(light: 0xEEEEEE, dark: 0x333333)

    // MARK: Performance graph line colors per component

    /// Win11 ref hues: CPU/Memory blue family (#4071DB line), Disk green,
    /// Network magenta/red, GPU violet.
    static let graphCPU = dynamic(light: 0x4071DB, dark: 0x4CC2FF)
    static let graphMemory = dynamic(light: 0x4071DB, dark: 0x4CC2FF)
    static let graphDisk = dynamic(light: 0x16C60C, dark: 0x6CCB5F)
    static let graphNetwork = dynamic(light: 0xB84266, dark: 0xF75F8E)
    static let graphGPU = dynamic(light: 0x8764B8, dark: 0xB18FE0)

    /// Light/dark dynamic NSColor-backed SwiftUI color from 0xRRGGBB.
    private static func dynamic(light: UInt32, dark: UInt32) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            return NSColor(hex: isDark ? dark : light)
        })
    }
}

extension NSColor {
    convenience init(hex: UInt32) {
        self.init(
            srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
            green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255,
            alpha: 1
        )
    }
}
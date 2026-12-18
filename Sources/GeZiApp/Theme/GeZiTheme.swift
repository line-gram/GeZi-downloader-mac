import AppKit
import GeZiCore
import SwiftUI

public enum GeZiTheme {
    private static func dynamic(light: UInt32, dark: UInt32, alphaLight: Double = 1.0, alphaDark: Double = 1.0) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            let hex = isDark ? dark : light
            let a = isDark ? alphaDark : alphaLight
            let r = CGFloat((hex >> 16) & 0xFF) / 255.0
            let g = CGFloat((hex >> 8) & 0xFF) / 255.0
            let b = CGFloat(hex & 0xFF) / 255.0
            return NSColor(srgbRed: r, green: g, blue: b, alpha: a)
        })
    }

    public static let appBg = dynamic(light: 0xEBEEF5, dark: 0x1A1D23)
    public static let surface = dynamic(light: 0xFFFFFF, dark: 0x22262E)
    public static let surfaceAlt = dynamic(light: 0xF9FAFC, dark: 0x282D36)
    public static let surfaceSunken = dynamic(light: 0xF1F3F8, dark: 0x15181D)
    public static let dialogBg = dynamic(light: 0xF6F8FC, dark: 0x1F232B)

    public static let solidBtnBg = dynamic(light: 0x1F2430, dark: 0xE8EAF0)
    public static let solidBtnFg = dynamic(light: 0xFFFFFF, dark: 0x1A1D23)
    public static let speedStandardThumb = dynamic(light: 0xFFFFFF, dark: 0x333A47)

    public static let primary = dynamic(light: 0x4F6BED, dark: 0x5B74F0)
    public static let primaryLight = dynamic(light: 0xEEF1FE, dark: 0x232A47)
    public static let primarySoft = dynamic(light: 0xDDE3FB, dark: 0x2C3556)

    public static let success = dynamic(light: 0x10B981, dark: 0x10B981)
    public static let warning = dynamic(light: 0xF59E0B, dark: 0xF59E0B)
    public static let warningLight = dynamic(light: 0xFEF3E0, dark: 0x33280F)
    public static let danger = dynamic(light: 0xEF4444, dark: 0xEF4444)
    public static let dangerLight = dynamic(light: 0xFDECEC, dark: 0x3A1D1F)

    public static let textPrimary = dynamic(light: 0x1F2430, dark: 0xE8EAF0)
    public static let textSecondary = dynamic(light: 0x6B7280, dark: 0xA8B0C0)
    public static let textTertiary = dynamic(light: 0x7B8496, dark: 0x8A93A6)
    public static let textOnPrimary = Color.white

    public static let border = dynamic(light: 0xDDE1EA, dark: 0x333844)
    public static let borderStrong = dynamic(light: 0xC8CEDC, dark: 0x454C5C)

    public static let avatarTints: [Color] = [
        dynamic(light: 0x4F6BED, dark: 0x5B74F0),
        dynamic(light: 0x7C5CE0, dark: 0x8B6FE8),
        dynamic(light: 0x0EA5A5, dark: 0x14B8B8),
        dynamic(light: 0xE8845C, dark: 0xEE9070),
        dynamic(light: 0xD9527E, dark: 0xE0698F)
    ]

    public static func avatarColor(for seed: String) -> Color {
        var hash = 0
        for scalar in seed.unicodeScalars {
            hash = (hash &* 31 &+ Int(scalar.value)) & 0x7FFFFFFF
        }
        return avatarTints[hash % avatarTints.count]
    }

    public static func panAccentColor(_ kind: PanKind) -> Color {
        switch kind {
        case .quark: return Color(red: 0.31, green: 0.42, blue: 0.93)
        case .uc: return Color(red: 0.96, green: 0.52, blue: 0.14)
        case .aliyun: return Color(red: 0.39, green: 0.36, blue: 0.95)
        case .xunlei: return Color(red: 0.08, green: 0.58, blue: 0.96)
        }
    }

    public static func capacityColor(ratio: Double) -> Color {
        if ratio >= 0.90 { return danger }
        if ratio >= 0.75 { return warning }
        return success
    }

    @MainActor
    public static func applyAppearance(_ mode: AppThemeMode) {
        switch mode {
        case .light:
            NSApp.appearance = NSAppearance(named: .aqua)
        case .dark:
            NSApp.appearance = NSAppearance(named: .darkAqua)
        case .system:
            NSApp.appearance = nil
        }
    }
}

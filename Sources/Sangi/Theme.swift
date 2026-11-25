import AppKit
import SwiftUI

/// Washi tokens (v0.3): sumi ink on unbleached paper; urushi lacquer in dark.
enum Theme {
    static let ink = color(0x1F1C19, 0xF0EBE0)
    static let ink2 = color(0x3A352F, 0xD6CFC2)
    static let ink3 = color(0x6B655C, 0xA9A297)
    static let fnc = color(0x5B3F8C, 0xC3A1F4)      // edo-murasaki: = ≈ and the library
    static let accent = color(0x165E83, 0x5AA9CF)   // ai: caret, choice, focus
    static let paper = color(0xF9F5ED, 0x211F1C, alpha: 0.9)
    static let edge = color(0x3C2D1E, 0xFFF5E1, alpha: 0.16)

    static func math(_ size: CGFloat) -> Font { .custom("STIX Two Math", size: size) }

    private static func color(_ light: UInt32, _ dark: UInt32, alpha: CGFloat = 1) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let hex = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: CGFloat(hex >> 16 & 0xFF) / 255, green: CGFloat(hex >> 8 & 0xFF) / 255,
                           blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
        })
    }
}

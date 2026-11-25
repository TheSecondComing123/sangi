import AppKit
import SwiftUI

/// Washi tokens (v0.3): sumi ink on unbleached paper; urushi lacquer in dark. Each has an Increase Contrast value.
enum Theme {
    static let ink = color(0x1F1C19, 0xF0EBE0, contrast: (0x1F1C19, 0xFBF8F2))
    static let ink2 = color(0x3A352F, 0xD6CFC2, contrast: (0x2A2622, 0xEBE5D9))
    static let ink3 = color(0x6B655C, 0xA9A297, contrast: (0x4A443C, 0xD8D1C4))
    static let fnc = color(0x5B3F8C, 0xC3A1F4, contrast: (0x43286E, 0xDCC6FB))     // edo-murasaki: = ≈ and the library
    static let accent = color(0x165E83, 0x5AA9CF, contrast: (0x0D4A6B, 0x8CCBE6))  // ai: caret, choice, focus
    static let paper = color(0xF9F5ED, 0x211F1C, alpha: (0.9, 0.88))
    static let paperSolid = color(0xF4EFE5, 0x23211E)                               // Reduce Transparency
    static let edge = color(0x3C2D1E, 0xFFF5E1, alpha: (0.16, 0.16), contrastAlpha: (0.55, 0.6))
    static let grainInk = color(0x3C2D1E, 0xFFF6E4)
    static let wash = color(0x3C2D1E, 0xFFF5E1, alpha: (0.06, 0.08), contrastAlpha: (0.13, 0.2))   // control tracks
    static let seg = color(0xFFFDF8, 0x5A554D, contrast: (0xFFFDF8, 0x6A645B))                    // the chosen segment
    static let segShadow = color(0x3C2814, 0x000000, alpha: (0.14, 0.4))

    static func math(_ size: CGFloat) -> Font { .custom("STIX Two Math", size: size) }
    static func mono(_ size: CGFloat) -> Font { .system(size: size, design: .monospaced) }

    private static func color(_ light: UInt32, _ dark: UInt32, contrast: (UInt32, UInt32)? = nil,
                              alpha: (CGFloat, CGFloat) = (1, 1), contrastAlpha: (CGFloat, CGFloat)? = nil) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let match = appearance.bestMatch(from: [.aqua, .darkAqua, .accessibilityHighContrastAqua, .accessibilityHighContrastDarkAqua])
            let isDark = match == .darkAqua || match == .accessibilityHighContrastDarkAqua
            let isContrast = match == .accessibilityHighContrastAqua || match == .accessibilityHighContrastDarkAqua
            let pair = isContrast ? (contrast ?? (light, dark)) : (light, dark)
            let hex = isDark ? pair.1 : pair.0
            let alphas = isContrast ? (contrastAlpha ?? alpha) : alpha
            return NSColor(srgbRed: CGFloat(hex >> 16 & 0xFF) / 255, green: CGFloat(hex >> 8 & 0xFF) / 255,
                           blue: CGFloat(hex & 0xFF) / 255, alpha: isDark ? alphas.1 : alphas.0)
        })
    }
}

/// Washi grain: sparse specks and short fibres in one tile, drawn behind the bar's content.
enum Paper {
    static let grain: Image = {
        let side = 256
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side, bitsPerSample: 8, samplesPerPixel: 4,
                                   hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        var seed: UInt64 = 0x5A4E_4749
        func next() -> Double {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return Double(seed >> 33) / Double(1 << 31)
        }
        func dot(_ x: Int, _ y: Int, _ a: Double) {
            rep.setColor(NSColor(white: 0, alpha: a), atX: (x + side) % side, y: (y + side) % side)
        }
        for y in 0..<side { for x in 0..<side where next() < 0.16 { dot(x, y, 0.25 + next() * 0.45) } }
        for _ in 0..<70 {
            let x = Int(next() * Double(side)), y = Int(next() * Double(side)), length = 12 + Int(next() * 40)
            for i in 0..<length { dot(x + i, y + Int(sin(Double(i) / 9) * 1.5), 0.35) }
        }
        let image = NSImage(size: NSSize(width: side / 2, height: side / 2))
        image.addRepresentation(rep)
        return Image(nsImage: image)
    }()
}

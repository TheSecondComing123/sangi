import AppKit
import SwiftUI

/// Washi tokens (v0.3): sumi ink on unbleached paper; urushi lacquer in dark. Each has an Increase Contrast value.
enum Theme {
    static let ink = color(0x1F1C19, 0xF0EBE0, contrast: (0x1F1C19, 0xFBF8F2))
    static let ink2 = color(0x3A352F, 0xD6CFC2, contrast: (0x2A2622, 0xEBE5D9))
    static let ink3 = color(0x605A51, 0xADA69B, contrast: (0x4A443C, 0xD8D1C4))
    static let fnc = color(0x5B3F8C, 0xC3A1F4, contrast: (0x43286E, 0xDCC6FB))     // edo-murasaki: = ≈ and the library
    static let accent = color(0x165E83, 0x5AA9CF, contrast: (0x0D4A6B, 0x8CCBE6))  // ai: caret, choice, focus
    static let pendingLabel = color(0x165E83, 0x64B0D6, contrast: (0x0D4A6B, 0x96D1EA))
    static let pick = color(0xDCEBEF, 0x233544, contrast: (0xBCD8E3, 0x2B4A63))
    static let red = color(0xB7282E, 0xF07A70, contrast: (0x8F1D22, 0xFFA49B))       // error glyph
    static let redText = color(0xA22228, 0xF29A90, contrast: (0x7D161B, 0xFFC0B8))   // error words
    static let warn = color(0x7F5300, 0xE8B35A, contrast: (0x5E3D00, 0xFFD28A))
    static let paper = color(0xF9F5ED, 0x211F1C, alpha: (0.9, 0.88))
    static let paperSolid = color(0xF4EFE5, 0x23211E)                               // Reduce Transparency
    static let edge = color(0x3C2D1E, 0xFFF5E1, contrast: (0x281E14, 0xFFF5E1),
                            alpha: (0.16, 0.16), contrastAlpha: (0.55, 0.6))
    static let line = color(0x3C2D1E, 0xFFF5E1, contrast: (0x281E14, 0xFFF5E1),
                            alpha: (0.09, 0.08), contrastAlpha: (0.28, 0.3))
    static let grainInk = color(0x3C2D1E, 0xFFF6E4, alpha: (0.12, 0.1))
    static let wash = color(0x3C2D1E, 0xFFF5E1, alpha: (0.06, 0.08), contrastAlpha: (0.13, 0.2))   // control tracks
    static let seg = color(0xFFFDF8, 0x5A554D, contrast: (0xFFFDF8, 0x6A645B))                    // the chosen segment
    static let segShadow = color(0x3C2814, 0x000000, alpha: (0.14, 0.4))

    static let settingsCard = color(0xFDFBF6, 0x2A2825)
    static let settingsPaper = color(0xF3EEE4, 0x262420)
    static let settingsWidth: CGFloat = 620
    static let welcomeWidth: CGFloat = 480

    static let panelRadius: CGFloat = 24
    static let recentRowRadius: CGFloat = 8
    static let recentListInset: CGFloat = 10
    static let hairline: CGFloat = 0.5
    static let barInset: CGFloat = 18
    static let rowInset: CGFloat = 14
    static let barRowMinimum: CGFloat = 46
    static let barDragThreshold: CGFloat = 3
    static let barSnapDistance: CGFloat = 8
    static let textColumn: CGFloat = 52
    static let gutterWidth: CGFloat = 22
    static let rowGap = textColumn - barInset - gutterWidth
    static let hit: CGFloat = 28
    static let recentRowHeight: CGFloat = 34  // 18 pt math line, 8 pt above and below

    static let inputSize: CGFloat = 22
    static let answerSize: CGFloat = 30
    static let relationSize: CGFloat = 24
    static let bodySize: CGFloat = 15
    static let buttonSize: CGFloat = 13
    static let formSize: CGFloat = 12
    static let formTrackPull: CGFloat = 12
    static let formTrackInset: CGFloat = 2
    static let formTrackRadius: CGFloat = 8
    static let formThumbRadius: CGFloat = 6
    static let formDuration = 0.12
    static let conditionSize: CGFloat = 13
    static let hintSize: CGFloat = 11
    static let scriptScale: CGFloat = 0.7
    static let binarySpace: CGFloat = 0.2222
    static let relationSpace: CGFloat = 0.2778
    static let punctuationSpace: CGFloat = 0.1667
    static let fractionScale: CGFloat = 0.62
    static let mathRule: CGFloat = 1

    static let longAnswerLine: CGFloat = 38
    static let longAnswerHeight = 6 * longAnswerLine
    static let copyDuration = 0.12
    static let spinDuration = 1.4

    private static let mathFace = "STIX Two Math"
    static func math(_ size: CGFloat) -> Font { .custom(mathFace, size: size) }
    static func appKitMath(_ size: CGFloat) -> NSFont { NSFont(name: mathFace, size: size) ?? .systemFont(ofSize: size) }
    static func mono(_ size: CGFloat) -> Font { .system(size: size, design: .monospaced) }

    #if DEBUG
    // AppKit can normalize a simulated high-contrast drawing appearance to Aqua in a test process.
    static let testAppearanceKey = "Sangi.theme.testAppearance"
    #endif

    private static func color(_ light: UInt32, _ dark: UInt32, contrast: (UInt32, UInt32)? = nil,
                              alpha: (CGFloat, CGFloat) = (1, 1), contrastAlpha: (CGFloat, CGFloat)? = nil) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            var match = appearance.bestMatch(from: [.aqua, .darkAqua, .accessibilityHighContrastAqua, .accessibilityHighContrastDarkAqua])
            #if DEBUG
            match = (Thread.current.threadDictionary[testAppearanceKey] as? String).map(NSAppearance.Name.init(rawValue:)) ?? match
            #endif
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
            #if DEBUG
            if E2E.enabled {
                // A black pixel needs only its alpha byte. Device color conversion requires ColorSync services.
                let row = (y + side) % side
                let column = (x + side) % side
                rep.bitmapData![row * rep.bytesPerRow + column * 4 + 3] = UInt8((a * 255).rounded())
                return
            }
            #endif
            rep.setColor(NSColor(white: 0, alpha: a), atX: (x + side) % side, y: (y + side) % side)
        }
        for y in 0..<side { for x in 0..<side where next() < 0.16 { dot(x, y, 0.25 + next() * 0.45) } }
        for _ in 0..<70 {
            let x = Int(next() * Double(side)), y = Int(next() * Double(side)), length = 12 + Int(next() * 40)
            for i in 0..<length { dot(x + i, y + Int(sin(Double(i) / 9) * 1.5), 0.07 / 0.12) }   // fibre 0.07 over grainInk's 0.12
        }
        let image = NSImage(size: NSSize(width: side / 2, height: side / 2))
        image.addRepresentation(rep)
        return Image(nsImage: image)
    }()
}

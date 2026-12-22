import AppKit
import SwiftUI

enum LibraryPalette {
    static let accent = adaptive(light: 0x0759AE, dark: 0x89BBFE)
    static let primaryAction = adaptive(light: 0x125CB6, dark: 0x265FB4)
    static let accentFill = adaptive(light: 0xE6F0FD, dark: 0x233750)
    static let canvas = adaptive(light: 0xF3F6FA, dark: 0x161D27)
    static let surface = adaptive(light: 0xFFFFFF, dark: 0x202A38)
    static let rule = adaptive(light: 0xD7DFEB, dark: 0x3A485B)
    static let hoverFill = adaptive(light: 0xEAF1FA, dark: 0x263243)
    static let shadow = adaptive(light: 0x1B2A3D, dark: 0x05070A)
    static let coverTag = (fill: adaptive(light: 0xF3E8FF, dark: 0x3C2B52),
                           ink: adaptive(light: 0x60328B, dark: 0xEBD8FF),
                           border: adaptive(light: 0xDCC3F4, dark: 0x73568F))

    static func tag(_ text: String) -> (fill: Color, ink: Color, border: Color) {
        let choices: [(UInt32, UInt32, UInt32, UInt32, UInt32, UInt32)] = [
            (0xDCEEFF, 0x155A95, 0xB9DDFB, 0x203C56, 0xB4DCFF, 0x315C7D),
            (0xDEF3E1, 0x27633C, 0xC0E7C8, 0x203D30, 0xB6E3C0, 0x35634A),
            (0xF1E6FA, 0x67408A, 0xDEC8F1, 0x382C48, 0xDCC5F2, 0x5C4770),
            (0xFFF0D8, 0x84511B, 0xF3DBB1, 0x493A27, 0xF2D4A5, 0x72583A),
            (0xFCE8ED, 0x904052, 0xF1CAD3, 0x492D38, 0xF3C3D0, 0x744858)
        ]
        let hash = text.utf8.reduce(UInt64(14695981039346656037)) { ($0 ^ UInt64($1)) &* 1099511628211 }
        let c = choices[Int(hash % UInt64(choices.count))]
        return (adaptive(light: c.0, dark: c.3), adaptive(light: c.1, dark: c.4),
                adaptive(light: c.2, dark: c.5))
    }

    private static func adaptive(light: UInt32, dark: UInt32) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let darkMode = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            let rgb = darkMode ? dark : light
            return NSColor(
                srgbRed: CGFloat((rgb >> 16) & 0xFF) / 255,
                green: CGFloat((rgb >> 8) & 0xFF) / 255,
                blue: CGFloat(rgb & 0xFF) / 255,
                alpha: 1
            )
        })
    }
}

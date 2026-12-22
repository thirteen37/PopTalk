import AppKit
import SwiftUI

/// PopTalk's accent, the app icon's teal (#249), in place of the user's system accent. Light: the icon gradient's dark
/// stop #0B6E86 (5.6:1 on the overlay, 5.9:1 on Settings, 5.9:1 under white glyphs). Dark: #1DA39F, near the gradient's
/// middle (4.6:1 on the overlay, 5.4:1 on Settings, 3.1:1 under white glyphs, so checkboxes and switches still read).
/// An asset-catalog AccentColor wouldn't do: macOS uses it only when the system accent is Multicolor, and the bare
/// SwiftPM binary (`--render-overlay`, `swift run`) has no Info.plist.
@MainActor
enum Brand {
    static let accent = NSColor(name: "PoptalkAccent") {
        $0.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? rgb(0x1DA39F) : rgb(0x0B6E86)
    }
    static let accentColor = Color(nsColor: accent)

    nonisolated private static func rgb(_ c: UInt32) -> NSColor {
        NSColor(srgbRed: CGFloat(c >> 16 & 0xFF) / 255, green: CGFloat(c >> 8 & 0xFF) / 255, blue: CGFloat(c & 0xFF) / 255, alpha: 1)
    }
}

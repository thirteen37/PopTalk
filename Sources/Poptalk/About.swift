import AppKit
import PoptalkCore

/// The menu's About PopTalk (#255): the standard About panel, with the version as Settings showed it before and,
/// as credits, THIRD-PARTY-NOTICES.txt (build-app.zsh copies it into the bundle; a bare `swift build` has none).
@MainActor
enum About {
    static func show() {
        NSApp.activate()
        NSApp.orderFrontStandardAboutPanel(options: options(Bundle.main))
        // As in `openSettings` (#153): activate() may be declined when opened from the status-bar menu. The panel is a
        // plain NSPanel; the overlay's is a subclass.
        NSApp.windows.first { type(of: $0) == NSPanel.self && $0.isVisible }?.orderFrontRegardless()
    }

    static func options(_ bundle: Bundle) -> [NSApplication.AboutPanelOptionKey: Any] {
        var o: [NSApplication.AboutPanelOptionKey: Any] = [
            .applicationName: "PopTalk",
            // versionLabel's "0.1.0-dev (412 · 9b4cc05)" after the name; an empty .version drops the panel's own "(build)".
            .applicationVersion: String(versionLabel(bundle.infoDictionary).dropFirst("PopTalk ".count)),
            .version: "",
            .init(rawValue: "Copyright"): "Copyright © 2026 Yu-Xi Lim",
        ]
        if let url = bundle.url(forResource: "THIRD-PARTY-NOTICES", withExtension: "txt"),
           let text = try? String(contentsOf: url, encoding: .utf8) {
            o[.credits] = NSAttributedString(string: text, attributes: [
                .font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize), .foregroundColor: NSColor.labelColor,
            ])
        }
        return o
    }
}

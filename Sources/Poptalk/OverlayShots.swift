import AppKit
import PoptalkCore
import SwiftUI

/// The README's overlay screenshots: `Poptalk --render-overlay <dir>` (scripts/overlay-shots.zsh) draws sample
/// states with the real `Capsule` layout, invented text only, as @2x PNGs in light and dark. The glass is a plain
/// rounded fill, since a visual effect view has nothing behind it to blur offscreen.
@MainActor
enum OverlayShots {
    static func render(to dir: URL) throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let edit = samples.first { $0.0 == "edit" }!.1
        let shots = samples.map { s in (s.0, { Capsule.view(s.1) }) }
            + [("compact", { Capsule.pill(Overlay.compactHUD(edit, label: "Corrected", undo: true, vocabulary: false)) })]
        for (name, view) in shots {
            for dark in [false, true] {
                try png(view(), dark: dark).write(to: dir.appendingPathComponent("overlay-\(name)-\(dark ? "dark" : "light").png"))
            }
        }
        for dark in [false, true] {
            try settingsPNG(StatsView(stats: sampleStats, saved: sampleTerms, now: sampleNow) {}, dark: dark)
                .write(to: dir.appendingPathComponent("settings-stats-\(dark ? "dark" : "light").png"))
        }
    }

    /// The Stats tab's sample (#202): invented counts, not anyone's real stats.
    private static let sampleNow = Calendar.current.date(from: DateComponents(year: 2026, month: 12, day: 9, hour: 12))!
    private static let sampleTerms = ["Kubernetes", "Grafana", "Postgres", "Figma", "Terraform", "Jira", "Webpack", "Redis",
                                      "Kotlin", "Vercel", "Sentry", "Datadog"]
    private static var sampleStats: UsageStats {
        let cal = Calendar.current
        let since = cal.date(byAdding: .day, value: -19, to: sampleNow)!
        var s = UsageStats(since: since)
        let daily = [38, 52, 0, 0, 44, 61, 47, 55, 29, 0, 48, 66, 58, 41, 50, 0, 0, 57, 63, 46]  // dictations a day
        for (i, n) in daily.enumerated() where n > 0 {
            let day = UsageStats.day(cal.date(byAdding: .day, value: i, to: since)!)
            s.days[day] = [.dictations: n, .words: n * (8 + i % 5), .fixed: n / 5, .undos: n / 10, .voiceCorrections: n / 13,
                           .redictations: n / 17, .typedFixes: n / 30, .wordsChanged: n * 2 / 5, .voiceEdits: n / 9,
                           .ownTextEdits: n / 40, .offersShown: i % 4 == 0 ? 2 : 1, .offersAccepted: i % 6 == 0 ? 1 : 0,
                           .learnedAdded: i % 7 == 0 ? 1 : 0, .learnedReused: i % 3 == 0 ? 1 : 0]
        }
        for (i, t) in sampleTerms.prefix(8).enumerated() {
            s.terms[t.lowercased()] = .init(uses: 9 - i, lastUsed: sampleNow, fromOffer: i % 3 == 0)
        }
        return s
    }

    /// A Settings tab's SwiftUI `view` on the window background, at 2× its fitting size.
    private static func settingsPNG(_ view: some View, dark: Bool) throws -> Data {
        let appearance = NSAppearance(named: dark ? .darkAqua : .aqua)!
        let host = NSHostingView(rootView: view)
        host.appearance = appearance
        host.setFrameSize(host.fittingSize)
        let window = NSWindow(contentRect: host.bounds, styleMask: .borderless, backing: .buffered, defer: false)
        window.appearance = appearance
        window.backgroundColor = .windowBackgroundColor
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(host.bounds.width * 2), pixelsHigh: Int(host.bounds.height * 2),
                                   bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                   bytesPerRow: 0, bitsPerPixel: 0)!
        rep.size = host.bounds.size
        appearance.performAsCurrentDrawingAppearance {
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
            NSColor.windowBackgroundColor.setFill()
            host.bounds.fill()
            NSGraphicsContext.restoreGraphicsState()
            host.cacheDisplay(in: host.bounds, to: rep)
        }
        guard let data = rep.representation(using: .png, properties: [:]) else { throw CocoaError(.fileWriteUnknown) }
        return data
    }

    private static var samples: [(String, HUD)] {
        let heard = "so for the onboarding guide um I think we should split the setup section into two parts the first part covers installing the app and granting microphone access the second part explains the hotkey uh the live preview and how undo works with a short clip for each then at the end we can add a troubleshooting list maybe five items with the most common permission problems first and a link to the faq for everything else after that we should ask two people who have never used it to follow the guide from scratch and note every place they get stuck we also need new screenshots for the settings window and the release notes should mention the new shortcut too"
        let cleaned = "So for the onboarding guide, I think we should split the setup section into two parts. The first part covers installing the app and granting microphone access. The second part explains the hotkey, the live preview and how undo works, with a short clip for each. Then at the end, we can add a troubleshooting list, maybe 5 items, with the most common permission problems first and a link to the FAQ for everything else. After that, we should ask two people who have never used it to follow the guide from scratch and note every place they get stuck. We also need new screenshots for the settings window, and the release notes should mention the new shortcut too."
        let shown = LivePreview.shown(PipelineResult(outcome: .insert(cleaned, label: "Dictated")), input: heard, selection: nil)
        let picked = "okay so push the fix to the staging branch and ping the sync channel once the build passes"
        let candidates = HypPick.groups([
            HypCandidate(model: "v2", transcript: "okay so push the fix to the staging branch and ping the sink channel once the build passes", picked: false),
            HypCandidate(model: "v3", transcript: picked, picked: true),
            HypCandidate(model: "ultra", transcript: "okay so push the fix to the staging branch and ping the sync channel once the bill passes", picked: false)])
        return [
            ("live", Overlay.recordingHUD(preview: heard + " and then we fix those before the", cleaned: shown, input: heard, note: nil, strip: [])),
            ("details", Overlay.outcomeHUD("Dictated", heard: picked, result: "Okay, so push the fix to the staging branch and ping the sync channel once the build passes.",
                                           edit: false, candidates: candidates, undo: true, vocabulary: nil, strip: [], seconds: 7.5)),
            ("edit", Overlay.outcomeHUD("Corrected", heard: "change Tuesday to Thursday", result: "Let's meet at the cafe on Thursday at ten and go over the budget.",
                                        before: "Let's meet at the cafe on Tuesday at ten and go over the budget.", edit: true, undo: true, vocabulary: nil, strip: [], seconds: 5)),
            ("nearest", Overlay.nearestHUD(Pipeline.notFound, NearestChange(from: "train", to: "bus", text: "The bus leaves at noon."),
                                           heard: "change tram to bus", seconds: 6)),
            ("nearest-three", Overlay.nearestHUD(Pipeline.notFound, NearestChange(from: "train", to: "bus", text: "The bus leaves at noon."),
                                                 others: [NearestChange(from: "train", to: "buzz", text: "The buzz leaves at noon."),
                                                          NearestChange(from: "train", to: "truss", text: "The truss leaves at noon.")],
                                                 heard: "change tram to bus", seconds: 6)),
            ("edit-next", Overlay.outcomeHUD("Corrected", heard: "change tram to bus", result: "The bus leaves at noon.", before: "The train leaves at noon.",
                                             edit: true, undo: true, vocabulary: nil, next: "buzz", strip: [], seconds: 5)),
            ("rewrite", Overlay.outcomeHUD("Edited", heard: "make that shorter and more direct",
                                           result: "Could you review the draft I sent last week? I'd like your thoughts by Friday.",
                                           before: "Hey, just checking in to see if you had a chance to look at the draft I sent over last week. No rush at all, but it would be really great to get your thoughts before Friday if at all possible.",
                                           edit: true, undo: true, vocabulary: nil, strip: [], seconds: 5)),
            ("offer", Overlay.outcomeHUD("Dictated", heard: "the query runs on post grass not the old cache", result: "The query runs on Postgres, not the old cache.",
                                         edit: false, undo: true, vocabulary: "Postgres", strip: [], seconds: 5)),
        ]
    }

    /// Clear space around the panel, for its shadow.
    private static let margin: CGFloat = 16

    /// `view` on a rounded panel with a soft shadow, at 2× its size.
    private static func png(_ view: NSView, dark: Bool) throws -> Data {
        let appearance = NSAppearance(named: dark ? .darkAqua : .aqua)!
        let size = view.frame.size
        let root = Panel(frame: NSRect(x: 0, y: 0, width: size.width + 2 * margin, height: size.height + 2 * margin))
        root.radius = size.height <= Capsule.pillHeight ? size.height / 2 : Capsule.radius
        root.appearance = appearance
        view.setFrameOrigin(NSPoint(x: margin, y: margin))
        root.addSubview(view)
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(root.bounds.width * 2), pixelsHigh: Int(root.bounds.height * 2),
                                   bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                   bytesPerRow: 0, bitsPerPixel: 0)!
        rep.size = root.bounds.size
        appearance.performAsCurrentDrawingAppearance { root.cacheDisplay(in: root.bounds, to: rep) }
        guard let data = rep.representation(using: .png, properties: [:]) else { throw CocoaError(.fileWriteUnknown) }
        return data
    }

    /// The overlay's panel, as `Overlay`'s glass or HUD material looks over a plain window.
    private final class Panel: NSView {
        var radius = Capsule.radius
        override func draw(_ dirtyRect: NSRect) {
            let dark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            let path = NSBezierPath(roundedRect: bounds.insetBy(dx: margin, dy: margin), xRadius: radius, yRadius: radius)
            NSGraphicsContext.saveGraphicsState()
            let shadow = NSShadow()
            (shadow.shadowBlurRadius, shadow.shadowOffset) = (12, NSSize(width: 0, height: -3))
            shadow.shadowColor = .black.withAlphaComponent(dark ? 0.5 : 0.18)
            shadow.set()
            (dark ? NSColor(white: 0.17, alpha: 1) : NSColor(white: 0.98, alpha: 1)).setFill()
            path.fill()
            NSGraphicsContext.restoreGraphicsState()
            NSColor.separatorColor.setStroke()
            path.lineWidth = 0.5
            path.stroke()
        }
    }
}

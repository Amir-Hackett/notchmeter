import AppKit
import SwiftUI

/// An optional status item: the Options menu one click away (Quit, Settings, Open panel) for VoiceOver's VO-M-M
/// and for a Mac whose panel cannot be shown beside a notch, with an optional pin of the chosen tools' two ring
/// figures, as text ("14% · 4%") or as a glyph of up to four mini bars. Off by default on a notched Mac, because
/// taking no menu bar space is the point.
@MainActor
final class MenuBarItem {
    private let item: NSStatusItem
    private let menu: OptionsMenu
    private let store: UsageStore
    private let prefs: Preferences

    init(store: UsageStore, prefs: Preferences, actions: NotchActions) {
        self.store = store
        self.prefs = prefs
        menu = OptionsMenu(prefs: prefs, actions: actions, includesOpenPanel: true)
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = item.button {
            button.image = Self.icon()
            button.imagePosition = .imageLeading
            button.setAccessibilityLabel(AppInfo.name)
        }
        item.menu = menu.build()
        update(captured: store.hidesFigures)
        observe()
    }

    func remove() {
        NSStatusBar.system.removeStatusItem(item)
    }

    /// The status item's own glyph, and the one place the pin says what an assistant is asking of the user: a
    /// raised hand while one waits, a tick while one has just finished, the gauge otherwise. A symbol rather than a
    /// colour, because the image stays a template and so keeps following the menu bar's own appearance, and because
    /// an icon that changed colour for ninety seconds would look like a fault rather than a message. The `bars`
    /// style replaces this image with the meters' glyph, which fills its 22 × 16 edge to edge and has no room for a
    /// second claim; there the tooltip and the VoiceOver value carry it — unless there is no meter to draw, in which
    /// case `glyph` hands this image back (see there).
    nonisolated static func icon(signal: ToolSignal? = nil) -> NSImage? {
        let image = NSImage(systemSymbolName: signal?.symbolName ?? "gauge.with.dots.needle.33percent",
                            accessibilityDescription: signal?.spokenText ?? AppInfo.name)
        image?.isTemplate = true
        return image
    }

    /// The text style's glyph: the raised hand while an assistant waits, and nothing otherwise, because the
    /// figures beside it already name the item. Pure so the rule is testable without a status item.
    nonisolated static func textIcon(signal: ToolSignal?) -> NSImage? {
        guard case .waiting = signal else { return nil }
        return icon(signal: signal)
    }

    /// The drawn styles' image: the meters' glyph for the windows there are, and the gauge when there are none.
    ///
    /// `update` guards only that some pinned tool has a reading, not that the reading has a window left to show,
    /// and `prefs.ringWindows(of:)` returned `[]` once the user had hidden every window of a tool in Settings — there
    /// was no floor on the Hide checkboxes until 0.6.0 (WindowFloor), which is the root this fallback stood in for;
    /// it stays because a reading with no windows at all still lands here. The `.text` style already degrades to
    /// `CompactLabel.noLimit`'s "–"; the
    /// three drawn styles cannot, because `MenuBarGlyphs` strokes everything, the quarter-strength track included,
    /// inside a loop over the windows. Drawn from an empty array that is a transparent image, and `isTinted([])` is
    /// false, so it was installed as a template: a blank, still-clickable 13 pt gap in the menu bar (8 pt for dots,
    /// 22 pt for bars) with the title cleared, no hint that the app was running and no hint where its menu was.
    /// Falling back to the gauge also puts the raised hand and the tick back within reach, which the glyph has no
    /// room for. Static and pure so the rule is testable without a status item.
    nonisolated static func glyph(windows: [LimitWindow], style: MenuBarStyle, tint: MenuBarTint, custom: NSColor,
                      signal: ToolSignal? = nil, now: Date = Date()) -> NSImage? {
        guard !windows.isEmpty else { return icon(signal: signal) }
        return switch style {
        case .rings: MenuBarGlyphs.rings(windows: windows, tint: tint, custom: custom, now: now)
        case .dots: MenuBarGlyphs.dots(windows: windows, tint: tint, custom: custom, now: now)
        case .bars, .text: MenuBarGlyphs.bars(windows: windows, tint: tint, custom: custom, now: now)
        }
    }

    /// The pinned tools, in the user's order: the chosen set when any of them is visible, else the first visible tool.
    nonisolated static func pinnedTools(visible: [ToolID], chosen: Set<ToolID>) -> [ToolID] {
        let picked = visible.filter(chosen.contains)
        return picked.isEmpty ? Array(visible.prefix(1)) : picked
    }

    /// The tools the glyph is allowed to speak for, which is not the same set the figures are drawn from.
    ///
    /// With the pin on, the user named the assistants the menu bar reports and the glyph rides beside their
    /// figures. With the pin off there is no such choice to honour — and `pinnedTools`' fallback to the first
    /// visible tool is a device for having something to measure, not a preference anyone expressed. Reading the
    /// signal from that fallback made the glyph report whichever assistant happened to sit first in the Assistants
    /// order: on a Mac with no notch the menu bar item is on by default and the pin is off by default, so dragging
    /// Codex above Claude left the rings beside the notch lighting up while the glyph stayed a gauge and
    /// VoiceOver's value stayed empty. That is the one surface a screen-reader user has, and it was silent in the
    /// shipping default for every order but one.
    nonisolated static func signallingTools(visible: [ToolID], pinned: Bool, chosen: Set<ToolID>) -> [ToolID] {
        pinned ? pinnedTools(visible: visible, chosen: chosen) : visible
    }

    /// "14% · 4% | 61% · 12%": each pinned tool's two figures, tools separated by a bar.
    nonisolated static func label(readings: [(windows: [LimitWindow], display: UsageDisplay)], spend: SpendFigure = .dollars, countdown: Bool,
                                  now: Date = Date()) -> String {
        readings.map { CompactLabel.text(for: $0.windows, display: $0.display, spend: spend, countdown: countdown, now: now) }.joined(separator: " | ")
    }

    /// The pin: hidden while the screen is shared, and so is the signal. The privacy setting's whole promise is
    /// that the menu bar stops telling the room about this Mac, and "someone is waiting on you" is a thing about
    /// this Mac; the rings beside the notch keep their own mark through a capture, as they always have, because
    /// the mark carries no figure.
    ///
    /// `captured` has no default any more. It had one, and `observe`'s callback took it — so every hook event and
    /// every thirty-second sweep repainted the figures, the glyph and the tooltip over a capture that had already
    /// hidden them, several times a minute while an assistant worked. There is one answer to this question in the
    /// app and every caller now has to say it out loud.
    ///
    /// Every branch below sets the accessibility value, including the two that return early, and sets it even when
    /// there is nothing to say so that a later pass clears what an earlier one left. The two early returns are the
    /// default configuration — the pin is off on a notched Mac — and they used to set only the image and the
    /// tooltip: `init`'s `setAccessibilityLabel` overrides the description the symbol carries, so a sighted reader
    /// saw a raised hand or a tick and VoiceOver read "Notchmeter" and stopped. That is the one surface where the
    /// state rested on something a screen reader could not reach, against both the "five surfaces read one answer"
    /// promise and this repo's rule that shape and colour are never a state's only carriers.
    func update(captured: Bool) {
        // Not while the user is in the menu: `build()` returns a new NSMenu every call, and assigning one while
        // AppKit is tracking the old one closes it and its open submenu under the pointer. The menu the user is
        // holding open cannot have gone stale in the seconds they have had it, and it is rebuilt on the next
        // change after they let it go.
        if !menu.isOpen { item.menu = menu.build() }
        guard let button = item.button else { return }
        let tools = Self.pinnedTools(visible: store.visibleTools, chosen: prefs.menuBarPinnedTools)
        // Found before the pin guard on purpose, and over its own set of tools: the state is not a usage figure, so
        // the pin being off has nothing to withhold. It says an assistant wants an answer, not what anything cost.
        let signalled = captured ? nil : store.strongestSignal(
            among: Self.signallingTools(visible: store.visibleTools, pinned: prefs.menuBarPin, chosen: prefs.menuBarPinnedTools))
        let signalLine = signalled.map { Self.signalTooltip(tool: $0.tool, signal: $0.signal) }
        guard prefs.menuBarPin, !captured else {
            button.title = ""
            button.image = Self.icon(signal: signalled?.signal)
            button.toolTip = signalLine ?? AppInfo.name
            button.setAccessibilityValue(signalled?.signal.spokenText)
            return
        }
        let readings = tools.compactMap { tool -> (windows: [LimitWindow], display: UsageDisplay)? in
            guard let reading = store.ringReading(tool) else { return nil }
            return (prefs.ringWindows(of: reading), prefs.usageDisplay)
        }
        // What the item writes as text: a hidden window keeps its place in the glyph and the tooltip and loses its
        // figure (Preferences.figureWindows). The text style draws no ring, so there it keeps one figure at least.
        let written = tools.compactMap { tool -> (windows: [LimitWindow], display: UsageDisplay)? in
            guard let reading = store.ringReading(tool) else { return nil }
            let figures = prefs.figureWindows(of: reading, ringsDrawn: prefs.menuBarStyle != .text)
            // Left out only where every ring window is hidden; a reading with no window at all still writes "—".
            return figures.isEmpty && !reading.windows.isEmpty ? nil : (figures, prefs.usageDisplay)
        }
        guard !readings.isEmpty else {
            button.title = ""
            button.image = Self.icon(signal: signalled?.signal)
            button.toolTip = signalLine ?? AppInfo.name
            button.setAccessibilityValue(signalled?.signal.spokenText)
            return
        }
        switch prefs.menuBarStyle {
        case .text:
            // The figures say what the item is, so the glyph only earns its place when there is something to act
            // on: the raised hand while an assistant waits. No gauge beside the numbers, and no tick after a finish.
            let image = Self.textIcon(signal: signalled?.signal)
            button.image = image
            button.title = (image == nil ? "" : " ") + Self.label(readings: written, spend: prefs.spendFigure, countdown: prefs.showResetCountdown)
            button.font = NSFont.monospacedDigitSystemFont(ofSize: NSFont.systemFontSize(for: .small), weight: .medium)
        case .bars, .rings, .dots:
            button.title = ""
            button.image = Self.glyph(windows: Array(readings.flatMap(\.windows).prefix(4)), style: prefs.menuBarStyle,
                                      tint: prefs.menuBarTint, custom: HexColour.colour(prefs.menuBarTintHex), signal: signalled?.signal)
        }
        button.setAccessibilityValue([signalled?.signal.spokenText, Self.label(readings: written, spend: prefs.spendFigure, countdown: prefs.showResetCountdown)]
            .compactMap { $0 }.joined(separator: ", "))
        button.toolTip = [signalLine, Self.tooltip(readings: written, prefs: prefs)].compactMap { $0 }.joined(separator: "\n")
    }

    private func observe() {
        withObservationTracking {
            // `store.sessions` and nothing finer: without it the glyph would only change on the next reading,
            // which is minutes away. `store.attendedAt` is tracked alongside it because a look at the rings
            // releases a finish and nothing else publishes when it does: without it this item kept the tick and
            // the "finished a 12m turn" tooltip for the rest of the ninety-second hold, while the ring the user
            // had just looked at was already plain. Five surfaces read one answer, and one of them lagging the
            // others by a minute and a half is the contradiction that promise exists to rule out. `attendedAt`
            // costs at most one extra pass per turn — `wakeFromIdle` writes the date only while a finish is
            // actually lit — and `store.sessions` publishes only when a session actually changes: until 0.5.0 the
            // thirty-second sweep in `UsageStore` called `sessions.expire` in place, and a mutating call through
            // `@Observable` publishes whether or not it changed anything, which was a rebuilt NSMenu twice a minute
            // with nothing running. `UsageStore.sweepSessions` now copies, expires and compares before it writes,
            // so an idle Mac costs this item nothing; the `isOpen` guard above still keeps a real change off the
            // menu the user is holding open. `prefs.signalRings`
            // is deliberately absent: it decides whether the rings beside the notch take the state colour, and this
            // item's glyph carries the state whatever it says, so tracking it bought a repaint and a rebuilt NSMenu
            // every time the toggle moved and changed nothing here.
            _ = (store.accounts, store.accountStatuses, prefs.accounts)
            _ = (store.statuses, store.sessions, store.attendedAt, prefs.menuBarPin, prefs.menuBarPinnedTools, prefs.menuBarStyle, prefs.menuBarTint, prefs.menuBarTintHex,
                 prefs.usageDisplay, prefs.spendFigure, prefs.toolOrder,
                 prefs.ringWindows, prefs.showResetCountdown, prefs.hiddenWindows, prefs.revealedWindows)
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.update(captured: self.store.hidesFigures)
                self.observe()
            }
        }
    }
}

extension MenuBarItem {
    /// What hovering the icon says: every shown window in the reader's own settings — used or left, countdown or
    /// exact time — and, when a bar has taken colour, the reason it did, since the tint carries meaning the icon
    /// alone cannot explain.
    static func tooltip(readings: [(windows: [LimitWindow], display: UsageDisplay)], prefs: Preferences,
                        now: Date = Date()) -> String {
        var lines: [String] = []
        let windows = readings.flatMap(\.windows)
        for window in windows {
            let figure = prefs.usageLine(for: window) ?? "—"
            let reset = prefs.resetLine(for: window, now: now)
            lines.append(reset.isEmpty ? "\(window.label): \(figure)" : "\(window.label): \(figure) · \(reset)")
        }
        switch windows.map({ Pace.status(for: $0, now: now) }) {
        case let paces where paces.contains(.behind):
            lines.append(L("Coloured because a window is behind its pace."))
        case let paces where paces.contains(.onTrack):
            lines.append(L("Coloured because a window is close to its pace."))
        default:
            break
        }
        return lines.isEmpty ? AppInfo.name : lines.joined(separator: "\n")
    }

    /// The line above the figures while an assistant is asking something of the reader. The tooltip already exists
    /// to explain a tint the glyph cannot; a state makes that job twice as necessary, since the icon can say that
    /// something is being asked of you but not which assistant, or what it wants. It is also the only place the
    /// `bars` style can say it at all.
    static func signalTooltip(tool: ToolID, signal: ToolSignal) -> String {
        switch signal {
        case .waiting: L("%@ is waiting for your input.", tool.productName)
        case .finished(let turn): L("%1$@ finished a %2$@ turn.", tool.productName, ResetText.duration(turn))
        }
    }
}

/// Up to four mini bars in an 18 pt glyph: a template image (so it follows the menu bar's appearance) while every
/// bar is on pace, and a colour-carrying one (orange for on track, vermillion for behind) when one is not, the
/// same rule the rings use.
/// The drawn icon styles: mini bars, rings of the same shape as the ones beside the notch, or dots that carry the
/// pace and nothing else. Every one of them is drawn rather than composed from SF Symbols, because the figure each
/// carries is a fraction and no symbol holds one.
enum MenuBarGlyphs {
    static let size = NSSize(width: 22, height: 16)
    static let height: CGFloat = 16

    /// A ring or a dot per window, laid out along the bar; bars share one fixed width whatever the count.
    static func size(count: Int, diameter: CGFloat, gap: CGFloat) -> NSSize {
        let count = CGFloat(max(1, count))
        return NSSize(width: count * diameter + (count - 1) * gap, height: height)
    }

    /// What one bar is filled with. A window that is ahead of its pace, or has no pace to be read against, has no
    /// colour of its own and takes the menu bar's own foreground colour: `labelColor` on either side of a theme.
    ///
    /// Black was right here only while the image was a template, where nothing but the alpha channel is read and
    /// the system paints the mask in the menu bar's colour. One bar being tinted takes the whole image out of
    /// template mode — the tint is the point, and a template would throw it away — and every quiet bar beside it
    /// was then painted literal black on a dark menu bar: a black square that reads as a bar with no meaning.
    /// The pace colours are the app's own (`Palette`), so the bars, the rings and the pace notes say one thing.
    static func fill(for pace: Pace.Status?, tint: MenuBarTint = .pace, custom: NSColor = .labelColor) -> NSColor {
        switch tint {
        case .monochrome: return .labelColor
        case .custom: return custom
        case .pace: break
        }
        switch pace {
        case .behind: return NSColor(Palette.danger)
        case .onTrack: return NSColor(Palette.warn)
        default: return .labelColor
        }
    }

    /// Whether the drawn image carries a colour of its own. A template is painted by macOS in the menu bar's
    /// colour — inverted highlight and all — which is right for anything monochrome and throws away a tint, so an
    /// image only stops being one when there is a tint in it to keep.
    static func isTinted(_ paces: [Pace.Status?], tint: MenuBarTint) -> Bool {
        switch tint {
        case .monochrome: false
        case .custom: true
        case .pace: paces.contains { $0 == .onTrack || $0 == .behind }
        }
    }

    /// One pixel of a drawn bar image, for the test that the quiet bar is not black on a dark menu bar. Drawing
    /// the image is the only way to read what a bar is actually filled with: the fill is chosen inside a drawing
    /// handler and resolved against whatever appearance is current when it runs.
    static func sample(_ image: NSImage, at point: NSPoint) -> NSColor? {
        guard let representation = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width), pixelsHigh: Int(size.height),
                                                    bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                                    colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
              let context = NSGraphicsContext(bitmapImageRep: representation) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        image.draw(in: NSRect(origin: .zero, size: size))
        NSGraphicsContext.restoreGraphicsState()
        return representation.colorAt(x: Int(point.x), y: Int(size.height - point.y))
    }

    static func bars(windows: [LimitWindow], tint: MenuBarTint = .pace, custom: NSColor = .labelColor, now: Date = Date()) -> NSImage {
        let paces = windows.map { Pace.status(for: $0, now: now) }
        let tinted = isTinted(paces, tint: tint)
        let image = NSImage(size: size, flipped: false) { rect in
            let count = max(1, windows.count)
            let gap: CGFloat = 2
            let width = (rect.width - gap * CGFloat(count - 1)) / CGFloat(count)
            for (index, window) in windows.enumerated() {
                let x = CGFloat(index) * (width + gap)
                let track = NSBezierPath(roundedRect: NSRect(x: x, y: 1, width: width, height: rect.height - 2), xRadius: 1.5, yRadius: 1.5)
                // The track is the same colour at a quarter strength: a hollow bar on a dark menu bar and on a
                // light one, rather than a shadow that only shows up on one of them.
                NSColor.labelColor.withAlphaComponent(0.25).setFill()
                track.fill()
                let fraction = CGFloat(min(1, max(0.06, window.usedFraction ?? 0)))
                let fill = NSBezierPath(roundedRect: NSRect(x: x, y: 1, width: width, height: (rect.height - 2) * fraction), xRadius: 1.5, yRadius: 1.5)
                Self.fill(for: paces[index], tint: tint, custom: custom).setFill()
                fill.fill()
            }
            return true
        }
        image.isTemplate = !tinted
        image.accessibilityDescription = AppInfo.name
        return image
    }

    static let ringDiameter: CGFloat = 13
    static let ringWidth: CGFloat = 2.5
    static let dotDiameter: CGFloat = 8
    static let glyphGap: CGFloat = 3

    /// One ring per window, the shape the readouts beside the notch already use, at menu bar size. The sweep is
    /// the fraction used, clockwise from the top, over a track of the same colour at a quarter strength.
    static func rings(windows: [LimitWindow], tint: MenuBarTint = .pace, custom: NSColor = .labelColor, now: Date = Date()) -> NSImage {
        let paces = windows.map { Pace.status(for: $0, now: now) }
        let tinted = isTinted(paces, tint: tint)
        let size = size(count: windows.count, diameter: ringDiameter, gap: glyphGap)
        let image = NSImage(size: size, flipped: false) { rect in
            for (index, window) in windows.enumerated() {
                let centre = NSPoint(x: CGFloat(index) * (ringDiameter + glyphGap) + ringDiameter / 2, y: rect.midY)
                let radius = (ringDiameter - ringWidth) / 2
                let track = NSBezierPath()
                track.appendArc(withCenter: centre, radius: radius, startAngle: 0, endAngle: 360)
                track.lineWidth = ringWidth
                NSColor.labelColor.withAlphaComponent(0.25).setStroke()
                track.stroke()
                let fraction = CGFloat(min(1, max(0.02, window.usedFraction ?? 0)))
                let sweep = NSBezierPath()
                sweep.appendArc(withCenter: centre, radius: radius, startAngle: 90, endAngle: 90 - 360 * fraction, clockwise: true)
                sweep.lineWidth = ringWidth
                sweep.lineCapStyle = .round
                fill(for: paces[index], tint: tint, custom: custom).setStroke()
                sweep.stroke()
            }
            return true
        }
        image.isTemplate = !tinted
        image.accessibilityDescription = AppInfo.name
        return image
    }

    /// One dot per window, carrying the pace and nothing else: the quietest of the three, for a menu bar where a
    /// figure is one thing too many. It goes from the foreground colour to amber to vermillion and back, so the
    /// only time it asks for anything is the time something is running out.
    static func dots(windows: [LimitWindow], tint: MenuBarTint = .pace, custom: NSColor = .labelColor, now: Date = Date()) -> NSImage {
        let paces = windows.map { Pace.status(for: $0, now: now) }
        let tinted = isTinted(paces, tint: tint)
        let size = size(count: windows.count, diameter: dotDiameter, gap: glyphGap)
        let image = NSImage(size: size, flipped: false) { rect in
            for index in windows.indices {
                let box = NSRect(x: CGFloat(index) * (dotDiameter + glyphGap), y: rect.midY - dotDiameter / 2,
                                 width: dotDiameter, height: dotDiameter)
                let quiet = tint == .pace && paces[index] != .onTrack && paces[index] != .behind
                fill(for: paces[index], tint: tint, custom: custom).withAlphaComponent(quiet ? 0.45 : 1).setFill()
                NSBezierPath(ovalIn: box).fill()
            }
            return true
        }
        image.isTemplate = !tinted
        image.accessibilityDescription = AppInfo.name
        return image
    }
}

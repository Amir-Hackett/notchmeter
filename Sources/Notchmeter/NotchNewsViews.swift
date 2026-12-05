import AppKit
import Observation
import SwiftUI

// MARK: - The peek

/// One side of the notch's share of a peek (NotchPeek.Layout): the assistant's symbol and the reason's, with the
/// headline in Full ("Claude Code finished"), on the left of the notch; the session's name on the right.
///
/// The width is worked out here and set as a fixed frame rather than left to a `maxWidth`. DynamicNotchKit lays
/// the compact halves out at their ideal size (`fixedSize`), and a text proposed no width draws whole whatever
/// frame is round it; a fixed frame is what makes a long name truncate inside the room the window leaves instead
/// of running on past its edge, where it is cut square (NotchPeek.windowRoom).
///
/// The name is in the text colour and cut at its end, so what is left reads as the start of a name
/// ("storefront-checko…"); the assistant's symbol is in the assistant's colour.
struct NotchPeekHalf: View {
    let news: NotchNews
    let words: NotchNews.Words
    let style: NotchNewsStyle
    let parts: [NotchPeek.Part]
    let room: CGFloat
    let side: NotchCompactView.Side
    /// Whether a name too long for its half scrolls through (Preferences.scrollsLongNames).
    var scrolls = true

    static let fontSize: CGFloat = 11
    static let symbolSize: CGFloat = 10
    static let spacing: CGFloat = 4
    static let padding: CGFloat = 6

    var body: some View {
        HStack(spacing: Self.spacing) {
            ForEach(Array(parts.enumerated()), id: \.offset) { _, part in
                switch part {
                case .tool:
                    Image(systemName: words.toolSymbol)
                        .font(.system(size: Self.symbolSize, weight: .semibold))
                        .foregroundStyle(news.tool.color)
                case .name:
                    // Alone in its half, so its room is the half less the padding.
                    MarqueeName(text: words.name ?? "", room: Self.width(parts: parts, words: words, style: style, room: room) - 2 * Self.padding,
                                start: news.at, scrolls: scrolls)
                case .reason:
                    Image(systemName: words.reasonSymbol)
                        .font(.system(size: Self.symbolSize, weight: .semibold))
                        .foregroundStyle(Self.reasonColour(news.reason, contrast: AccessibilityDisplay.shared.contrast))
                    let label = Self.label(words, style: style)
                    if !label.isEmpty {
                        Text(verbatim: label)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
            }
        }
        .font(.system(size: Self.fontSize, weight: .semibold, design: .rounded))
        .foregroundStyle(.white)
        .padding(.horizontal, Self.padding)
        .frame(width: Self.width(parts: parts, words: words, style: style, room: room), alignment: side == .leading ? .trailing : .leading)
        .environment(\.layoutDirection, .leftToRight)
    }

    /// The reason's symbol takes the colour the rings take for it — blue for a wait, white for a finish — lifted
    /// under Increase Contrast, where Palette.calm on black is too dark to read at ten points. The symbol's shape
    /// and the words beside it carry the reason either way.
    static func reasonColour(_ reason: NotchNews.Reason, contrast: Bool) -> Color {
        guard reason.isWait else { return .white }
        return contrast ? Color(red: 0.55, green: 0.78, blue: 1) : Color(red: 0.34, green: 0.62, blue: 0.95)
    }

    /// What the reason's half says beside its symbol: in Full the headline; in Compact nothing while the name on
    /// the other side says the rest, the symbols carrying who and what, and the reason's own word when there is no
    /// name to say it.
    static func label(_ words: NotchNews.Words, style: NotchNewsStyle) -> String {
        switch style {
        case .full: words.headline
        case .compact: words.name == nil ? words.reason : ""
        }
    }

    /// What the half needs for its parts, no more than the room it has.
    static func width(parts: [NotchPeek.Part], words: NotchNews.Words, style: NotchNewsStyle, room: CGFloat) -> CGFloat {
        min(needed(parts: parts, words: words, style: style), room)
    }

    /// What a half holding `parts` needs to draw them whole.
    static func needed(parts: [NotchPeek.Part], words: NotchNews.Words, style: NotchNewsStyle) -> CGFloat {
        var total = 2 * padding
        for (index, part) in parts.enumerated() {
            if index > 0 { total += spacing }
            switch part {
            case .tool: total += symbolWidth(words.toolSymbol)
            case .name: total += textWidth(words.name ?? "")
            case .reason:
                total += symbolWidth(words.reasonSymbol)
                let label = label(words, style: style)
                if !label.isEmpty { total += spacing + textWidth(label) }
            }
        }
        return ceil(total)
    }

    /// The peek's layout for `words` in `room`, measured in the strip's font.
    static func layout(words: NotchNews.Words, style: NotchNewsStyle, room: NotchPeek.Room) -> NotchPeek.Layout {
        NotchPeek.layout(room: room, hasName: words.name != nil) { needed(parts: $0, words: words, style: style) }
    }

    /// A symbol's width at the size and weight the half draws it, as AppKit sets it. A flat `symbolSize + 2` held for
    /// most of them but not for Codex's `</>`, half as wide again, and "Codex finished" was cut to "Codex finish…" in a
    /// room "Cursor finished" fitted (2026-10-03).
    static func symbolWidth(_ name: String) -> CGFloat {
        let configuration = NSImage.SymbolConfiguration(pointSize: symbolSize, weight: .semibold)
        guard let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(configuration) else {
            return symbolSize + 2
        }
        return max(symbolSize + 2, ceil(image.size.width) + 1)
    }

    /// The rounded semibold the half draws in, measured the way AppKit sets it.
    static func textWidth(_ text: String) -> CGFloat {
        let base = NSFont.systemFont(ofSize: fontSize, weight: .semibold)
        let font = base.fontDescriptor.withDesign(.rounded).flatMap { NSFont(descriptor: $0, size: fontSize) } ?? base
        return ceil((text as NSString).size(withAttributes: [.font: font]).width) + 1
    }
}

/// The session's name in its half of the strip, scrolled through when it is longer than the half (Marquee). The text
/// is laid out as wide as the scroll needs, cut with an ellipsis beyond what the time can show, moved left by the
/// scroll's offset and clipped to the half, with its edges fading where text runs on past them.
struct MarqueeName: View {
    let text: String
    /// The width the name has: its half less the half's padding.
    let room: CGFloat
    /// When the news began, which the scroll is timed from.
    let start: Date
    /// Whether it scrolls at all (Preferences.scrollsLongNames); off, a long name ends in an ellipsis.
    let scrolls: Bool
    /// A fixed moment into the scroll, for a still of it (`--render-assets`); nil runs on the clock.
    @Environment(\.marqueeElapsed) private var frozen

    var body: some View {
        let overflow = NotchPeekHalf.textWidth(text) - room
        let base = NotchNews.shownFor(motionReduced: AccessibilityDisplay.shared.motionReduced)
        let shown = Marquee.shown(overflow: overflow, base: base, scrolls: true)
        let travel = Marquee.travel(overflow: overflow, shown: shown)
        if travel < 1 || (frozen == nil && !scrolls) {
            Text(verbatim: text).lineLimit(1).truncationMode(.tail)
        } else if let frozen {
            line(offset: Marquee.offset(elapsed: frozen, overflow: overflow, shown: shown), travel: travel)
        } else {
            TimelineView(.animation(minimumInterval: 1.0 / 30)) { context in
                line(offset: Marquee.offset(elapsed: context.date.timeIntervalSince(start), overflow: overflow, shown: shown), travel: travel)
            }
        }
    }

    private func line(offset: CGFloat, travel: CGFloat) -> some View {
        let fade = min(8, room / 4) / max(1, room)
        return Text(verbatim: text)
            .lineLimit(1)
            .truncationMode(.tail)
            .frame(width: room + travel, alignment: .leading)
            .offset(x: -offset)
            .frame(width: room, alignment: .leading)
            .clipped()
            .mask {
                LinearGradient(stops: [.init(color: offset > 0.5 ? .clear : .black, location: 0),
                                       .init(color: .black, location: fade),
                                       .init(color: .black, location: 1 - fade),
                                       .init(color: offset < travel - 0.5 ? .clear : .black, location: 1)],
                               startPoint: .leading, endPoint: .trailing)
            }
    }
}

private struct MarqueeElapsedKey: EnvironmentKey {
    static let defaultValue: TimeInterval? = nil
}

extension EnvironmentValues {
    var marqueeElapsed: TimeInterval? {
        get { self[MarqueeElapsedKey.self] }
        set { self[MarqueeElapsedKey.self] = newValue }
    }
}

/// Tells VoiceOver about news the notch is showing, since a light and two words that come and go are otherwise
/// lost on a listener. High priority, the level macOS gives an announcement that should interrupt what is
/// being read: a session is blocked on the user, or has just finished.
@MainActor
enum NotchNewsAnnouncer {
    static func post(_ words: NotchNews.Words) {
        NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
                             userInfo: [.announcement: words.spoken, .priority: NSAccessibilityPriorityLevel.high.rawValue])
    }
}

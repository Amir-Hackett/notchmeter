import SwiftUI

/// The one time the app asks for a star on GitHub: a line at the foot of the open panel, on the first opening at
/// least a day after a request was first answered from the notch.
///
/// That answer is the signal because it is the one thing here nobody does by accident: a reading arrives whether or
/// not anybody looks at it, but a permission allowed from the notch is the app doing what it was installed for. The
/// day in between is what keeps the ask off a new install's first day, with no install date to keep: nothing can be
/// answered before the app is here.
///
/// It is asked once. The opening that shows it spends it, whatever comes of it, so there is no reminder and nothing
/// to switch off; Settings › About keeps the same link for good. It sends nothing and counts nothing: a click opens
/// the repository's page in the browser, and the app never learns whether a star was given.
enum StarAsk {
    static let wait: TimeInterval = 24 * 3600

    /// `answered` is when a request was first answered from the notch. `busy` is anything on the panel that is
    /// waiting on the reader, and `hidden` a screen that is being shared, which is looked into only once the rest has
    /// said yes.
    static func due(answered: Date?, asked: Bool, busy: Bool, hidden: @autoclosure () -> Bool, now: Date) -> Bool {
        guard let answered, !asked, !busy, now.timeIntervalSince(answered) >= wait else { return false }
        return !hidden()
    }

    /// Only an opening the reader made is asked on. Always open puts the panel up by itself, at launch and after every
    /// change to a setting, and a notice, a card or a glance is the app's own doing.
    static func mayAsk(on cause: PanelCause) -> Bool {
        switch cause {
        case .dwell, .click, .swipe, .hotkey: true
        default: false
        }
    }
}

/// The ask as the panel draws it: a caption, a link and a cross, in the quiet type of the lines around it.
struct StarAskLine: View {
    let open: () -> Void
    let dismiss: () -> Void

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(L("%@ is free and open source. A star on GitHub helps other people find it.", AppInfo.name))
                .modifier(Caption())
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Button(L("Star on GitHub"), action: open)
                .buttonStyle(.link)
                .font(.caption2)
                .fixedSize()
            Button(action: dismiss) {
                Image(systemName: "xmark").font(.caption2).foregroundStyle(Ink.secondary)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(L("Close"))
            .accessibilityLabel(L("Close"))
        }
        .padding(.top, 8)
        .accessibilityElement(children: .contain)
    }
}

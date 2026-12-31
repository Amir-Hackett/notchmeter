import Foundation
import Testing
@testable import Notchmeter

/// The one ask for a star (StarAsk.swift): a day after the first request answered from the notch, once ever, and
/// never beside something that is waiting on the reader.
@MainActor @Suite struct StarAskRules {
    init() { Localization.use(language: "en") }

    let day: TimeInterval = 24 * 3600
    let panel = UUID()

    func withStore(_ name: String, _ body: @MainActor (UsageStore, UserDefaults, String) async throws -> Void) async throws {
        let suite = "NotchmeterTests.StarAsk.\(name)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = UsageStore(prefs: Preferences(defaults: defaults), providers: [], cache: ReadingCache(defaults: defaults), defaults: defaults,
                               drainLog: nil, reportFile: nil)
        store.screenIsShared = { false }
        try await body(store, defaults, suite)
    }

    /// Puts a request on the notch and gives `decision` for it.
    func answer(_ store: UsageStore, _ decision: Decision, now: Date) throws {
        let (reply, peer) = try StoreDecisions.pair()
        defer { close(peer) }
        store.hookReceived(HookSocketDecisions.request("r1"), now: now, reply: reply)
        store.decide("r1", decision, now: now)
    }

    @Test func itWaitsForAnAnswerAndThenADay() {
        let now = Date()
        func due(answered: Date?, asked: Bool = false, busy: Bool = false, hidden: Bool = false) -> Bool {
            StarAsk.due(answered: answered, asked: asked, busy: busy, hidden: hidden, now: now)
        }
        #expect(!due(answered: nil), "someone who has never answered from the notch is never asked")
        #expect(!due(answered: now.addingTimeInterval(-day + 60)))
        #expect(due(answered: now.addingTimeInterval(-day)))
        #expect(!due(answered: now.addingTimeInterval(-day), asked: true))
        #expect(!due(answered: now.addingTimeInterval(-day), busy: true))
        #expect(!due(answered: now.addingTimeInterval(-day), hidden: true))
    }

    @Test func onlyAnAnswerThatReachedTheAssistantCounts() async throws {
        try await withStore("signal") { store, _, _ in
            let now = Date()
            try answer(store, .pass, now: now)
            #expect(store.prefs.firstAnswerAt == nil, "handing a request back is not answering it")
            store.decide("nobody", .allow, now: now)
            #expect(store.prefs.firstAnswerAt == nil)
            try answer(store, .allow, now: now)
            #expect(store.prefs.firstAnswerAt == now)
            try answer(store, .deny(message: nil), now: now.addingTimeInterval(60))
            #expect(store.prefs.firstAnswerAt == now, "the first one is the one that counts")
        }
    }

    @Test func oneOpeningShowsItAndNoOtherEverDoes() async throws {
        try await withStore("once") { store, defaults, suite in
            store.prefs.firstAnswerAt = Date().addingTimeInterval(-2 * day)
            store.panelOpens(panel, cause: .click)
            #expect(store.showsStarAsk(on: panel))
            store.panelClosed(panel)
            #expect(!store.showsStarAsk(on: panel))
            store.panelOpens(panel, cause: .click)
            #expect(!store.showsStarAsk(on: panel), "closing the panel unanswered is an answer")
            #expect(Preferences(defaults: defaults).starAsked, "nor after a restart")
            Preferences.resetAll(defaults: defaults, bundleIdentifier: suite)
            let reset = Preferences(defaults: defaults)
            #expect(reset.starAsked, "nor after a reset")
            #expect(reset.firstAnswerAt == nil)
        }
    }

    @Test func aClickOnTheCrossEndsIt() async throws {
        try await withStore("dismiss") { store, _, _ in
            store.prefs.firstAnswerAt = Date().addingTimeInterval(-2 * day)
            store.panelOpens(panel, cause: .click)
            store.dismissStarAsk()
            #expect(!store.showsStarAsk(on: panel))
            #expect(store.prefs.starAsked)
        }
    }

    @Test func aWaitingRequestKeepsItOffThePanel() async throws {
        try await withStore("waiting") { store, _, _ in
            let now = Date()
            store.prefs.firstAnswerAt = now.addingTimeInterval(-2 * day)
            let (reply, peer) = try StoreDecisions.pair()
            defer { close(peer) }
            store.hookReceived(HookSocketDecisions.request("r1"), now: now, reply: reply)
            store.panelOpens(panel, cause: .click)
            #expect(!store.showsStarAsk(on: panel))
            #expect(!store.prefs.starAsked, "an opening that could not show it has not spent it")
            store.decide("r1", .allow)
            store.panelOpens(panel, cause: .click)
            #expect(store.showsStarAsk(on: panel))

            let (second, other) = try StoreDecisions.pair()
            defer { close(other) }
            store.hookReceived(HookSocketDecisions.request("r2"), now: Date(), reply: second)
            #expect(!store.showsStarAsk(on: panel), "a request that arrives while it is up takes its place")
            store.decide("r2", .pass)
        }
    }

    /// Always open puts the panel up by itself, and a notice or a glance is the app's doing: none of them spends it.
    @Test func onlyAnOpeningTheReaderMadeIsAskedOn() async throws {
        try await withStore("causes") { store, _, _ in
            store.prefs.firstAnswerAt = Date().addingTimeInterval(-2 * day)
            for cause in [PanelCause.always, .glance, .notification, .cursorCard, .launch] {
                store.panelOpens(panel, cause: cause)
                #expect(!store.showsStarAsk(on: panel), "\(cause.rawValue)")
            }
            #expect(!store.prefs.starAsked)
            store.panelOpens(panel, cause: .hotkey)
            #expect(store.showsStarAsk(on: panel))
        }
    }

    /// With a panel open on two displays it is on the one whose opening earned it, and closing that one ends it
    /// though the other is still open.
    @Test func itBelongsToOnePanel() async throws {
        try await withStore("displays") { store, _, _ in
            store.prefs.firstAnswerAt = Date().addingTimeInterval(-2 * day)
            store.panelIsOpen = { true }
            let other = UUID()
            store.panelOpens(panel, cause: .click)
            store.panelOpens(other, cause: .hotkey)
            #expect(store.showsStarAsk(on: panel))
            #expect(!store.showsStarAsk(on: other))
            #expect(!store.showsStarAsk(on: nil), "nor in a picture of the panel")
            store.panelClosed(other)
            #expect(store.showsStarAsk(on: panel))
            store.panelClosed(panel)
            #expect(!store.showsStarAsk(on: panel))
        }
    }

    /// The same panel opened again before its close had finished is another opening.
    @Test func anOvertakenCloseDoesNotShowItTwice() async throws {
        try await withStore("overtaken") { store, _, _ in
            store.prefs.firstAnswerAt = Date().addingTimeInterval(-2 * day)
            store.panelOpens(panel, cause: .click)
            store.panelOpens(panel, cause: .click)
            #expect(!store.showsStarAsk(on: panel))
        }
    }

    /// `screenCaptured` says no here, as it always does with *Hide figures while screen sharing* off.
    @Test func aSharedScreenIsLookedForWithThePrivacySwitchOff() async throws {
        try await withStore("shared") { store, _, _ in
            store.prefs.firstAnswerAt = Date().addingTimeInterval(-2 * day)
            store.screenIsShared = { true }
            store.panelOpens(panel, cause: .click)
            #expect(!store.showsStarAsk(on: panel))
            #expect(!store.prefs.starAsked, "and it is not spent")
            #expect(!store.screenCaptured)
            store.screenIsShared = { false }
            store.panelOpens(panel, cause: .click)
            #expect(store.showsStarAsk(on: panel))
            store.screenIsShared = { true }
            await store.watchStarAsk(on: panel, every: .milliseconds(1))
            #expect(!store.showsStarAsk(on: panel), "a share that begins while it is up takes it away")
        }
    }

    /// With the privacy switch on, the share is told to the store before the line's own watch has looked again.
    @Test func itDoesNotComeBackWhenTheSharingStops() async throws {
        try await withStore("stopped") { store, _, _ in
            store.prefs.firstAnswerAt = Date().addingTimeInterval(-2 * day)
            store.panelOpens(panel, cause: .click)
            #expect(store.showsStarAsk(on: panel))
            store.setScreenCaptured(true)
            #expect(!store.showsStarAsk(on: panel))
            store.setScreenCaptured(false)
            #expect(!store.showsStarAsk(on: panel))
        }
    }

    /// Nor when a request that took its place is answered: the screen may have been shared meanwhile.
    @Test func itDoesNotComeBackAfterARequest() async throws {
        try await withStore("interrupted") { store, _, _ in
            store.prefs.firstAnswerAt = Date().addingTimeInterval(-2 * day)
            store.panelOpens(panel, cause: .click)
            #expect(store.showsStarAsk(on: panel))
            let (reply, peer) = try StoreDecisions.pair()
            defer { close(peer) }
            store.hookReceived(HookSocketDecisions.request("r1"), now: Date(), reply: reply)
            await store.watchStarAsk(on: panel, every: .milliseconds(1))
            store.decide("r1", .allow)
            #expect(!store.showsStarAsk(on: panel))
        }
    }

    /// The line's removal from the panel cancels its watch, which ends the ask.
    @Test func aCancelledWatchEndsIt() async throws {
        try await withStore("cancelled") { store, _, _ in
            store.prefs.firstAnswerAt = Date().addingTimeInterval(-2 * day)
            store.panelOpens(panel, cause: .click)
            let watch = Task { await store.watchStarAsk(on: panel, every: .seconds(60)) }
            await Task.yield()
            #expect(store.showsStarAsk(on: panel))
            watch.cancel()
            await watch.value
            #expect(!store.showsStarAsk(on: panel))
        }
    }

    /// The page and nothing more: no query, no referrer to tell one click from another.
    @Test func itOpensTheRepositorysPage() {
        #expect(AppInfo.repositoryURL.absoluteString == "https://github.com/Amir-Hackett/notchmeter")
    }
}

import Foundation
import Testing
@testable import Notchmeter

/// The one ask for a star (StarAsk.swift): a day after the first request answered from the notch, once ever, and
/// never beside something that is waiting on the reader.
@MainActor @Suite struct StarAskRules {
    init() { Localization.use(language: "en") }

    let day: TimeInterval = 24 * 3600

    func withStore(_ name: String, _ body: (UsageStore, UserDefaults, String) throws -> Void) throws {
        let suite = "NotchmeterTests.StarAsk.\(name)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = UsageStore(prefs: Preferences(defaults: defaults), providers: [], cache: ReadingCache(defaults: defaults), defaults: defaults,
                               drainLog: nil, reportFile: nil)
        try body(store, defaults, suite)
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

    @Test func onlyAnAnswerThatReachedTheAssistantCounts() throws {
        try withStore("signal") { store, _, _ in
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

    @Test func oneOpeningShowsItAndNoOtherEverDoes() throws {
        try withStore("once") { store, defaults, suite in
            store.prefs.firstAnswerAt = Date().addingTimeInterval(-2 * day)
            store.panelOpens()
            #expect(store.showsStarAsk)
            store.panelClosed()
            #expect(!store.showsStarAsk)
            store.panelOpens()
            #expect(!store.showsStarAsk, "closing the panel unanswered is an answer")
            #expect(Preferences(defaults: defaults).starAsked, "nor after a restart")
            Preferences.resetAll(defaults: defaults, bundleIdentifier: suite)
            let reset = Preferences(defaults: defaults)
            #expect(reset.starAsked, "nor after a reset")
            #expect(reset.firstAnswerAt == nil)
        }
    }

    @Test func aClickOnTheCrossEndsIt() throws {
        try withStore("dismiss") { store, _, _ in
            store.prefs.firstAnswerAt = Date().addingTimeInterval(-2 * day)
            store.panelOpens()
            store.dismissStarAsk()
            #expect(!store.showsStarAsk)
            #expect(store.prefs.starAsked)
        }
    }

    @Test func aWaitingRequestKeepsItOffThePanel() throws {
        try withStore("waiting") { store, _, _ in
            let now = Date()
            store.prefs.firstAnswerAt = now.addingTimeInterval(-2 * day)
            let (reply, peer) = try StoreDecisions.pair()
            defer { close(peer) }
            store.hookReceived(HookSocketDecisions.request("r1"), now: now, reply: reply)
            store.panelOpens()
            #expect(!store.showsStarAsk)
            #expect(!store.prefs.starAsked, "an opening that could not show it has not spent it")
            store.decide("r1", .allow)
            store.panelOpens()
            #expect(store.showsStarAsk)

            let (second, other) = try StoreDecisions.pair()
            defer { close(other) }
            store.hookReceived(HookSocketDecisions.request("r2"), now: Date(), reply: second)
            #expect(!store.showsStarAsk, "a request that arrives while it is up takes its place")
            store.decide("r2", .pass)
        }
    }

    /// The page and nothing more: no query, no referrer to tell one click from another.
    @Test func itOpensTheRepositorysPage() {
        #expect(AppInfo.repositoryURL.absoluteString == "https://github.com/Amir-Hackett/notchmeter")
    }
}

import CommonCrypto
import Foundation
import SQLite3
import Testing
@testable import Notchmeter

@Suite struct CursorParsing {
    init() { Localization.use(language: "en") }

    @Test func decodesJWTAndUserID() throws {
        let payload = #"{"sub":"auth0|user_01ABC","exp":1900000000,"email":"a@b.c"}"#
        let encoded = Data(payload.utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        let claims = try CursorProvider.jwtClaims("eyJhbGciOiJIUzI1NiJ9.\(encoded).signature")
        #expect(try CursorProvider.userID(fromClaims: claims) == "user_01ABC")
        #expect(claims["exp"] as? Double == 1_900_000_000)
    }

    @Test func unwrapsSafeStorageTokenAndPassesPlainOneThrough() throws {
        let jwt = "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiJhdXRoMHx1c2VyXzAxQUJDIn0.signature"
        let password = Data("made-up-keychain-password".utf8)
        let sealed = try #require(CursorSafeStorage.crypt(CCOperation(kCCEncrypt), Data(jwt.utf8), key: CursorSafeStorage.deriveKey(password: password)))
        let wrapped = "cursor-safe-abcdefg:01:" + (Data("v10".utf8) + sealed).base64EncodedString()

        #expect(try CursorProvider.unwrapToken(wrapped, mayPrompt: false, keychain: { _ in password }) == jwt)
        #expect(try CursorProvider.userID(fromClaims: CursorProvider.jwtClaims(CursorProvider.unwrapToken(wrapped, mayPrompt: false, keychain: { _ in password }))) == "user_01ABC")
        // A plain JWT never reaches the Keychain.
        #expect(try CursorProvider.unwrapToken(jwt, mayPrompt: false, keychain: { _ in Issue.record("Keychain read"); return Data() }) == jwt)
        // Locked and not asked for: a clear ask, not a decode error.
        #expect(throws: ProviderError.self) {
            try CursorProvider.unwrapToken(wrapped, mayPrompt: false, keychain: { _ in throw KeychainError.denied(errSecInteractionNotAllowed) })
        }
    }

    @Test func parsesUsageSummaryIntoIncludedAndOnDemand() throws {
        let json = """
        {"billingCycleStart":"2026-08-24T05:12:03.105Z","billingCycleEnd":"2026-09-24T05:12:03.105Z",
         "membershipType":"pro","limitType":"user","isUnlimited":false,
         "individualUsage":{"plan":{"enabled":true,"used":250,"limit":2000,"remaining":1750,"totalPercentUsed":12.5},
                            "onDemand":{"enabled":true,"used":300,"limit":5000,"remaining":4700}}}
        """
        let reading = try CursorProvider.parseSummary(Data(json.utf8), now: Date(timeIntervalSince1970: 1_756_700_000))
        #expect(reading.plan == "Pro")
        let ids = reading.windows.map(\.id)
        #expect(ids == ["included", "on_demand"])
        #expect(reading.windows[0].label == "Included usage")
        #expect(reading.windows[0].usedFraction == 0.125)
        #expect(reading.windows[0].resetsAt == DateParsing.iso8601("2026-09-24T05:12:03.105Z"))
        #expect(reading.windows[0].note?.hasPrefix("$2.50 of $20") == true)
        #expect(reading.windows[1].usedFraction == 0.06)
        #expect(reading.windows[1].note == "$3 of $50")
    }

    /// The summary publishes two answers for the same window and on Enterprise they disagree: `totalPercentUsed`
    /// 55 against a `used`/`limit` pair of $20 and $20, the whole allowance gone. The account's own billing export
    /// settled it — Cursor bills a request as On-Demand only once the included allowance is spent, and that account
    /// had 47 On-Demand events worth $116 in the very cycle the 55 % was reported for. A bar at 55 % claimed half an
    /// allowance remained while every third-party request was already being charged for. The window is as spent as
    /// its furthest-along figure says; the dollars stay printed underneath, so the disagreement stays visible.
    @Test func aWindowIsAsSpentAsItsFurthestFigureSays() throws {
        let json = """
        {"billingCycleStart":"2026-08-26T13:01:00.000Z","billingCycleEnd":"2026-09-26T13:01:00.000Z",
         "membershipType":"enterprise","limitType":"user","isUnlimited":false,
         "individualUsage":{"plan":{"enabled":true,"used":2000,"limit":2000,"totalPercentUsed":55,
                                    "autoPercentUsed":47,"apiPercentUsed":100}}}
        """
        let reading = try CursorProvider.parseSummary(Data(json.utf8))
        let included = try #require(reading.windows.first { $0.id == "included" })
        #expect(included.usedFraction == 1)
        #expect(included.note == "$20 of $20")
        // The two model figures are 47 % and 100 % of one cycle, so they are not two shares of one allowance and
        // the caption must not call them that. What they are shares of, Cursor does not say and nor does this.
        let auto = try #require(reading.windows.first { $0.id == "cursor_models" })
        let api = try #require(reading.windows.first { $0.id == "other_models" })
        #expect(auto.usedFraction == 0.47)
        #expect(api.usedFraction == 1)
        let bothShares = (auto.usedFraction ?? 0) + (api.usedFraction ?? 0)
        #expect(bothShares > 1)
        #expect(auto.note == "Metered apart from the included total")
        #expect(api.note == auto.note)
        // Reading as far along as the model windows it covers, it can now be adopted as their total.
        let combined = try #require(CombinedWindow.of(reading: reading))
        #expect(combined.usedFraction == 1)
        #expect(combined.source == .localEstimate)
        // Neither field is trusted over the other; the further-along one wins, whichever it happens to be.
        #expect(CursorProvider.share(percent: 55, used: 1100, limit: 2000) == 0.55)
        #expect(CursorProvider.share(percent: 25, used: 1000, limit: 2000) == 0.5)
        #expect(CursorProvider.share(percent: nil, used: 500, limit: 2000) == 0.25)
        #expect(CursorProvider.share(percent: 140, used: nil, limit: 2000) == 1)
        #expect(CursorProvider.share(percent: nil, used: nil, limit: 0) == 0)
    }

    @Test func unlimitedPlanPublishesNoLimit() throws {
        let json = """
        {"billingCycleEnd":"2026-09-24T05:12:03.105Z","membershipType":"ultra","isUnlimited":true,
         "individualUsage":{"plan":{"enabled":true,"used":0,"limit":0}}}
        """
        let reading = try CursorProvider.parseSummary(Data(json.utf8))
        #expect(reading.windows.count == 1)
        #expect(reading.windows[0].usedFraction == nil)
        #expect(reading.windows[0].note == "Unlimited on the Ultra plan")
    }

    @Test func emptyPlanExplainsItself() throws {
        let json = #"{"membershipType":"free","individualUsage":{"plan":{"enabled":false,"used":0,"limit":0}}}"#
        let reading = try CursorProvider.parseSummary(Data(json.utf8))
        #expect(reading.windows[0].usedFraction == nil)
        #expect(reading.windows[0].note == "Free plan has nothing for Cursor to meter yet")
    }

    /// An Enterprise seat's summary from 2026-09-18: `overall` in place of `plan`, no limits anywhere, and the two
    /// model percentages only inside the dashboard's sentences. Read as one empty window, it took the ring pickers
    /// out of Settings, which need more than one window to choose between.
    @Test func anEnterpriseSeatWithNoLimitsStillHasItsWindows() throws {
        let json = """
        {"billingCycleStart":"2026-09-18T00:00:00.000Z","billingCycleEnd":"2026-10-18T00:00:00.000Z",
         "membershipType":"enterprise","limitType":"team","isUnlimited":false,
         "autoModelSelectedDisplayMessage":"You've used 12% of your included total usage",
         "namedModelSelectedDisplayMessage":"You've used 0% of your included API usage",
         "individualUsage":{"overall":{"enabled":false,"used":0,"limit":null,"remaining":null}},
         "teamUsage":{"onDemand":{"enabled":true,"used":4250,"limit":null,"remaining":null}}}
        """
        let reading = try CursorProvider.parseSummary(Data(json.utf8))
        #expect(reading.windows.map(\.id) == ["included", "cursor_models", "other_models", "team_on_demand"])
        #expect(reading.windows[0].note == "Enterprise plan has nothing for Cursor to meter yet")
        #expect(reading.windows[1].usedFraction == 0.12)
        #expect(reading.windows[2].usedFraction == 0)
        #expect(!reading.windows[1].hiddenByDefault && !reading.windows[2].hiddenByDefault)
        #expect(reading.windows[3].usedFraction == nil)
        #expect(reading.windows[3].note == "$42.50 so far, no limit set")
        #expect(reading.windows[3].amountUSD == 42.5)
        #expect(CursorProvider.percent(in: "You've used 49.5% of it") == 49.5)
        #expect(CursorProvider.percent(in: "No figure here") == nil)
    }

    /// With no included allowance every summary figure stays at 0 %, so the export's dollars carry the ring:
    /// today against a usual day of the history before it, filling at a usual day and counting on past it.
    @Test func anUnmeteredSeatGetsTodaysSpendAgainstAUsualDay() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let now = DateParsing.iso8601("2026-09-18T16:00:00Z")!
        let today = calendar.startOfDay(for: now)
        func day(_ offset: Int, _ cost: Double) -> (Date, CostHistory.Record) {
            (calendar.date(byAdding: .day, value: offset, to: today)!, CostHistory.Record(cost: cost, tokens: TokenBreakdown(), byModel: [:], byProject: [:]))
        }
        // Three days that spent anything, at $80, $100 and $120: a usual day is the middle one, $100.
        var days = Dictionary(uniqueKeysWithValues: [day(-10, 80), day(-7, 120), day(-5, 100), day(0, 60)])
        let window = try #require(CursorProvider.spendToday(days, now: now, calendar: calendar))
        #expect(window.id == "spend_today")
        #expect(window.label == "Today's spend")
        #expect(abs((window.usedFraction ?? 0) - 0.6) < 1e-9)
        #expect(window.note == "$60.00 of a usual $100 day")
        #expect(window.resetsAt == calendar.date(byAdding: .day, value: 1, to: today))
        // The days nobody worked are not days of work: a weekend at $0, recorded or not, moves nothing. Averaged over
        // the ten calendar days, as it was until 0.9.26, these three came to a usual day of $30 and today read 200 %.
        days[calendar.date(byAdding: .day, value: -3, to: today)!] = CostHistory.Record(cost: 0, tokens: TokenBreakdown(), byModel: [:], byProject: [:])
        days[calendar.date(byAdding: .day, value: -2, to: today)!] = CostHistory.Record(cost: 0, tokens: TokenBreakdown(), byModel: [:], byProject: [:])
        #expect(CursorProvider.spendToday(days, now: now, calendar: calendar)?.note == "$60.00 of a usual $100 day")
        // Nor does one heavy day drag a month's usual day up with it: $80, $100, $120 and $5,000 are a usual $110,
        // the midpoint of the two in the middle, where the mean of the four is $1,325.
        var heavy = days
        heavy[calendar.date(byAdding: .day, value: -1, to: today)!] = CostHistory.Record(cost: 5000, tokens: TokenBreakdown(), byModel: [:], byProject: [:])
        #expect(CursorProvider.spendToday(heavy, now: now, calendar: calendar)?.note == "$60.00 of a usual $110 day")
        // A day older than thirty days is outside the comparison.
        var old = days
        old[calendar.date(byAdding: .day, value: -31, to: today)!] = CostHistory.Record(cost: 9000, tokens: TokenBreakdown(), byModel: [:], byProject: [:])
        #expect(CursorProvider.spendToday(old, now: now, calendar: calendar)?.note == "$60.00 of a usual $100 day")
        days[today] = CostHistory.Record(cost: 250, tokens: TokenBreakdown(), byModel: [:], byProject: [:])
        let over = try #require(CursorProvider.spendToday(days, now: now, calendar: calendar))
        #expect(over.usedFraction == 1)
        #expect(over.rawUsedPercent == 250)
        // Past a usual day the note keeps going rather than falling silent at 100 %.
        #expect(Pace.note(for: over, now: calendar.date(byAdding: .hour, value: 12, to: today)!)?.text == "Heading for ~500% today")
        // A usual day is a comparison, not a limit: no "Runs out in", and never the window advice routes from.
        #expect(window.isComparison)
        let midday = calendar.date(byAdding: .hour, value: 12, to: today)!
        let note = try #require(Pace.note(for: window, now: midday))
        #expect(note.text == "Heading for ~120% today")
        #expect(note.status == .ahead)
        let reading = UsageReading(tool: .cursor, windows: [window], plan: nil, fetchedAt: now, observedAt: nil)
        #expect(Advisor.mainWindow(of: reading) == nil)
        #expect(Pace.status(for: window, now: midday) == .ahead)
        #expect(WatchedReset.watch(.cursor, window, now: midday) == nil)
        // Nothing before today, nothing to call usual; and a history of days that spent nothing is no history.
        #expect(CursorProvider.spendToday([today: days[today]!], now: now, calendar: calendar) == nil)
        let idle = Dictionary(uniqueKeysWithValues: [day(-4, 0), day(-2, 0), day(0, 60)])
        #expect(CursorProvider.spendToday(idle, now: now, calendar: calendar) == nil)
    }

    /// The seat above two days on: both model meters at 0 % with $8.76 of export behind them that day. A 0 that
    /// money is flowing past is not a figure, so behind the spend window the meter loses it and says why; the
    /// combined "All models" window, which needs two figures, goes with it. A meter above 0 is alive and untouched.
    @Test func aZeroModelMeterBehindTodaysSpendIsNotAFigure() throws {
        let json = """
        {"billingCycleStart":"2026-09-18T00:00:00.000Z","billingCycleEnd":"2026-10-18T00:00:00.000Z",
         "membershipType":"enterprise","limitType":"team","isUnlimited":false,
         "autoModelSelectedDisplayMessage":"You've used 0% of your included total usage",
         "namedModelSelectedDisplayMessage":"You've used 0% of your included API usage",
         "individualUsage":{"overall":{"enabled":false,"used":0,"limit":null,"remaining":null}},
         "teamUsage":{"onDemand":{"enabled":true,"used":876,"limit":null,"remaining":null}}}
        """
        let reading = try CursorProvider.parseSummary(Data(json.utf8))
        #expect(reading.windows.map(\.usedFraction) == [nil, 0, 0, nil])
        #expect(CombinedWindow.of(windows: reading.windows)?.usedFraction == 0)

        let demoted = CursorProvider.withoutDeadSplits(reading.windows)
        #expect(demoted.map(\.id) == reading.windows.map(\.id), "the windows stay on the card and in the pickers")
        #expect(demoted.map(\.usedFraction) == [nil, nil, nil, nil])
        #expect(demoted[1].note == "Reads 0% on this seat however much it spends; Today's spend carries the reading")
        #expect(demoted[1].model == "Cursor models" && demoted[1].resetsAt == reading.windows[1].resetsAt)
        #expect(demoted[0].note == "Enterprise plan has nothing for Cursor to meter yet", "the headline window is not touched")
        #expect(CombinedWindow.of(windows: demoted) == nil)

        // The meter that counts keeps its figure, and the other one alone is still not a figure.
        let alive = try CursorProvider.parseSummary(Data(json.replacingOccurrences(of: "0% of your included total", with: "12% of your included total").utf8))
        let kept = CursorProvider.withoutDeadSplits(alive.windows)
        #expect(kept[1].usedFraction == 0.12 && kept[1].note == "Metered apart from the included total")
        #expect(kept[2].usedFraction == nil)
    }

    /// The export's model names, as one Enterprise seat's history spelled them (2026-11-18), sorted onto Cursor's
    /// two meters: Auto and Composer on one, a model picked by name on the other.
    @Test func modelNamesSortOntoCursorsTwoMeters() {
        for auto in ["default", "composer-2.5", "composer-2.5-fast", "Composer 2.5 Fast (Auto Balanced)", "Claude Opus 5 (Auto Balanced)",
                     "grok-4.7-high (Auto Intelligence)", "GPT-5.6 Sol (Auto Balanced)", "cursor-grok-4.5-high", "cursor-grok-4.6-high-fast"] {
            #expect(CursorProvider.modelMeter(of: auto) == "cursor_models", "\(auto)")
        }
        for named in ["claude-opus-5-5", "claude-4.6-opus-high-thinking", "gpt-5.6-sol-medium", "grok-4.7-high", "claude-sonnet-5-5-high"] {
            #expect(CursorProvider.modelMeter(of: named) == "other_models", "\(named)")
        }
        #expect(CursorProvider.modelMeter(of: "usage-correction") == nil)
    }

    /// A dead model meter is filled from the export's dollars for its own models, against the median of the days
    /// before that spent anything on them, and is a comparison like Today's spend; with no such day it stays blank.
    @Test func aDeadModelMeterIsFilledFromTheExportsDollars() throws {
        let json = """
        {"billingCycleStart":"2026-09-18T00:00:00.000Z","billingCycleEnd":"2026-10-18T00:00:00.000Z",
         "membershipType":"enterprise","limitType":"team","isUnlimited":false,
         "autoModelSelectedDisplayMessage":"You've used 0% of your included total usage",
         "namedModelSelectedDisplayMessage":"You've used 0% of your included API usage",
         "individualUsage":{"overall":{"enabled":false,"used":0,"limit":null,"remaining":null}}}
        """
        let reading = try CursorProvider.parseSummary(Data(json.utf8))
        let calendar = Calendar(identifier: .gregorian)
        let now = Date(timeIntervalSince1970: 1_790_000_000)
        let today = calendar.startOfDay(for: now)
        func day(_ offset: Int, _ byModel: [String: Double]) -> (Date, CostHistory.Record) {
            (calendar.date(byAdding: .day, value: offset, to: today)!,
             CostHistory.Record(cost: byModel.values.reduce(0, +), tokens: TokenBreakdown(), byModel: byModel, byProject: [:]))
        }
        let days = Dictionary(uniqueKeysWithValues: [
            day(0, ["default": 30, "claude-opus-5-5": 56]),
            day(-1, ["default": 60, "claude-opus-5-5": 40, "usage-correction": 500]),
            day(-2, ["composer-2.5-fast": 20]),
            day(-3, ["claude-opus-5-5": 20, "default": 40]),
            day(-40, ["claude-opus-5-5": 9_000]),
        ])
        let filled = CursorProvider.withoutDeadSplits(reading.windows, days: days, now: now, calendar: calendar)
        let auto = try #require(filled.first { $0.id == "cursor_models" })
        let named = try #require(filled.first { $0.id == "other_models" })
        // Cursor models: usual is the median of 60, 20, 40 = 40; today 30. Other models: median of 40, 20 = 30;
        // today 56, past a usual day, so the ring is full and the overshoot is kept. The correction and the day
        // outside the thirty count for neither.
        let autoExpected = 30.0 / 40
        #expect(auto.usedFraction == autoExpected && auto.isComparison && auto.amountUSD == 30)
        #expect(named.usedFraction == 1 && named.isComparison && named.amountUSD == 56)
        let overshoot = 56.0 / 30 * 100
        #expect(abs((named.rawUsedPercent ?? 0) - overshoot) < 1e-9)
        #expect(auto.model == "Cursor models" && auto.source == .localEstimate)
        #expect(CombinedWindow.of(windows: filled) == nil, "comparisons against a usual day each are not combined")

        // No history for a meter: it stays blank, as before.
        let blank = CursorProvider.withoutDeadSplits(reading.windows, days: [:], now: now, calendar: calendar)
        #expect(blank.first { $0.id == "other_models" }?.usedFraction == nil)
    }

    @Test func parsesLegacyRequestUsage() throws {
        let json = #"{"gpt-4":{"numRequests":120,"numRequestsTotal":120,"numTokens":0,"maxRequestUsage":500,"maxTokenUsage":null},"startOfMonth":"2026-08-24T00:00:00.000Z"}"#
        let reading = try CursorProvider.parseLegacyUsage(Data(json.utf8))
        #expect(reading.windows[0].label == "Fast requests")
        #expect(reading.windows[0].usedFraction == 0.24)
        #expect(reading.windows[0].note == "120 of 500 requests")
    }

    @Test func readsStateDatabase() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("notchmeter-cursor-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let db = dir.appendingPathComponent("state.vscdb")
        var handle: OpaquePointer?
        #expect(sqlite3_open(db.path, &handle) == SQLITE_OK)
        sqlite3_exec(handle, "CREATE TABLE ItemTable (key TEXT PRIMARY KEY, value BLOB); INSERT INTO ItemTable VALUES ('cursorAuth/accessToken', 'tok.en.value');", nil, nil, nil)
        sqlite3_close(handle)
        #expect(try CursorProvider.stateValue(forKey: "cursorAuth/accessToken", database: db) == "tok.en.value")
        #expect(try CursorProvider.stateValue(forKey: "missing", database: db) == nil)
    }
}


/// The Cursor-models / other-models split, the team's pooled usage, `limitType`, and the usage-events export.
@Suite struct CursorRoundTwo {
    init() { Localization.use(language: "en") }

    let now = DateParsing.iso8601("2026-09-01T12:00:00Z")!

    @MainActor @Test func splitsThePlanByModelKindAndHidesTheSplitByDefault() throws {
        let json = """
        {"billingCycleStart":"2026-08-24T05:12:03.105Z","billingCycleEnd":"2026-09-24T05:12:03.105Z","membershipType":"pro","limitType":"user","isUnlimited":false,
         "individualUsage":{"plan":{"enabled":true,"used":250,"limit":2000,"remaining":1750,"totalPercentUsed":12.5,"autoPercentUsed":9.5,"apiPercentUsed":3},
                            "onDemand":{"enabled":false}}}
        """
        let reading = try CursorProvider.parseSummary(Data(json.utf8), now: now)
        let ids = reading.windows.map(\.id)
        #expect(ids == ["included", "cursor_models", "other_models"])
        #expect(reading.windows[1].label == "Cursor models")
        #expect(reading.windows[1].usedFraction == 0.095)
        #expect(reading.windows[1].model == "Cursor models")
        #expect(reading.windows[1].hiddenByDefault)
        #expect(reading.windows[2].usedFraction == 0.03)
        #expect(reading.windows[0].amountUSD == 2.5)
        #expect(!reading.windows[0].hiddenByDefault)
        let defaults = UserDefaults(suiteName: "NotchmeterTests.CursorHidden")!
        defaults.removePersistentDomain(forName: "NotchmeterTests.CursorHidden")
        defer { defaults.removePersistentDomain(forName: "NotchmeterTests.CursorHidden") }
        let prefs = Preferences(defaults: defaults)
        var shown = prefs.shownWindows(of: reading).map(\.id)
        #expect(shown == ["included"])
        prefs.setHidden(false, window: reading.windows[1], of: .cursor)
        shown = prefs.shownWindows(of: reading).map(\.id)
        #expect(shown == ["included", "cursor_models"])
        prefs.setHidden(true, window: reading.windows[1], of: .cursor)
        shown = prefs.shownWindows(of: reading).map(\.id)
        #expect(shown == ["included"])
        // Hiding the last window too is a stale preference from before 0.6.0; the floor shows the first anyway.
        prefs.setHidden(true, window: reading.windows[0], of: .cursor)
        shown = prefs.shownWindows(of: reading).map(\.id)
        #expect(shown == ["included"])
    }

    @Test func aTeamPlanPutsThePooledUsageFirst() throws {
        let json = """
        {"billingCycleStart":"2026-08-24T00:00:00Z","billingCycleEnd":"2026-09-24T00:00:00Z","membershipType":"team","limitType":"team",
         "individualUsage":{"plan":{"enabled":true,"used":100,"limit":2000,"totalPercentUsed":5}},
         "teamUsage":{"pooled":{"used":12000,"limit":40000,"totalPercentUsed":30},"onDemand":{"enabled":true,"used":500,"limit":10000}}}
        """
        let reading = try CursorProvider.parseSummary(Data(json.utf8), now: now)
        let ids = reading.windows.map(\.id)
        #expect(ids == ["team_pooled", "included", "team_on_demand"])
        #expect(reading.windows[0].label == "Team pooled")
        #expect(reading.windows[0].usedFraction == 0.3)
        #expect(reading.windows[0].note == "$120 of $400")
        #expect(reading.windows[2].hiddenByDefault)
        #expect(Advisor.mainWindow(of: reading)?.id == "team_pooled")
        let individual = try CursorProvider.parseSummary(Data(json.utf8.map { $0 }).replacingTeam(), now: now)
        let individualIds = individual.windows.map(\.id)
        #expect(individualIds == ["included", "team_pooled", "team_on_demand"])
        #expect(Advisor.mainWindow(of: individual)?.id == "included")
    }

    /// The amount charged is the last resort: a call's own price wins over it, a price of nothing included, and a call
    /// that states no other price is not read as free.
    @Test func aCallThatStatesOnlyItsChargeCostsThat() {
        let json = #"{"usageEventsDisplay":[{"timestamp":"1756728000000","model":"m","chargedCents":3},{"timestamp":"1756728000000","model":"m","chargedCents":0,"tokenUsage":{"totalCents":12}},{"timestamp":"1756728000000","model":"m","chargedCents":7,"usageBasedCosts":"$0.05"},{"timestamp":"1756728000000","model":"m","chargedCents":0,"usageBasedCosts":"Included"},{"timestamp":"1756728000000","model":"m","chargedCents":"x"},{"timestamp":"1756728000000","model":"m","chargedCents":7,"usageBasedCosts":"Included"},{"timestamp":"1756728000000","model":"m","chargedCents":7,"usageBasedCosts":"$0.00"},{"timestamp":"1756728000000","model":"m","chargedCents":7,"tokenUsage":{"totalCents":0}}]}"#
        #expect(CursorProvider.parseUsageEvents(Data(json.utf8)).events.map(\.costUSD) == [0.03, 0.12, 0.05, 0, 0, 0, 0, 0])
    }

    @Test func usageEventsAreParsedPricedAndFoldedIntoDays() throws {
        let json = """
        {"totalUsageEventsCount":3,"usageEventsDisplay":[
          {"timestamp":"1756728000000","model":"claude-4-sonnet","kind":"Included in Pro","usageBasedCosts":"-","isTokenBasedCall":true,
           "tokenUsage":{"inputTokens":1200,"outputTokens":300,"cacheWriteTokens":100,"cacheReadTokens":4000,"totalCents":12}},
          {"timestamp":1756731600000,"model":"gpt-5","usageBasedCosts":"$0.05","isTokenBasedCall":false},
          {"timestamp":"1756641600000","model":"claude-4-sonnet","tokenUsage":{"totalCents":30}},
          {"model":"missing-timestamp"}]}
        """
        let page = CursorProvider.parseUsageEvents(Data(json.utf8))
        #expect(page.recognised)
        #expect(page.rows == 4)
        let events = page.events
        #expect(events.count == 3)
        #expect(events[0].costUSD == 0.12)
        #expect(events[0].tokens.total == 5600)
        #expect(events[1].costUSD == 0.05)
        #expect(events[1].model == "gpt-5")
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(identifier: "UTC")!
        let days = CursorProvider.dayRecords(events, calendar: utc)
        #expect(days.count == 2)
        let today = utc.startOfDay(for: Date(timeIntervalSince1970: 1_756_728_000))
        let todaysCost = days[today]?.cost ?? 0
        #expect(abs(todaysCost - 0.17) < 1e-9)
        let todaysModels = days[today]?.byModel.keys.sorted()
        #expect(todaysModels == ["claude-4-sonnet", "gpt-5"])
        #expect(days[today]?.tokens.cacheRead == 4000)
        let body = try #require(try JSONSerialization.jsonObject(with: CursorProvider.usageEventsRequestBody(start: now.addingTimeInterval(-86400), end: now)) as? [String: Any])
        let startDate = body["startDate"] as? String
        let aDayBeforeNow = String(Int(now.timeIntervalSince1970 * 1000) - 86_400_000)
        #expect(startDate == aDayBeforeNow)
        #expect(body["pageSize"] as? Int == 500)
        #expect(CursorProvider.parseUsageEvents(Data("nope".utf8)).events.isEmpty)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("notchmeter-cursor-history-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let history = CostHistory(url: dir.appendingPathComponent("daily.jsonl"), tool: .cursor)
        history.record(days, existing: [:], calendar: utc)
        // The export becomes Cursor's own first-class ProviderCost: ranges, a 30-day series and the per-model split.
        let now = Date(timeIntervalSince1970: 1_756_728_000)
        let reader = CursorCostReader(history: history)
        let cost = try #require(reader.read(now: now, daysBack: 30, weekStart: utc.startOfDay(for: now), calendar: utc,
                                            state: ProviderReadState(readAt: now.addingTimeInterval(-60))))
        #expect(cost.tool == .cursor)
        #expect(cost.source == .billingExport)
        #expect(cost.source.isEstimate == false)
        #expect(cost.daily.count == 30)
        let lastDay = cost.daily.last?.cost ?? 0
        #expect(abs(lastDay - 0.17) < 1e-9)
        #expect(abs(cost.totals(.today).cost - 0.17) < 1e-9)
        let models = cost.totals(.last30Days).models.map(\.name)
        #expect(models == ["claude-4-sonnet", "gpt-5"])
        // Cursor's export is day-resolution, so it reports no hour of its own.
        #expect(cost.lastHour == nil)
        #expect(cost.burnMultiple == nil)
        #expect(cost.scannedAt == now.addingTimeInterval(-60))
        #expect(CostHistory(url: dir.appendingPathComponent("daily.jsonl"), tool: .claude).load(calendar: utc).isEmpty)
        let nothingRecorded = CursorCostReader(history: CostHistory(url: dir.appendingPathComponent("nothing.jsonl"), tool: .cursor))
            .read(now: now, daysBack: 30, weekStart: now, calendar: utc, state: ProviderReadState())
        #expect(nothingRecorded == nil)
    }

    /// A body this build cannot read is not an empty month. Both drifts count: the list under a key with a new
    /// name, and the list still found but every row's timestamp renamed, which parses to no events at all.
    @Test func anExportInAShapeThisBuildCannotReadIsNotAnEmptyMonth() {
        #expect(CursorProvider.parseUsageEvents(Data("nope".utf8)).recognised == false)
        #expect(CursorProvider.parseUsageEvents(Data(#"{"rows":[{"ts":1}]}"#.utf8)).recognised == false)
        let renamedTimestamp = CursorProvider.parseUsageEvents(Data(#"{"usageEventsDisplay":[{"ts":1756728000000,"model":"gpt-5"}]}"#.utf8))
        #expect(renamedTimestamp.recognised == false)
        #expect(renamedTimestamp.rows == 1)
        let empty = CursorProvider.parseUsageEvents(Data(#"{"usageEventsDisplay":[]}"#.utf8))
        #expect(empty.recognised)
        #expect(empty.rows == 0)
        #expect(empty.events.isEmpty)
    }

    /// Cursor leaves an empty list out (2026-09-24): a range with no events answers `{}`, and a zero count alone
    /// means the same. Both are an empty month read correctly; a count with no list, or any other key without
    /// it, is still a shape this build does not know.
    @Test func anOmittedEmptyListIsAnEmptyMonth() {
        for body in [#"{}"#, #"{"totalUsageEventsCount":0}"#, #"{"totalUsageEventsCount":"0"}"#] {
            let page = CursorProvider.parseUsageEvents(Data(body.utf8))
            #expect(page.recognised, "\(body)")
            #expect(page.rows == 0)
        }
        #expect(CursorProvider.parseUsageEvents(Data(#"{"totalUsageEventsCount":3}"#.utf8)).recognised == false)
        #expect(CursorProvider.parseUsageEvents(Data(#"{"totalUsageEventsCount":"3"}"#.utf8)).recognised == false, "a count written as a string is still a count")
        #expect(CursorProvider.parseUsageEvents(Data(#"{"usageEventRows":[]}"#.utf8)).recognised == false)
        #expect(CursorProvider.parseUsageEvents(Data(#"{"totalUsageEventsCount":"invalid"}"#.utf8)).recognised == false, "a count that does not parse is not a zero")
        #expect(CursorProvider.parseUsageEvents(Data(#"{"totalUsageEventsCount":null}"#.utf8)).recognised == false)
        #expect(CursorProvider.parseUsageEvents(Data("[]".utf8)).recognised == false)
    }
}

/// The dashboard's own cycle figures (`get-current-period-usage`) and the Grok Bot allowance (`get-sand-usage-status`).
@Suite struct CursorCycleFigures {
    init() { Localization.use(language: "en") }

    /// The Pro answer verbatim from forum thread 168210 (August 2026): cents, and `includedSpend / limit` is the
    /// 64 % the dashboard's own sentence prints, while `totalPercentUsed` is 3.7 and not a spend fraction at all.
    @Test func theCycleFiguresAreCentsAndTheIncludedSpendIsTheFraction() throws {
        let json = """
        {"planUsage":{"totalSpend":1288,"includedSpend":1288,"remaining":712,"limit":2000,"remainingBonus":false,"bonusTooltip":"We work with model providers...",
                      "autoPercentUsed":3.8966666666666665,"apiPercentUsed":2.6444444444444444,"totalPercentUsed":3.733333333333334},
         "spendLimitUsage":{"limitType":"user"},"displayThreshold":200,"enabled":true,"billingCycleStart":"1770000000000","billingCycleEnd":1772592000000,
         "displayMessage":"You've used 64% of your included usage"}
        """
        let period = try #require(CursorProvider.parsePeriodUsage(Data(json.utf8)))
        #expect(period.includedSpendCents == 1288)
        #expect(period.limitCents == 2000)
        #expect(period.chargedCents == 1288)
        #expect(period.cycleStart == Date(timeIntervalSince1970: 1_770_000_000))
        #expect(period.cycleEnd == Date(timeIntervalSince1970: 1_772_592_000))
        let unmetered = LimitWindow(id: "included", label: .key("Included usage"), usedFraction: nil, resetsAt: nil, note: "Pro plan has nothing for Cursor to meter yet")
        let filled = CursorProvider.applying(period, to: [unmetered])
        #expect(filled[0].usedFraction == 0.644)
        #expect(filled[0].note == "$12.88 of $20")
        #expect(filled[0].amountUSD == 12.88)
        #expect(filled[0].resetsAt == period.cycleEnd)
        #expect(filled[0].periodDuration == 2_592_000)
        // The Ultra shape from paseo #4997: bonus usage is not charged against the limit, so the fraction is the
        // included $400 of $400 and not the 160 % that totalSpend / limit would give.
        let ultra = try #require(CursorProvider.parsePeriodUsage(Data(#"{"planUsage":{"totalSpend":64201,"includedSpend":40000,"bonusSpend":24201,"limit":40000,"remainingBonus":false}}"#.utf8)))
        #expect(CursorProvider.applying(ultra, to: [unmetered])[0].usedFraction == 1)
        let noIncluded = try #require(CursorProvider.parsePeriodUsage(Data(#"{"planUsage":{"totalSpend":64201,"bonusSpend":24201,"limit":40000}}"#.utf8)))
        #expect(noIncluded.chargedCents == 40000)
        // A summary figure that already reads further along is kept; one that reads lower takes the cycle's.
        let ahead = LimitWindow(id: "included", label: .key("Included usage"), usedFraction: 0.9, resetsAt: nil, note: "$18 of $20")
        #expect(CursorProvider.applying(period, to: [ahead])[0].note == "$18 of $20")
        let behind = LimitWindow(id: "included", label: .key("Included usage"), usedFraction: 0.1, resetsAt: nil, note: "$2 of $20")
        #expect(CursorProvider.applying(period, to: [behind])[0].usedFraction == 0.644)
        // No limit, no change; and a body that is not the endpoint's answer is nothing at all.
        let enterprise = try #require(CursorProvider.parsePeriodUsage(Data(#"{"spendLimitUsage":{"limitType":"user","individualUsed":16474,"totalSpend":16474}}"#.utf8)))
        #expect(enterprise.limitCents == nil)
        #expect(enterprise.individualUsedCents == 16474)
        #expect(CursorProvider.applying(enterprise, to: [behind]) == [behind])
        #expect(CursorProvider.parsePeriodUsage(Data("{}".utf8)) == nil)
        #expect(CursorProvider.parsePeriodUsage(Data("<html>".utf8)) == nil)
        #expect(CursorProvider.epochMillis("1770000000") == Date(timeIntervalSince1970: 1_770_000_000))
        #expect(CursorProvider.epochMillis("soon") == nil)

        // A seat with no allowance of the plan's own, whatever the plan: what Cursor says the seat has spent this
        // cycle (its page's "Your monthly usage") is the cycle's line, against the member's own limit where one is set.
        let reset = Date(timeIntervalSince1970: 1_800_000_000)
        let bare = LimitWindow(id: "included", label: .key("Included usage"), usedFraction: nil, resetsAt: reset,
                                    note: "Enterprise plan has nothing for Cursor to meter yet", periodDuration: 31 * 86_400)
        let monthly = CursorProvider.applying(enterprise, to: [bare])[0]
        #expect(monthly.label == "Monthly usage")
        #expect(monthly.note == "$164.74 so far, no limit set")
        #expect(monthly.amountUSD == 164.74 && monthly.usedFraction == nil)
        #expect(monthly.resetsAt == reset && monthly.periodDuration == 31 * 86_400, "the summary's own cycle is kept")
        let capped = try #require(CursorProvider.parsePeriodUsage(Data(#"{"spendLimitUsage":{"limitType":"user","individualUsed":16474,"individualLimit":50000}}"#.utf8)))
        let against = CursorProvider.applying(capped, to: [bare])[0]
        #expect(against.note == "$164.74 of $500")
        #expect(abs((against.usedFraction ?? 0) - 0.329) < 0.001, "a limit the team set for the member is a real meter")
        // Nothing spent yet says nothing: a 0 beside "no limit set" would read the same on a free seat.
        let fresh = try #require(CursorProvider.parsePeriodUsage(Data(#"{"spendLimitUsage":{"limitType":"user","individualUsed":0}}"#.utf8)))
        #expect(CursorProvider.applying(fresh, to: [bare]) == [bare])
    }

    /// The same line where Cursor publishes no cycle figure for the seat at all: the export's events since the cycle
    /// began, each at the cost Cursor gave it.
    @Test func theCyclesSpendIsSummedFromTheExportWhereCursorPublishesNone() {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let now = start.addingTimeInterval(3 * 86_400)
        let reset = start.addingTimeInterval(31 * 86_400)
        func event(_ offset: TimeInterval, _ dollars: Double) -> CursorProvider.UsageEvent {
            CursorProvider.UsageEvent(timestamp: start.addingTimeInterval(offset), model: "m", tokens: TokenBreakdown(), costUSD: dollars)
        }
        let events = [event(-3600, 5), event(60, 1.25), event(2 * 86_400, 2.5)]
        let unmetered = LimitWindow(id: "included", label: .key("Included usage"), usedFraction: nil, resetsAt: reset,
                                    note: "Enterprise plan has nothing for Cursor to meter yet", periodDuration: 31 * 86_400)
        #expect(CursorProvider.cycleStart(of: [unmetered]) == start)
        let read = start.addingTimeInterval(-86_400)
        let summed = CursorProvider.withCycleSpend([unmetered], events: events, from: read, cycleStart: start, now: now)[0]
        #expect(summed.label == "Monthly usage")
        #expect(summed.note == "$3.75 so far this cycle", "the hour before the cycle began is last cycle's")
        #expect(summed.amountUSD == 3.75 && summed.usedFraction == nil)
        #expect(summed.source == .localEstimate, "worked out here, not published")

        // Left alone: a read that began after the cycle did (the sum would be short), no cycle start, nothing
        // spent in the cycle, a cycle already over, a window Cursor filled, and a window with a figure of its own.
        #expect(CursorProvider.withCycleSpend([unmetered], events: events, from: start.addingTimeInterval(60), cycleStart: start, now: now) == [unmetered])
        #expect(CursorProvider.withCycleSpend([unmetered], events: events, from: read, cycleStart: nil, now: now) == [unmetered])
        #expect(CursorProvider.withCycleSpend([unmetered], events: [event(-3600, 5)], from: read, cycleStart: start, now: now) == [unmetered])
        #expect(CursorProvider.withCycleSpend([unmetered], events: events, from: read, cycleStart: start, now: reset.addingTimeInterval(1)) == [unmetered])
        let filled = LimitWindow(id: "included", label: .key("Monthly usage"), usedFraction: nil, resetsAt: reset, note: "$164.74 so far, no limit set", amountUSD: 164.74)
        #expect(CursorProvider.withCycleSpend([filled], events: events, from: read, cycleStart: start, now: now) == [filled])
        let metered = LimitWindow(id: "included", label: .key("Included usage"), usedFraction: 0.125, resetsAt: reset, note: "$2.50 of $20")
        #expect(CursorProvider.withCycleSpend([metered], events: events, from: read, cycleStart: start, now: now) == [metered])
        #expect(CursorProvider.cycleStart(of: [metered]) == nil)
    }

    /// Grok Bot is a window only where the seat has one: a paid weekly allowance, or a trial still running.
    @Test func grokBotIsAWindowOnlyWhereTheSeatHasOne() throws {
        let now = DateParsing.iso8601("2026-09-20T12:00:00Z")!
        let paid = """
        {"currentPeriodStart":"2026-09-15T00:00:00Z","nextResetTimestampUtc":"2026-09-22T00:00:00Z","usagePercent":42.5,
         "hasAvailableUsage":true,"hasNonZeroIncludedLimit":true,"includedLimitZero":false}
        """
        let window = try #require(CursorProvider.parseSandUsage(Data(paid.utf8), now: now))
        #expect(window.id == "grok_bot")
        #expect(window.label == "Grok Bot")
        #expect(window.usedFraction == 0.425)
        #expect(window.resetsAt == DateParsing.iso8601("2026-09-22T00:00:00Z"))
        #expect(window.periodDuration == Period.week)
        #expect(window.note == nil)
        let none = paid.replacingOccurrences(of: #""hasNonZeroIncludedLimit":true,"includedLimitZero":false"#, with: #""hasNonZeroIncludedLimit":false,"includedLimitZero":true"#)
        #expect(CursorProvider.parseSandUsage(Data(none.utf8), now: now) == nil)
        // The newer flag wins over the older one when both are present.
        let contradictory = paid.replacingOccurrences(of: #""includedLimitZero":false"#, with: #""includedLimitZero":true"#)
        #expect(CursorProvider.parseSandUsage(Data(contradictory.utf8), now: now) == nil)
        let older = paid.replacingOccurrences(of: #","includedLimitZero":false"#, with: "")
        #expect(CursorProvider.parseSandUsage(Data(older.utf8), now: now)?.usedFraction == 0.425)
        // A trial has no recurring reset and no length; an expired one grants nothing.
        let trial = #"{"usagePercent":10,"includedLimitZero":true,"sandTrialExpiresAt":"2026-09-25T00:00:00Z","nextResetTimestampUtc":"2026-09-22T00:00:00Z"}"#
        let trialWindow = try #require(CursorProvider.parseSandUsage(Data(trial.utf8), now: now))
        #expect(trialWindow.usedFraction == 0.1)
        #expect(trialWindow.resetsAt == nil)
        #expect(trialWindow.periodDuration == nil)
        #expect(trialWindow.note == "On a trial")
        let expired = trial.replacingOccurrences(of: "2026-09-25", with: "2026-09-19")
        #expect(CursorProvider.parseSandUsage(Data(expired.utf8), now: now) == nil)
        #expect(CursorProvider.parseSandUsage(Data(#"{"includedLimitZero":false}"#.utf8), now: now) == nil, "no percentage, no window")
        #expect(CursorProvider.parseSandUsage(Data("nope".utf8), now: now) == nil)
    }
}

private extension Data {
    /// The same summary as an individual account: `limitType` flipped to user.
    func replacingTeam() -> Data {
        Data(String(decoding: self, as: UTF8.self).replacingOccurrences(of: "\"limitType\":\"team\"", with: "\"limitType\":\"user\"").utf8)
    }
}

/// A seat on a team keeps its usage events under that team's id. Sending 0 for a team account is refused with
/// "Team ID is required", which arrives looking exactly like a month with no spend.
@Suite struct CursorTeamId {
    @Test func readsTheFirstRealTeam() {
        let json = #"{"teams":[{"id":1234,"name":"Acme","role":"member"},{"id":9,"name":"Other"}]}"#
        #expect(CursorProvider.parseTeamId(Data(json.utf8)) == 1234)
    }

    @Test func anIndividualAccountHasNone() {
        #expect(CursorProvider.parseTeamId(Data("{}".utf8)) == nil)
        #expect(CursorProvider.parseTeamId(Data(#"{"teams":[]}"#.utf8)) == nil)
        #expect(CursorProvider.parseTeamId(Data(#"{"teams":[{"id":0}]}"#.utf8)) == nil)
        #expect(CursorProvider.parseTeamId(Data("not json".utf8)) == nil)
    }

    @Test func theTeamGoesIntoTheRequest() throws {
        let start = Date(timeIntervalSince1970: 1_756_000_000)
        let end = Date(timeIntervalSince1970: 1_758_000_000)
        let body = CursorProvider.usageEventsRequestBody(start: start, end: end, teamId: 1234)
        let object = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
        #expect(object["teamId"] as? Int == 1234)
        #expect(object["startDate"] as? String == "1756000000000")
        // Individual accounts keep the documented 0.
        let solo = CursorProvider.usageEventsRequestBody(start: start, end: end)
        let soloObject = try #require(try JSONSerialization.jsonObject(with: solo) as? [String: Any])
        #expect(soloObject["teamId"] as? Int == 0)
    }
}

/// The store must build its providers through the registry that wires the opt-in second reads to preferences.
/// An unwired overload used to win resolution for a bare `all()`, leaving Cursor's usage-events read switched
/// off in the running app while the CLI path had it on — the Cost card showed no Cursor spend and logged nothing.
@Suite struct ProviderRegistryIsWired {
    @Test func theStoreGetsProvidersWiredToTheDefaults() {
        let defaults = UserDefaults(suiteName: "NotchmeterTests.RegistryWiring")!
        defaults.removePersistentDomain(forName: "NotchmeterTests.RegistryWiring")
        defaults.set(true, forKey: "cursorUsageEvents")
        let tools = ProviderRegistry.all(defaults: defaults).map(\.tool)
        #expect(Set(tools) == Set(ToolID.allCases))
        defaults.removePersistentDomain(forName: "NotchmeterTests.RegistryWiring")
    }
}

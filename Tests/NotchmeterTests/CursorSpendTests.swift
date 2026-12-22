import Foundation
import SQLite3
import Testing
@testable import Notchmeter

/// Cursor's spend from the export to the Cost card, through the provider the app actually builds.
///
/// The app used to build `CursorProvider` with its usage-events read hard-wired off: a second, argument-free
/// `ProviderRegistry.all` shadowed the wired one, and the init defaulted the switch to `{ false }`. The export
/// never ran, Cursor never had a `ProviderCost`, and no ordering of the assistants could make the Cost card lead
/// with Cursor. These tests build the provider the way every caller in the app does — no switch passed in — so a
/// construction path that forgets to wire one up fails here.
@Suite(.serialized) struct CursorSpendReachesTheCard {
    init() { Localization.use(language: "en") }

    /// The stub's answers, and every request it was asked, so the Origin header and the paging can be checked.
    final class Exchange: @unchecked Sendable {
        struct Ask: Sendable {
            let url: URL
            let origin: String?
            let page: Int?
            /// The export's `startDate`, in epoch milliseconds as the request states it.
            var start: String? = nil
        }

        var answer: @Sendable (URL, Int) -> (Int, Data) = { _, _ in (200, Data("{}".utf8)) }
        private(set) var asks: [Ask] = []
        private let lock = NSLock()

        func record(_ ask: Ask) {
            lock.lock()
            asks.append(ask)
            lock.unlock()
        }

        var pages: [Int] { asks.compactMap { $0.url == CursorProvider.usageEventsURL ? $0.page : nil } }
        func ask(_ url: URL) -> Ask? { asks.first { $0.url == url } }
    }

    final class StubProtocol: URLProtocol {
        nonisolated(unsafe) static var exchange = Exchange()

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func stopLoading() {}

        /// URLSession hands a POST body to a URLProtocol as a stream, so the page is read back from there.
        static func body(of request: URLRequest) -> Data {
            if let body = request.httpBody { return body }
            guard let stream = request.httpBodyStream else { return Data() }
            stream.open()
            defer { stream.close() }
            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let read = stream.read(&buffer, maxLength: buffer.count)
                if read <= 0 { break }
                data.append(contentsOf: buffer[0..<read])
            }
            return data
        }

        override func startLoading() {
            let object = try? JSONSerialization.jsonObject(with: Self.body(of: request)) as? [String: Any]
            let page = (object?["page"] as? Int) ?? 1
            Self.exchange.record(Exchange.Ask(url: request.url!, origin: request.value(forHTTPHeaderField: "Origin"), page: page,
                                              start: object?["startDate"] as? String))
            let (status, data) = Self.exchange.answer(request.url!, page)
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    static let summary = Data(#"""
    {"membershipType":"pro","limitType":"user","isUnlimited":false,
     "individualUsage":{"plan":{"enabled":true,"used":250,"limit":2000,"totalPercentUsed":12.5}}}
    """#.utf8)

    /// A session token the provider will accept: an unexpired JWT whose subject carries the user id.
    static var token: String { token(user: "user_01ABC") }

    static func token(user: String) -> String {
        let payload = #"{"sub":"auth0|\#(user)","exp":4102444800}"#
        let encoded = Data(payload.utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        return "eyJhbGciOiJIUzI1NiJ9.\(encoded).signature"
    }

    /// Anchored to midday, not to the moment the suite runs: events an hour or two "ago" have to stay on the
    /// same day as `now`, and just after midnight they did not, so the totals moved with the clock.
    static var midday: Date {
        Calendar.current.date(bySettingHour: 12, minute: 0, second: 0, of: Date()) ?? Date()
    }

    /// `midday` is given by a test that has to place its own dates against the same one (a run across midnight
    /// would otherwise read two different days).
    static func events(_ items: [(offset: TimeInterval, cents: Double, model: String)], midday: Date = midday) -> Data {
        let list = items.map { item -> [String: Any] in
            ["timestamp": String(Int(midday.addingTimeInterval(item.offset).timeIntervalSince1970 * 1000)),
             "model": item.model, "tokenUsage": ["inputTokens": 1000, "outputTokens": 100, "totalCents": item.cents]]
        }
        return try! JSONSerialization.data(withJSONObject: ["usageEventsDisplay": list])
    }

    /// The provider as the app builds it: a session and a state database of our own, and no usage-events switch
    /// passed in, so it has to find the setting itself.
    func withCursor(_ name: String, usageEvents: Bool? = nil, wholeExportEvery: TimeInterval = CursorProvider.wholeExportEvery,
                    answer: @escaping @Sendable (URL, Int) -> (Int, Data),
                    _ body: (CursorProvider, CostHistory, UserDefaults, Exchange) async throws -> Void) async throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("notchmeter-cursor-spend-\(name)-\(UUID().uuidString)")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        let database = dir.appendingPathComponent("state.vscdb")
        var handle: OpaquePointer?
        #expect(sqlite3_open(database.path, &handle) == SQLITE_OK)
        sqlite3_exec(handle, "CREATE TABLE ItemTable (key TEXT PRIMARY KEY, value BLOB); INSERT INTO ItemTable VALUES ('cursorAuth/accessToken', '\(Self.token)');", nil, nil, nil)
        sqlite3_close(handle)

        let suite = "NotchmeterTests.CursorSpend.\(name)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        if let usageEvents { defaults.set(usageEvents, forKey: ProviderOptIn.cursorUsageEvents.key) }

        let exchange = Exchange()
        exchange.answer = answer
        StubProtocol.exchange = exchange
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubProtocol.self]
        let history = CostHistory(url: dir.appendingPathComponent("daily-history-v1.jsonl"), tool: .cursor)
        let provider = CursorProvider(session: URLSession(configuration: configuration), stateDatabase: database,
                                      defaults: defaults, history: history, wholeExportEvery: wholeExportEvery)
        try await body(provider, history, defaults, exchange)
    }

    static func answering(_ eventPages: @escaping @Sendable (Int) -> (Int, Data)) -> @Sendable (URL, Int) -> (Int, Data) {
        { url, page in
            switch url {
            case CursorProvider.summaryURL: (200, summary)
            case CursorProvider.teamsURL: (200, Data("{}".utf8))
            case CursorProvider.usageEventsURL: eventPages(page)
            default: (404, Data())
            }
        }
    }

    /// The regression: with nothing passed in, the provider reads the setting, fetches the export, writes Cursor's
    /// days, and the Cost card leads with whichever assistant the user put first. Against the old build the export
    /// is never fetched, `CursorCostReader` answers nil, and the `#require` below fails.
    @Test func theExportIsReadAndItsSpendLeadsTheCardInTheUsersOrder() async throws {
        let export = Self.events([(offset: -3600, cents: 250, model: "claude-4-sonnet"), (offset: -7200, cents: 100, model: "gpt-5")])
        try await withCursor("order", answer: Self.answering { _ in (200, export) }) { provider, history, defaults, exchange in
            let reading = try await provider.fetch()
            #expect(reading.tool == .cursor)
            // Cursor's dashboard POSTs are CSRF-checked; without this header the export answers 403.
            #expect(exchange.ask(CursorProvider.usageEventsURL)?.origin == CursorProvider.origin)
            #expect(exchange.ask(CursorProvider.summaryURL)?.origin == nil)

            let now = Self.midday
            let calendar = Calendar.current
            let today = calendar.startOfDay(for: now)
            let cursor = try #require(CursorCostReader(history: history)
                .read(now: now, daysBack: 30, weekStart: today, calendar: calendar, state: ProviderReadState(readAt: now)))
            #expect(cursor.source == .billingExport)
            #expect(abs(cursor.totals(.today).cost - 3.5) < 1e-9)
            #expect(CursorExportRead.load(from: defaults)?.events == 2)

            let claude = try #require(ProviderCost.build(tool: .claude, source: .localTranscripts,
                                                         days: [today: CostHistory.Record(cost: 6, tokens: TokenBreakdown(input: 900), byModel: [:], byProject: [:])],
                                                         now: now, weekStart: today, calendar: calendar, scannedAt: now))
            let carried: Set<ToolID> = [.claude, .cursor]
            let cursorFirst = CostSelection(all: [claude, cursor], order: [.cursor, .claude, .codex], carried: carried)
            #expect(cursorFirst.providers.map(\.tool) == [.cursor, .claude])
            // The donut's arcs, the legend's rows and the detail block all come off this one list.
            #expect(CostDonut.arcs(cursorFirst.weights(range: .today, mode: .cost)).map(\.tool) == [.cursor, .claude])
            #expect(cursorFirst.providers.first?.tool == .cursor)
            let claudeFirst = CostSelection(all: [claude, cursor], order: [.claude, .cursor, .codex], carried: carried)
            #expect(claudeFirst.providers.map(\.tool) == [.claude, .cursor])
            #expect(CostDonut.arcs(claudeFirst.weights(range: .today, mode: .cost)).map(\.tool) == [.claude, .cursor])
            // The same assistants either way round, so only the order moved. Named before the macro sees it,
            // for the reason CostBreakdownTests gives.
            let drift = abs(cursorFirst.totals(.today).cost - claudeFirst.totals(.today).cost)
            #expect(drift < 1e-9)
        }
    }

    /// A busy seat's 30 days are a dozen pages, and every poll fetched and parsed all of them again (14 requests a
    /// minute on one seat, 2026-12-22). After one whole read the next asks for today alone and lays it over the
    /// days already held: the earlier day stands though the second answer leaves it out, and the team is not asked
    /// for again.
    @Test func aSecondReadAsksForTodayAloneAndKeepsTheDaysBeforeIt() async throws {
        let whole = Self.events([(offset: -3600, cents: 250, model: "gpt-5"), (offset: -26 * 3600.0, cents: 300, model: "gpt-5")])
        let todayOnly = Self.events([(offset: -1800, cents: 50, model: "gpt-5"), (offset: -3600, cents: 250, model: "gpt-5")])
        try await withCursor("tail", answer: Self.answering { _ in (200, whole) }) { provider, history, defaults, exchange in
            _ = try await provider.fetch()
            #expect(CursorExportRead.load(from: defaults)?.events == 2)
            exchange.answer = Self.answering { _ in (200, todayOnly) }
            _ = try await provider.fetch()

            let calendar = Calendar.current
            let today = calendar.startOfDay(for: Date())
            let asks = exchange.asks.filter { $0.url == CursorProvider.usageEventsURL }
            #expect(asks.count == 2)
            #expect(asks.last?.start == String(Int(today.timeIntervalSince1970 * 1000)), "the second read begins today")
            #expect(asks.first?.start != asks.last?.start)
            #expect(exchange.asks.filter { $0.url == CursorProvider.teamsURL }.count == 1)
            #expect(CursorExportRead.load(from: defaults)?.events == 3)
            let days = history.load(calendar: calendar)
            let yesterday = calendar.startOfDay(for: Self.midday.addingTimeInterval(-26 * 3600))
            #expect(abs((days[today]?.cost ?? 0) - 3.0) < 1e-9)
            #expect(abs((days[yesterday]?.cost ?? 0) - 3.0) < 1e-9)
        }
    }

    /// The whole range comes round again once the held export is old enough, so a past day Cursor has since
    /// changed is not kept as it was first read.
    @Test func theWholeRangeIsReadAgainOnceTheHeldExportIsOld() async throws {
        let export = Self.events([(offset: -3600, cents: 250, model: "gpt-5")])
        try await withCursor("whole", wholeExportEvery: 0, answer: Self.answering { _ in (200, export) }) { provider, _, _, exchange in
            _ = try await provider.fetch()
            _ = try await provider.fetch()
            let asks = exchange.asks.filter { $0.url == CursorProvider.usageEventsURL }
            #expect(asks.count == 2)
            #expect(asks.first?.start == asks.last?.start)
            #expect(exchange.asks.filter { $0.url == CursorProvider.teamsURL }.count == 2)
        }
    }

    /// The held export belongs to the account that read it: another account signed in to the editor has its own
    /// 30 days, and laying its today over the first account's earlier days would be a total nobody spent.
    @Test func anotherAccountSignedInReadsTheWholeRangeAgain() async throws {
        let export = Self.events([(offset: -3600, cents: 250, model: "gpt-5")])
        try await withCursor("account", answer: Self.answering { _ in (200, export) }) { provider, _, _, exchange in
            _ = try await provider.fetch()
            var handle: OpaquePointer?
            #expect(sqlite3_open(provider.stateDatabase.path, &handle) == SQLITE_OK)
            sqlite3_exec(handle, "UPDATE ItemTable SET value = '\(Self.token(user: "user_02XYZ"))' WHERE key = 'cursorAuth/accessToken';", nil, nil, nil)
            sqlite3_close(handle)
            _ = try await provider.fetch()
            let asks = exchange.asks.filter { $0.url == CursorProvider.usageEventsURL }
            #expect(asks.count == 2)
            #expect(asks.first?.start == asks.last?.start)
            #expect(exchange.asks.filter { $0.url == CursorProvider.teamsURL }.count == 2)
        }
    }

    /// The seat that reads 0 % on every meter, through the provider as the app builds it: the export gives it a
    /// usual day, Today's spend leads the reading, and the two model meters behind it lose their 0 %. A meter the
    /// export has dollars for is filled from them against its own usual day (0.9.28: Composer here); one it has
    /// none for stays blank, and a ring chosen for it shows it all the same, empty (0.9.27).
    @Test func aSeatMeteredNowhereLeadsWithTodaysSpendAndItsZeroMetersYield() async throws {
        let enterprise = Data(#"""
        {"billingCycleStart":"2026-09-18T00:00:00.000Z","billingCycleEnd":"2026-10-18T00:00:00.000Z",
         "membershipType":"enterprise","limitType":"team","isUnlimited":false,
         "autoModelSelectedDisplayMessage":"You've used 0% of your included total usage",
         "namedModelSelectedDisplayMessage":"You've used 0% of your included API usage",
         "individualUsage":{"overall":{"enabled":false,"used":0,"limit":null,"remaining":null}},
         "teamUsage":{"onDemand":{"enabled":true,"used":876,"limit":null,"remaining":null}}}
        """#.utf8)
        let export = Self.events([(offset: -3600, cents: 876, model: "composer-2.5"), (offset: -3 * 86_400.0, cents: 5000, model: "composer-2.5")])
        let answer: @Sendable (URL, Int) -> (Int, Data) = { url, _ in
            switch url {
            case CursorProvider.summaryURL: (200, enterprise)
            case CursorProvider.teamsURL: (200, Data("{}".utf8))
            case CursorProvider.usageEventsURL: (200, export)
            default: (404, Data())
            }
        }
        try await withCursor("dead-meters", answer: answer) { provider, _, _, _ in
            let reading = try await provider.fetch()
            #expect(reading.windows.map(\.id) == ["spend_today", "included", "cursor_models", "other_models", "team_on_demand"])
            let spentToday = reading.windows[0].usedFraction ?? 0
            #expect(spentToday > 0)
            // Composer is a Cursor model: $8.76 today against the one earlier day's $50.
            let cursorModels = try #require(reading.windows[2].usedFraction)
            let expected = 8.76 / 50
            #expect(abs(cursorModels - expected) < 1e-9)
            #expect(reading.windows[2].isComparison && reading.windows[2].source == .localEstimate)
            #expect(reading.windows[2].note?.hasPrefix("$8.76 of a usual") == true)
            // Nothing picked by name in the history, so Other models has no usual day and stays blank.
            #expect(reading.windows[3].usedFraction == nil)
            #expect(reading.windows[3].note == "Reads 0% on this seat however much it spends; Today's spend carries the reading")
            #expect(RingSelection.windows(of: reading, chosen: ["cursor_models", CombinedWindow.id], hidden: []).map(\.id) == ["cursor_models", "spend_today"])
            // With nothing picked, the windows that have a figure come first: Cursor models now has one.
            #expect(RingSelection.windows(of: reading, chosen: [], hidden: []).map(\.id) == ["spend_today", "cursor_models"])
            // The picker says which choices draw an empty ring.
            #expect(Preferences.ringChoiceTitle(reading.windows[0]) == "Today's spend")
            #expect(Preferences.ringChoiceTitle(reading.windows[2]) == "Cursor models")
            #expect(Preferences.ringChoiceTitle(reading.windows[3]) == "Other models — draws an empty ring")
        }
    }

    /// The same seat once the cycle endpoint carries a real included figure for it: the vendor's figure leads,
    /// *Today's spend* yields by the existing gate without any other change, the two model meters keep their 0 %
    /// (nothing is flowing past a metered window), and the Grok Bot window joins when the seat has one. Every one
    /// of these reads is fail-soft: with the two endpoints refusing, the reading is exactly the one above.
    @Test func aSeatTheCycleEndpointMetersLeadsWithTheVendorsFigureAndTodaysSpendYields() async throws {
        let enterprise = Data(#"""
        {"billingCycleStart":"2026-09-18T00:00:00.000Z","billingCycleEnd":"2026-10-18T00:00:00.000Z",
         "membershipType":"enterprise","limitType":"team","isUnlimited":false,
         "autoModelSelectedDisplayMessage":"You've used 0% of your included total usage",
         "namedModelSelectedDisplayMessage":"You've used 0% of your included API usage",
         "individualUsage":{"overall":{"enabled":false,"used":0,"limit":null,"remaining":null}},
         "teamUsage":{"onDemand":{"enabled":true,"used":876,"limit":null,"remaining":null}}}
        """#.utf8)
        let period = Data(#"{"planUsage":{"totalSpend":1288,"includedSpend":1288,"remaining":712,"limit":2000,"totalPercentUsed":3.7},"billingCycleEnd":"1776470400000"}"#.utf8)
        let sand = Data(#"{"currentPeriodStart":"2026-09-15T00:00:00Z","nextResetTimestampUtc":"2026-09-22T00:00:00Z","usagePercent":12,"includedLimitZero":false}"#.utf8)
        let export = Self.events([(offset: -3600, cents: 876, model: "composer-2.5"), (offset: -3 * 86_400.0, cents: 5000, model: "composer-2.5")])
        let answer: @Sendable (URL, Int) -> (Int, Data) = { url, _ in
            switch url {
            case CursorProvider.summaryURL: (200, enterprise)
            case CursorProvider.periodUsageURL: (200, period)
            case CursorProvider.sandUsageURL: (200, sand)
            case CursorProvider.teamsURL: (200, Data("{}".utf8))
            case CursorProvider.usageEventsURL: (200, export)
            default: (404, Data())
            }
        }
        try await withCursor("cycle-metered", answer: answer) { provider, _, _, exchange in
            let reading = try await provider.fetch()
            #expect(reading.windows.map(\.id) == ["included", "cursor_models", "other_models", "team_on_demand", "grok_bot"])
            #expect(reading.windows[0].usedFraction == 0.644)
            #expect(reading.windows[0].note == "$12.88 of $20")
            #expect(reading.windows[0].resetsAt == DateParsing.iso8601("2026-10-18T00:00:00.000Z"), "the summary's own cycle end is kept")
            #expect(reading.windows[1].usedFraction == 0 && reading.windows[2].usedFraction == 0)
            #expect(reading.windows[4].usedFraction == 0.12)
            // Both dashboard POSTs carry the CSRF Origin like the export does.
            #expect(exchange.ask(CursorProvider.periodUsageURL)?.origin == CursorProvider.origin)
            #expect(exchange.ask(CursorProvider.sandUsageURL)?.origin == CursorProvider.origin)
            #expect(Advisor.mainWindow(of: reading)?.id == "included")
        }
        let refusing: @Sendable (URL, Int) -> (Int, Data) = { url, page in
            url == CursorProvider.periodUsageURL || url == CursorProvider.sandUsageURL ? (403, Data()) : answer(url, page)
        }
        try await withCursor("cycle-refused", answer: refusing) { provider, _, _, exchange in
            let reading = try await provider.fetch()
            #expect(reading.windows.map(\.id) == ["spend_today", "included", "cursor_models", "other_models", "team_on_demand"])
            #expect(exchange.ask(CursorProvider.periodUsageURL) != nil)
        }
        // A seat the summary already meters never asks for the cycle figures at all.
        try await withCursor("cycle-unasked", answer: { url, page in url == CursorProvider.summaryURL ? (200, Self.summary) : answer(url, page) }) { provider, _, _, exchange in
            let reading = try await provider.fetch()
            #expect(reading.windows.first?.usedFraction == 0.125)
            #expect(exchange.ask(CursorProvider.periodUsageURL) == nil)
            #expect(reading.windows.map(\.id).contains("grok_bot"))
        }
    }

    /// An account that was read and billed nothing is not an account nobody read.
    /// The cycle's spend so far, on every kind of seat. One with an allowance already says it against its limit and
    /// gains nothing; one with no published limit gets the *Monthly usage* line, Cursor's own figure where it
    /// publishes one and the export's sum since the cycle began where it does not; one whose team set a member
    /// limit gets a real meter; a free seat that has spent nothing is left as it was.
    @Test func theCyclesSpendIsOnTheCardForEveryKindOfSeat() async throws {
        let iso = ISO8601DateFormatter()
        // One midday for the cycle's dates and the events', so a run across midnight cannot split them.
        let now = Date()
        let midday = Calendar.current.date(bySettingHour: 12, minute: 0, second: 0, of: now) ?? now
        let start = iso.string(from: midday.addingTimeInterval(-10 * 86_400)), end = iso.string(from: midday.addingTimeInterval(20 * 86_400))
        let enterprise = Data("""
        {"billingCycleStart":"\(start)","billingCycleEnd":"\(end)","membershipType":"enterprise","limitType":"team","isUnlimited":false,
         "individualUsage":{"overall":{"enabled":false,"used":0,"limit":null}},"teamUsage":{"onDemand":{"enabled":true,"used":0,"limit":null}}}
        """.utf8)
        // Ten dollars in this cycle, fifty in the one before it. Today's four are stamped a minute ago and not at a
        // fixed hour: the cycle's sum leaves out an event later than now, which one an hour before midday is until
        // eleven, so the sum came to six dollars on every run before then (0.9.17).
        let recent = max(Calendar.current.startOfDay(for: now), now.addingTimeInterval(-60)).timeIntervalSince(midday)
        let export = Self.events([(offset: recent, cents: 400, model: "m"), (offset: -2 * 86_400.0, cents: 600, model: "m"), (offset: -12 * 86_400.0, cents: 5000, model: "m")],
                                 midday: midday)
        func answer(summary: Data, period: (Int, Data), export: Data) -> @Sendable (URL, Int) -> (Int, Data) {
            { url, _ in
                switch url {
                case CursorProvider.summaryURL: (200, summary)
                case CursorProvider.periodUsageURL: period
                case CursorProvider.teamsURL: (200, Data("{}".utf8))
                case CursorProvider.usageEventsURL: (200, export)
                default: (404, Data())
                }
            }
        }
        func included(_ reading: UsageReading) throws -> LimitWindow { try #require(reading.windows.first { $0.id == "included" }) }

        // No limit, and Cursor says what the seat has spent: its figure, to the cent, with Today's spend still leading.
        let published = (200, Data(#"{"spendLimitUsage":{"limitType":"user","individualUsed":30267,"totalSpend":30267}}"#.utf8))
        try await withCursor("monthly-published", answer: answer(summary: enterprise, period: published, export: export)) { provider, _, _, _ in
            let reading = try await provider.fetch()
            #expect(reading.windows.first?.id == "spend_today")
            let window = try included(reading)
            #expect(window.label == "Monthly usage")
            #expect(window.note == "$302.67 so far, no limit set")
            #expect(window.amountUSD == 302.67 && window.usedFraction == nil)
            #expect(window.source == .vendorEndpoint)
        }
        // No limit, and Cursor publishes no cycle figure: the export since the cycle began.
        try await withCursor("monthly-summed", answer: answer(summary: enterprise, period: (404, Data()), export: export)) { provider, _, _, _ in
            let window = try included(try await provider.fetch())
            #expect(window.label == "Monthly usage")
            #expect(window.note == "$10 so far this cycle", "not the fifty dollars of the cycle before")
            #expect(window.source == .localEstimate)
        }
        // A limit the team set for the member: a real meter, which leads, and Today's spend yields to it.
        let capped = (200, Data(#"{"spendLimitUsage":{"limitType":"user","individualUsed":30267,"individualLimit":50000}}"#.utf8))
        try await withCursor("monthly-capped", answer: answer(summary: enterprise, period: capped, export: export)) { provider, _, _, _ in
            let reading = try await provider.fetch()
            #expect(reading.windows.first?.id == "included")
            #expect(reading.windows.first?.note == "$302.67 of $500")
            #expect(abs((reading.windows.first?.usedFraction ?? 0) - 0.605) < 0.001)
        }
        // A seat with an allowance already says the cycle's spend against it, and is not asked twice.
        try await withCursor("monthly-pro", answer: answer(summary: Self.summary, period: published, export: export)) { provider, _, _, exchange in
            let window = try included(try await provider.fetch())
            #expect(window.label == "Included usage")
            #expect(window.note == "$2.50 of $20")
            #expect(exchange.ask(CursorProvider.periodUsageURL) == nil)
        }
        // A free seat that has spent nothing is left as it was.
        let free = Data(#"{"membershipType":"free","individualUsage":{"plan":{"enabled":false,"used":0,"limit":0}}}"#.utf8)
        let nothing = try JSONSerialization.data(withJSONObject: ["usageEventsDisplay": [Any]()])
        try await withCursor("monthly-free", answer: answer(summary: free, period: (200, Data(#"{"spendLimitUsage":{"limitType":"user","individualUsed":0}}"#.utf8)), export: nothing)) { provider, _, _, _ in
            let window = try included(try await provider.fetch())
            #expect(window.label == "Included usage")
            #expect(window.amountUSD == nil)
        }
    }

    @Test func anEmptyExportSaysSoRatherThanClaimingNothingWasRead() async throws {
        try await withCursor("empty", answer: Self.answering { _ in (200, Data(#"{"usageEventsDisplay":[]}"#.utf8)) }) { provider, history, defaults, _ in
            _ = try await provider.fetch()
            let read = try #require(CursorExportRead.load(from: defaults))
            #expect(read.events == 0)
            #expect(read.problem == nil)
            #expect(history.load().isEmpty)
            let gaps = CostAbsence.gaps(carried: [.cursor], reporting: [], cursorUsageEvents: true, cursorExport: read,
                                        problems: [:], nothingLocal: [])
            #expect(gaps.map(\.text) == ["Cursor: nothing used in the last 30 days"])
            let included = CursorExportRead(readAt: Date(), events: 12, costUSD: 0)
            #expect(CostAbsence.reason(for: .cursor, cursorUsageEvents: true, cursorExport: included, problem: nil, nothingLocal: false)
                == .nothingBilled(events: 12))
            #expect(CostAbsence.nothingBilled(events: 12).text == "12 usage events in the last 30 days, none of them billed")
        }
    }

    /// An HTTP 200 whose body this build cannot read used to be written down as a clean read of $0: the export
    /// parsed to no events, the card said "nothing used in the last 30 days", and today's line in the daily-totals
    /// file was never written. It is a failed read, named on the card like a refusal is.
    @Test func anExportInAShapeThisBuildCannotReadIsAFailedReadNotAnEmptyOne() async throws {
        let renamed = Data(#"{"usageEventsDisplayV2":[{"timestamp":"1756728000000","model":"gpt-5","tokenUsage":{"totalCents":250}}]}"#.utf8)
        try await withCursor("renamed", answer: Self.answering { _ in (200, renamed) }) { provider, history, defaults, _ in
            let reading = try await provider.fetch()
            #expect(!reading.windows.contains(where: { $0.id == "spend_today" }))
            let read = try #require(CursorExportRead.load(from: defaults))
            #expect(read.events == 0)
            #expect(read.problem == "its usage export came back in a shape Notchmeter could not read")
            #expect(history.load().isEmpty)
            let gaps = CostAbsence.gaps(carried: [.cursor], reporting: [], cursorUsageEvents: true, cursorExport: read,
                                        problems: [:], nothingLocal: [])
            #expect(gaps.map(\.text) == ["Cursor: its usage export came back in a shape Notchmeter could not read"])
        }
    }

    /// The same on a later page, with nothing from the pages before it written: a partial fold would be an
    /// understated today row, which is the same confident-low figure by another route.
    @Test func anUnreadablePageAnywhereInTheExportFailsTheWholeRead() async throws {
        let full = Self.events((0..<CursorProvider.eventPageSize).map { _ in (offset: -3600, cents: 1, model: "gpt-5") })
        let renamed = Data(#"{"usageEventsDisplayV2":[]}"#.utf8)
        try await withCursor("renamed-later", answer: Self.answering { page in (200, page == 1 ? full : renamed) }) { provider, history, defaults, exchange in
            _ = try await provider.fetch()
            #expect(exchange.pages == [1, 2])
            let read = try #require(CursorExportRead.load(from: defaults))
            #expect(read.events == 0)
            #expect(read.problem != nil)
            #expect(history.load().isEmpty)
        }
    }

    /// A refusal used to reach the log and nowhere else, and the card said "no spend read yet" for it.
    @Test func aRefusedExportReachesTheCardAndNotJustTheLog() async throws {
        try await withCursor("refused", answer: Self.answering { _ in (403, Data()) }) { provider, history, defaults, _ in
            // The refusal is the second read's alone: the reading itself still stands.
            let reading = try await provider.fetch()
            #expect(reading.windows.first?.usedFraction == 0.125)
            #expect(history.load().isEmpty)
            let read = try #require(CursorExportRead.load(from: defaults))
            #expect(read.events == 0)
            let gaps = CostAbsence.gaps(carried: [.cursor], reporting: [], cursorUsageEvents: true, cursorExport: read,
                                        problems: [:], nothingLocal: [])
            #expect(gaps.map(\.text) == ["Cursor: cursor.com refused its usage export (HTTP 403)"])
        }
    }

    /// The switch still switches it off, and off means no request at all.
    @Test func theSettingStillTurnsTheSecondReadOff() async throws {
        try await withCursor("off", usageEvents: false, answer: Self.answering { _ in (200, Self.events([(offset: -3600, cents: 250, model: "gpt-5")])) }) { provider, history, defaults, exchange in
            _ = try await provider.fetch()
            #expect(exchange.ask(CursorProvider.usageEventsURL) == nil)
            #expect(history.load().isEmpty)
            #expect(CursorExportRead.load(from: defaults) == nil)
            #expect(CostAbsence.reason(for: .cursor, cursorUsageEvents: false, cursorExport: nil, problem: nil, nothingLocal: false)
                == .settingOff("Also read Cursor's usage events"))
        }
    }

    /// A full page means there is more to come: an account busier than one page used to be quietly understated.
    @Test func everyPageOfTheExportIsRead() async throws {
        let full = Self.events((0..<CursorProvider.eventPageSize).map { _ in (offset: -3600, cents: 1, model: "gpt-5") })
        let tail = Self.events([(offset: -7200, cents: 50, model: "gpt-5")])
        try await withCursor("pages", answer: Self.answering { page in (200, page == 1 ? full : tail) }) { provider, _, defaults, exchange in
            _ = try await provider.fetch()
            #expect(exchange.pages == [1, 2])
            #expect(CursorExportRead.load(from: defaults)?.events == CursorProvider.eventPageSize + 1)
            #expect(abs((CursorExportRead.load(from: defaults)?.costUSD ?? 0) - 5.5) < 1e-9)
        }
    }

    /// The last page is the one the server sent short, in rows, not in the events that parsed from it: one row on a
    /// full page with a timestamp in a spelling this build does not read used to end the export on that page.
    @Test func aRowThatDoesNotParseDoesNotEndTheExport() async throws {
        var rows = (0..<CursorProvider.eventPageSize - 1).map { _ -> [String: Any] in
            ["timestamp": String(Int(Self.midday.addingTimeInterval(-3600).timeIntervalSince1970 * 1000)), "model": "gpt-5",
             "tokenUsage": ["totalCents": 1]]
        }
        rows.append(["timestamp": "2026-09-19T12:00:00Z", "model": "gpt-5", "tokenUsage": ["totalCents": 1]])
        let full = try JSONSerialization.data(withJSONObject: ["usageEventsDisplay": rows])
        let tail = Self.events([(offset: -7200, cents: 50, model: "gpt-5")])
        try await withCursor("skipped-row", answer: Self.answering { page in (200, page == 1 ? full : tail) }) { provider, _, defaults, exchange in
            _ = try await provider.fetch()
            #expect(exchange.pages == [1, 2])
            let read = try #require(CursorExportRead.load(from: defaults))
            // The first page's 499 readable rows and the tail's one.
            let readEvents = CursorProvider.eventPageSize
            #expect(read.events == readEvents)
            #expect(read.problem == nil)
        }
    }

    /// A server that ignores `page` answers the same events forever. Stopping is a short total; carrying on would
    /// be an invented one.
    @Test func aServerThatIgnoresThePageIsNotCountedTwice() async throws {
        let full = Self.events((0..<CursorProvider.eventPageSize).map { _ in (offset: -3600, cents: 1, model: "gpt-5") })
        try await withCursor("repeats", answer: Self.answering { _ in (200, full) }) { provider, _, defaults, exchange in
            _ = try await provider.fetch()
            #expect(exchange.pages == [1, 2])
            #expect(CursorExportRead.load(from: defaults)?.events == CursorProvider.eventPageSize)
        }
    }
}

/// The daily-totals file is shared: Claude's transcripts and Cursor's export both write their own series into it.
/// Compaction used to rewrite the whole file from the calling tool's records, so the first compacted Cursor write
/// would have deleted every Claude day (and the other way round). Nothing reached it while the Cursor export never
/// ran; making the export work arms it.
@Suite struct SharedDailyHistory {
    var utc: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }

    func days(_ count: Int, from: Date, cost: Double) -> [Date: CostHistory.Record] {
        (0..<count).reduce(into: [:]) { days, offset in
            guard let day = utc.date(byAdding: .day, value: -offset, to: from) else { return }
            days[day] = CostHistory.Record(cost: cost + Double(offset) / 100, tokens: TokenBreakdown(input: 10), byModel: [:], byProject: [:])
        }
    }

    @Test func compactingOneToolsDaysKeepsEveryOtherTools() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("notchmeter-shared-history-\(UUID().uuidString)")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        let url = dir.appendingPathComponent("daily-history-v1.jsonl")
        let today = utc.startOfDay(for: Date())
        let claude = CostHistory(url: url, tool: .claude)
        let cursor = CostHistory(url: url, tool: .cursor)

        let claudeDays = days(10, from: today, cost: 1)
        claude.record(claudeDays, existing: [:], calendar: utc)
        #expect(claude.load(calendar: utc).count == 10)

        // Past the compaction threshold, which rewrites the whole file rather than appending to it.
        let cursorDays = days(CostHistory.compactAbove + 1, from: today, cost: 0.5)
        cursor.record(cursorDays, existing: [:], calendar: utc)
        #expect(cursor.load(calendar: utc).count == CostHistory.compactAbove + 1)
        #expect(claude.load(calendar: utc).count == 10)
        #expect(abs((claude.load(calendar: utc)[today]?.cost ?? 0) - 1) < 1e-9)
        // And the file is compacted: one line per tool and day, not a line per write.
        let lines = try Data(contentsOf: url).split(separator: 0x0A).count
        #expect(lines == CostHistory.compactAbove + 11)
    }
}

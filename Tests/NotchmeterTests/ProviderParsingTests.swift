import Foundation
import Testing
@testable import Notchmeter

@Suite struct ClaudeParsing {
    init() { Localization.use(language: "en") }

    @Test func parsesSessionWeeklyAndScopedLimits() throws {
        let json = """
        {"five_hour":{"utilization":9.0,"resets_at":"2026-09-02T02:50:00.313Z"},
         "seven_day":{"utilization":3,"resets_at":"2026-09-03T21:00:00.313Z"},
         "seven_day_opus":null,"seven_day_sonnet":null,
         "nimbus_quill":{"utilization":0,"resets_at":"2026-09-03T21:00:00.313Z"},
         "limits":[{"kind":"weekly_scoped","percent":4,"resets_at":"2026-09-03T21:00:00.313Z","scope":{"model":{"display_name":"Fable"}}},
                   {"kind":"other","percent":50}],
         "extra_usage":{"is_enabled":false,"monthly_limit":null,"used_credits":null,"utilization":null}}
        """
        let reading = try ClaudeProvider.parseUsage(Data(json.utf8), plan: "Max 5x", now: Date(timeIntervalSince1970: 0))
        let labels: [String] = reading.windows.map(\.label)
        #expect(labels == ["Session", "Weekly", "Fable"])
        let models: [String?] = reading.windows.map(\.model)
        #expect(models == [nil, nil, "Fable"])
        #expect(reading.windows[0].usedFraction == 0.09)
        #expect(reading.windows[0].periodDuration == Period.fiveHours)
        #expect(reading.windows[1].periodDuration == Period.week)
        #expect(reading.windows[2].usedFraction == 0.04)
        #expect(reading.windows[2].resetsAt == DateParsing.iso8601("2026-09-03T21:00:00.313Z"))
        #expect(reading.plan == "Max 5x")
    }

    @Test func legacyModelKeysAndExtraUsage() throws {
        let json = """
        {"five_hour":{"utilization":50,"resets_at":"2026-09-01T23:00:00Z"},
         "seven_day_sonnet":{"utilization":10,"resets_at":"2026-09-01T23:00:00Z"},
         "extra_usage":{"is_enabled":true,"monthly_limit":4000,"used_credits":1000,"utilization":25}}
        """
        let reading = try ClaudeProvider.parseUsage(Data(json.utf8), plan: nil)
        let labels: [String] = reading.windows.map(\.label)
        #expect(labels == ["Session", "Sonnet", "Extra usage"])
        #expect(reading.windows[2].usedFraction == 0.25)
        #expect(reading.windows[2].note == "$10.00 of $40")
    }

    @Test func rejectsEmptyResponse() {
        #expect(throws: ProviderError.self) {
            try ClaudeProvider.parseUsage(Data("{}".utf8), plan: nil)
        }
    }

    @Test func buildsWindowsFromUnifiedRateLimitHeaders() throws {
        let headers: [String: String] = [
            "Anthropic-Ratelimit-Unified-5h-Utilization": "0.22",
            "anthropic-ratelimit-unified-5h-reset": "1786518600",
            "anthropic-ratelimit-unified-7d-utilization": " 0.03",
            "anthropic-ratelimit-unified-7d-reset": "1787058000",
            "anthropic-ratelimit-unified-overage-utilization": "0.0",
        ]
        let response = try #require(HTTPURLResponse(url: ClaudeProvider.usageURL, statusCode: 200, httpVersion: nil, headerFields: headers))
        let windows = ClaudeProvider.rateLimitWindows(from: response)
        let labels: [String] = windows.map(\.label)
        #expect(labels == ["Session", "Weekly"])
        #expect(windows[0].id == "five_hour")
        #expect(windows[0].usedFraction == 0.22)
        #expect(windows[0].resetsAt == Date(timeIntervalSince1970: 1_786_518_600))
        #expect(windows[0].periodDuration == Period.fiveHours)
        #expect(windows[0].note == "From rate-limit headers")
        #expect(windows[1].usedFraction == 0.03)
        #expect(windows[1].resetsAt == Date(timeIntervalSince1970: 1_787_058_000))
        #expect(windows[1].periodDuration == Period.week)

        #expect(ClaudeProvider.rateLimitWindows { _ in nil }.isEmpty)
        let partial = ClaudeProvider.rateLimitWindows { $0 == "anthropic-ratelimit-unified-7d-utilization" ? "1.4" : nil }
        let cappedAtOne: [Double?] = partial.map(\.usedFraction)
        #expect(cappedAtOne == [1])
        #expect(partial[0].resetsAt == nil)
        #expect(ClaudeProvider.rateLimitWindows { _ in "n/a" }.isEmpty)
    }

    @Test func parsesCredentialsAndPlanTier() throws {
        let json = """
        {"claudeAiOauth":{"accessToken":"sk-ant-oat01-test","refreshToken":"x","expiresAt":1756771200000,"scopes":["user:inference"],"subscriptionType":"max","rateLimitTier":"default_claude_max_5x"}}
        """
        let credentials = try ClaudeProvider.parseCredentials(Data(json.utf8))
        #expect(credentials.accessToken == "sk-ant-oat01-test")
        #expect(credentials.expiresAt == Date(timeIntervalSince1970: 1_756_771_200))
        #expect(Naming.plan(subscriptionType: credentials.subscriptionType, rateLimitTier: credentials.rateLimitTier) == "Max 5x")
        #expect(Naming.plan(subscriptionType: "pro", rateLimitTier: nil) == "Pro")
        #expect(Naming.plan(subscriptionType: nil, rateLimitTier: "x") == nil)
    }
}

@Suite struct CodexParsing {
    init() { Localization.use(language: "en") }

    @Test func parsesBackendWindows() throws {
        let json = """
        {"plan_type":"free","rate_limit":{"primary_window":{"used_percent":12,"reset_at":1759352940,"limit_window_seconds":18000},
                                          "secondary_window":null},
         "credits":{"has_credits":false,"unlimited":false,"balance":null}}
        """
        let reading = try CodexProvider.parseBackend(Data(json.utf8), now: Date(timeIntervalSince1970: 1_759_000_000))
        #expect(reading.plan == "Free")
        let labels: [String] = reading.windows.map(\.label)
        #expect(labels == ["Session", "Weekly"])
        #expect(reading.windows[0].usedFraction == 0.12)
        #expect(reading.windows[0].resetsAt == Date(timeIntervalSince1970: 1_759_352_940))
        #expect(reading.windows[0].periodDuration == 18000)
        #expect(reading.windows[1].usedFraction == nil)
        #expect(reading.windows[1].note == "No data")
    }

    /// An Enterprise workspace that caps Codex by spend: no rate windows at all, the figures under
    /// `spend_control.individual_limit` (the shape the endpoint answered with on 2026-12-07).
    @Test func readsEnterpriseSpendControl() throws {
        let json = """
        {"plan_type":"ent26","rate_limit":null,"code_review_rate_limit":null,"additional_rate_limits":null,
         "credits":{"has_credits":true,"unlimited":false,"overage_limit_reached":false,"balance":null},
         "spend_control":{"reached":false,"individual_limit":{"source":"workspace_spend_controls","unit":"usd","limit":"50",
           "used":"11.601925015449524","remaining":"38.398074984550476","used_percent":23,"remaining_percent":77,
           "reset_after_seconds":2077511,"reset_at":1798761601}}}
        """
        let reading = try CodexProvider.parseBackend(Data(json.utf8))
        #expect(reading.plan == "Enterprise")
        let ids: [String] = reading.windows.map(\.id)
        #expect(ids == ["spend_limit"])
        let spend = try #require(reading.windows.first)
        #expect(spend.label == "Spend limit")
        let expected: Double = 11.601925015449524 / 50
        #expect(abs((spend.usedFraction ?? 0) - expected) < 1e-9)
        #expect(spend.amountUSD == 11.601925015449524)
        #expect(spend.resetsAt == Date(timeIntervalSince1970: 1_798_761_601))
        #expect(spend.rawUsedPercent == nil)
        // The cap states no length. It resets at 00:00:01 UTC on 1 January, so the month it counts is December.
        let december: TimeInterval = 31 * 86400
        #expect(spend.periodDuration == december)
        #expect(spend.source == .localEstimate)
        #expect(spend.note == "$11.60 of $50 · 31-day window inferred from its resets")
    }

    /// The month is the calendar one that ends at the reset, whatever its length, and only a reset at the top of
    /// a UTC month is read as one.
    @Test func theSpendCapsMonthIsTheOneEndingAtItsReset() {
        func utc(_ text: String) -> Date { ISO8601DateFormatter().date(from: text)! }
        let day: TimeInterval = 86400
        #expect(CodexProvider.spendLimitPeriod(resetsAt: utc("2027-01-01T00:00:01Z")) == 31 * day)
        #expect(CodexProvider.spendLimitPeriod(resetsAt: utc("2027-03-01T00:00:00Z")) == 28 * day)
        #expect(CodexProvider.spendLimitPeriod(resetsAt: utc("2028-03-01T00:00:01Z")) == 29 * day)
        #expect(CodexProvider.spendLimitPeriod(resetsAt: utc("2027-05-01T00:00:01Z")) == 30 * day)
        #expect(CodexProvider.spendLimitPeriod(resetsAt: utc("2027-01-15T00:00:01Z")) == nil)
        #expect(CodexProvider.spendLimitPeriod(resetsAt: utc("2027-01-01T08:00:00Z")) == nil)

        // A cap with no reset, or one off the month's first minute, keeps the vendor's tag and gets no length.
        let limit: [String: Any] = ["unit": "usd", "limit": "50", "used": "5", "reset_at": 1_799_971_201]
        let midMonth = CodexProvider.spendLimitWindow(limit, reached: false, source: .vendorEndpoint)
        #expect(midMonth?.periodDuration == nil)
        #expect(midMonth?.source == .vendorEndpoint)
        #expect(midMonth?.note == "$5 of $50")
    }

    @Test func spendControlBesideRateWindowsKeepsThePair() throws {
        let json = """
        {"plan_type":"enterprise","rate_limit":{"primary_window":{"used_percent":12,"reset_at":1759352940,"limit_window_seconds":18000}},
         "spend_control":{"reached":true,"individual_limit":{"unit":"usd","limit":"50","used":"50.4","used_percent":100}}}
        """
        let reading = try CodexProvider.parseBackend(Data(json.utf8))
        let ids: [String] = reading.windows.map(\.id)
        #expect(ids == ["session", "weekly", "spend_limit"])
        let spend = try #require(reading.windows.last)
        #expect(spend.usedFraction == 1)
        let over: Double = 50.4 / 50 * 100
        #expect(abs((spend.rawUsedPercent ?? 0) - over) < 1e-9)
    }

    /// The percents are whole numbers, so a cap the workspace says is reached can still read 99.
    @Test func aReachedCapBelowItsFigureReadsFull() throws {
        let json = """
        {"plan_type":"ent26","rate_limit":null,
         "spend_control":{"reached":true,"individual_limit":{"unit":"usd","limit":"50","used":"49.5","used_percent":99}}}
        """
        let spend = try #require(CodexProvider.parseBackend(Data(json.utf8)).windows.first)
        #expect(spend.usedFraction == 1)
        #expect(spend.rawUsedPercent == nil)
    }

    @Test func aCreditCapIsNotCalledDollars() throws {
        let json = """
        {"plan_type":"ent26","rate_limit":null,"rate_limit_reached_type":"workspace_member_usage_limit_reached",
         "spend_control":{"reached":false,"individual_limit":{"unit":"credit","limit":"1200","used":"1150.5","used_percent":96,"reset_at":1798761601}}}
        """
        let spend = try #require(CodexProvider.parseBackend(Data(json.utf8)).windows.first)
        #expect(spend.id == "spend_limit")
        #expect(spend.amountUSD == nil)
        #expect(spend.note?.contains("$") == false)
        #expect(spend.note?.contains("credits") == true)
        #expect(spend.usedFraction == 1)
    }

    /// The rollout's `SpendControlLimitSnapshot`: `remaining_percent` and `resets_at`, unit in camelCase.
    @Test func aRolloutSnapshotCarriesTheSpendCap() throws {
        let limits: [String: Any] = [
            "primary": NSNull(), "secondary": NSNull(), "plan_type": "ent26", "spend_control_reached": false,
            "individual_limit": ["unit": "usd", "limit": "50", "used": "12.5", "remaining_percent": 75, "resets_at": 1_798_761_601],
        ]
        let observed = Date(timeIntervalSince1970: 1_796_000_000)
        let reading = try CodexProvider.reading(from: limits, observedAt: observed, now: observed)
        let ids: [String] = reading.windows.map(\.id)
        #expect(ids == ["spend_limit"])
        let spend = try #require(reading.windows.first)
        #expect(spend.usedFraction == 0.25)
        #expect(spend.amountUSD == 12.5)
        #expect(spend.source == .localSnapshot)
        #expect(spend.resetsAt == Date(timeIntervalSince1970: 1_798_761_601))
        let december: TimeInterval = 31 * 86400
        #expect(spend.periodDuration == december)

        let later = Date(timeIntervalSince1970: 1_799_000_000)
        let afterReset = try CodexProvider.reading(from: limits, observedAt: observed, now: later)
        #expect(afterReset.windows.first?.usedFraction == 0)
    }

    @Test func aRolloutWithNoFigureAtAllIsStillNoReading() {
        let limits: [String: Any] = ["primary": NSNull(), "secondary": NSNull(), "individual_limit": NSNull(), "plan_type": "ent26"]
        #expect(throws: ProviderError.self) { try CodexProvider.reading(from: limits, observedAt: Date(), now: Date()) }
    }

    @Test func emptySpendControlStillFailsTheGuard() {
        let json = """
        {"plan_type":"ent26","rate_limit":null,"spend_control":{"reached":false,"individual_limit":null}}
        """
        #expect(throws: ProviderError.self) { try CodexProvider.parseBackend(Data(json.utf8)) }
    }

    @Test func classifiesWindowsByDuration() throws {
        let json = """
        {"plan_type":"plus","rate_limit":{"primary_window":{"used_percent":40,"reset_at":1759352940,"limit_window_seconds":604800}}}
        """
        let reading = try CodexProvider.parseBackend(Data(json.utf8))
        #expect(reading.windows[0].note == "No data")
        #expect(reading.windows[1].label == "Weekly")
        #expect(reading.windows[1].usedFraction == 0.4)

        let monthly = """
        {"plan_type":"free","rate_limit":{"primary_window":{"used_percent":0,"reset_at":1759352940,"limit_window_seconds":2592000},"secondary_window":null}}
        """
        let free = try CodexProvider.parseBackend(Data(monthly.utf8))
        let labels: [String] = free.windows.map(\.label)
        #expect(labels == ["Session", "Monthly"])
        #expect(free.windows[1].periodDuration == 2_592_000)
        let fourteenDays: Double = 14 * 86400
        let fortnight = CodexProvider.windowKind(seconds: fourteenDays, fallbackIsWeekly: false)
        #expect(fortnight.label.text == "14-day")
    }

    @Test func parsesAuthWithAccountFromIdToken() throws {
        let payload = #"{"https://api.openai.com/auth":{"chatgpt_account_id":"acct_123"},"exp":1900000000}"#
        let encoded = Data(payload.utf8).base64EncodedString().replacingOccurrences(of: "=", with: "")
        let json = """
        {"auth_mode":"chatgpt","tokens":{"access_token":"h.\(encoded).s","refresh_token":"r","id_token":"h.\(encoded).s"},"last_refresh":"2026-08-31T04:34:00Z"}
        """
        let auth = try CodexProvider.parseAuth(Data(json.utf8))
        #expect(auth.accountID == "acct_123")
        #expect(auth.expiresAt == Date(timeIntervalSince1970: 1_900_000_000))
        #expect(throws: ProviderError.self) {
            try CodexProvider.parseAuth(Data(#"{"OPENAI_API_KEY":"sk-x","tokens":null}"#.utf8))
        }
    }

    @Test func readsRolloutTailAndWindows() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("notchmeter-codex-\(UUID().uuidString)")
        let day = dir.appendingPathComponent("sessions/2026/09/01")
        try FileManager.default.createDirectory(at: day, withIntermediateDirectories: true)
        let rollout = day.appendingPathComponent("rollout-2026-09-01T10-00-00-abc.jsonl")
        let lines = [
            #"{"timestamp":"2026-09-01T10:00:00.000Z","type":"session_meta","payload":{"id":"abc"}}"#,
            #"{"timestamp":"2026-09-01T10:00:05.000Z","type":"event_msg","payload":{"type":"token_count","info":null,"rate_limits":{"primary":{"used_percent":12.5,"window_minutes":300,"resets_at":1756725000},"secondary":{"used_percent":3,"window_minutes":10080,"resets_at":1757200000},"plan_type":"plus"}}}"#,
            #"{"timestamp":"2026-09-01T10:00:09.000Z","type":"event_msg","payload":{"type":"token_count","info":null,"rate_limits":{"primary":{"used_percent":14,"window_minutes":300,"resets_at":1756725000},"secondary":{"used_percent":3.5,"window_minutes":10080,"resets_at":1757200000},"plan_type":"plus"}}}"#,
        ]
        try lines.joined(separator: "\n").write(to: rollout, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: dir) }

        let found = try #require(CodexProvider.latestRateLimits(in: rollout))
        #expect(found.observedAt == DateParsing.iso8601("2026-09-01T10:00:09.000Z"))
        let reading = try CodexProvider.reading(from: found.limits, observedAt: found.observedAt, now: Date(timeIntervalSince1970: 1_756_720_000))
        let labels: [String] = reading.windows.map(\.label)
        #expect(labels == ["Session", "Weekly"])
        #expect(reading.windows[0].usedFraction == 0.14)
        #expect(reading.windows[0].periodDuration == 18000)
        #expect(reading.plan == "Plus")
        let listed = CodexProvider.recentRollouts(in: dir.appendingPathComponent("sessions"), limit: 8)
        let listedPaths: [String] = listed.map { $0.resolvingSymlinksInPath().path }
        let rolloutPath: [String] = [rollout.resolvingSymlinksInPath().path]
        #expect(listedPaths == rolloutPath)
    }

    @Test func labelsWindows() {
        #expect(CodexProvider.label(forMinutes: 300).text == "Session")
        #expect(CodexProvider.label(forMinutes: 10080).text == "Weekly")
        #expect(CodexProvider.label(forMinutes: 1440).text == "1-day")
        #expect(CodexProvider.label(forMinutes: 90).text == "90-minute")
    }
}

@Suite struct PaceProjection {
    init() { Localization.use(language: "en") }

    let resetsAt = Date(timeIntervalSince1970: 100_000)

    @Test func projectsAtCurrentRate() throws {
        // 27% through a 5-hour window with 9% used → 33% projected → ~67% left.
        let period = Period.fiveHours
        let now = resetsAt.addingTimeInterval(-period * 0.73)
        let result = try #require(Pace.evaluate(usedFraction: 0.09, resetsAt: resetsAt, period: period, now: now))
        #expect(result.status == .ahead)
        #expect(abs(result.projectedFraction - 0.333) < 0.01)
        let window = LimitWindow(id: "s", label: "Session", usedFraction: 0.09, resetsAt: resetsAt, periodDuration: period)
        #expect(Pace.note(for: window, now: now)?.text == "~67% left at reset")
        let elapsed: Double = Pace.elapsedFraction(resetsAt: resetsAt, period: period, now: now) ?? 0
        #expect(abs(elapsed - 0.27) < 0.001)
    }

    @Test func flagsRunningOut() throws {
        let period = Period.fiveHours
        let now = resetsAt.addingTimeInterval(-period * 0.5)
        let result = try #require(Pace.evaluate(usedFraction: 0.8, resetsAt: resetsAt, period: period, now: now))
        #expect(result.status == .behind)
        let eta = try #require(Pace.secondsToRunOut(usedFraction: 0.8, resetsAt: resetsAt, period: period, now: now))
        #expect(abs(eta - period * 0.125) < 1)
    }

    @Test func tooEarlyOrExpiredGivesNothing() {
        #expect(Pace.evaluate(usedFraction: 0.5, resetsAt: resetsAt, period: Period.fiveHours, now: resetsAt.addingTimeInterval(-Period.fiveHours + 10)) == nil)
        #expect(Pace.evaluate(usedFraction: 0.5, resetsAt: resetsAt, period: Period.fiveHours, now: resetsAt.addingTimeInterval(5)) == nil)
    }
}

@Suite struct ResetFormatting {
    init() { Localization.use(language: "en") }

    var calendar: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "America/New_York")!
        return c
    }

    @Test func countdownAndExactTimes() throws {
        let now = try #require(calendar.date(from: DateComponents(year: 2026, month: 9, day: 1, hour: 19, minute: 10)))
        let tonight = try #require(calendar.date(from: DateComponents(year: 2026, month: 9, day: 1, hour: 22, minute: 50)))
        let thursday = try #require(calendar.date(from: DateComponents(year: 2026, month: 9, day: 3, hour: 17, minute: 0)))
        #expect(ResetText.line(resetsAt: tonight, hasLimit: true, display: .countdown, timeFormat: .auto, now: now, calendar: calendar) == "Resets in 3h 40m")
        #expect(ResetText.line(resetsAt: tonight, hasLimit: true, display: .exact, timeFormat: .twelveHour, now: now, calendar: calendar) == "Resets today at 10:50 PM")
        #expect(ResetText.line(resetsAt: thursday, hasLimit: true, display: .exact, timeFormat: .twentyFourHour, now: now, calendar: calendar) == "Resets Sep 3 at 17:00")
        #expect(ResetText.line(resetsAt: thursday, hasLimit: true, display: .countdown, timeFormat: .auto, now: now, calendar: calendar) == "Resets in 1d 21h")
        #expect(ResetText.line(resetsAt: nil, hasLimit: false, display: .exact, timeFormat: .auto, now: now, calendar: calendar) == "No limit published")
        #expect(ResetText.duration(45) == "45s")
    }
}

@Suite struct CostScanning {
    @Test func pricesAndDedupesTranscriptLines() throws {
        let line = #"{"type":"assistant","timestamp":"2026-09-01T15:00:00.000Z","requestId":"req_1","message":{"id":"msg_1","model":"claude-opus-4-1-20250805","usage":{"input_tokens":1000,"output_tokens":100,"cache_creation_input_tokens":200,"cache_read_input_tokens":50000}}}"#
        let entry = try #require(ClaudeCostScanner.parseLine(Data(line.utf8)))
        #expect(entry.tokens == TokenBreakdown(input: 1000, cacheWrite5m: 200, cacheWrite1h: 0, cacheRead: 50000, output: 100))
        // The message id alone; the request id beside it is not part of the key (docs/accuracy.md, "One entry per response").
        #expect(entry.dedupeKey == "msg_1")
        let cost = try #require(ModelPricing.cost(of: entry.tokens, model: entry.model))
        // 1000 × $15 + 100 × $75 + 200 × $18.75 + 50000 × $1.50, all per million.
        let priced: Double = 0.015 + 0.0075 + 0.00375 + 0.075
        #expect(abs(cost - priced) < 1e-9)

        let file = Data("\(line)\n\(line)\n{\"type\":\"user\"}\n".utf8)
        let entries = ClaudeCostScanner.parseFile(file)
        #expect(entries.count == 2)
        #expect(ClaudeCostScanner.dedupe(entries).count == 1)
    }

    @Test func breaksDownCacheTiersAndSyntheticModels() throws {
        let line = #"{"timestamp":"2026-09-01T15:00:00Z","message":{"id":"m","model":"<synthetic>","usage":{"input_tokens":1,"output_tokens":2,"cache_creation":{"ephemeral_5m_input_tokens":10,"ephemeral_1h_input_tokens":20}}}}"#
        let entry = try #require(ClaudeCostScanner.parseLine(Data(line.utf8)))
        #expect(entry.model == nil)
        #expect(entry.tokens.cacheWrite5m == 10)
        #expect(entry.tokens.cacheWrite1h == 20)
        // A line with a message id and no request id is grouped by the id like any other.
        #expect(entry.dedupeKey == "m")
    }

    /// Bedrock names a model behind its region or behind `global.`, and it is the same model at the same row.
    @Test func aBedrockIdFindsItsModelWhateverItsRegion() {
        for id in ["anthropic.claude-opus-5-6-v1:0", "us.anthropic.claude-opus-5-6-v1:0", "global.anthropic.claude-opus-5-6-v1:0", "apac.anthropic.claude-opus-5-6-v1:0"] {
            #expect(ModelPricing.normalize(id) == "claude-opus-5-6-v1:0")
            #expect(ModelPricing.rates(for: id) == ModelPricing.rates(for: "claude-opus-5-6"))
        }
    }

    @Test func summarizesByLocalDay() {
        let calendar = Calendar.current
        let now = calendar.date(from: DateComponents(year: 2026, month: 9, day: 1, hour: 12))!
        let entries = [
            UsageEntry(timestamp: now.addingTimeInterval(-3600), model: "claude-sonnet-5", tokens: TokenBreakdown(input: 1_000_000), costUSD: nil, dedupeKey: nil),
            UsageEntry(timestamp: now.addingTimeInterval(-86400), model: nil, tokens: TokenBreakdown(output: 10), costUSD: 1.5, dedupeKey: nil),
            UsageEntry(timestamp: now.addingTimeInterval(-40 * 86400), model: "claude-sonnet-5", tokens: TokenBreakdown(input: 1_000_000), costUSD: nil, dedupeKey: nil),
            UsageEntry(timestamp: now, model: "claude-unknown-9", tokens: TokenBreakdown(input: 5), costUSD: nil, dedupeKey: nil),
        ]
        let summary = ClaudeCostScanner.summarize(entries, now: now, daysBack: 30)
        #expect(summary.today == 2.0)
        #expect(summary.yesterday == 1.5)
        #expect(summary.last30Days == 3.5)
        #expect(summary.daily.count == 30)
        #expect(summary.daily.last?.cost == 2.0)
        #expect(summary.unpricedModels == ["claude-unknown-9"])
    }

    @Test func normalizesModelIds() {
        #expect(ModelPricing.rates(for: "anthropic.claude-opus-4-5-20251101") == ModelPricing.opus5)
        #expect(ModelPricing.rates(for: "claude-fable-5-1") == ModelPricing.fable51)
        // 5.2 has a row of its own: without one the id is a prefix match for `claude-fable-5`, a quarter too dear.
        #expect(ModelPricing.rates(for: "claude-fable-5-2") == ModelPricing.fable52)
        #expect(ModelPricing.rates(for: "claude-mythos-5-2-20261109") == ModelPricing.fable52)
        #expect(ModelPricing.rates(for: "claude-fable-5") == ModelPricing.fable5)
        // A Fable the table has never heard of takes the family's newest row.
        #expect(ModelPricing.rates(for: "claude-fable-9") == ModelPricing.fable52)
        // 5.6 has rows of its own too: without them the ids are prefix matches for `claude-opus-5` and
        // `claude-sonnet-5`, whose cache reads cost two and a half times and twice as much.
        #expect(ModelPricing.rates(for: "claude-opus-5-6") == ModelPricing.opus56)
        #expect(ModelPricing.rates(for: "us.anthropic.claude-opus-5-6", speed: "fast") == ModelPricing.opus56Fast)
        #expect(ModelPricing.rates(for: "claude-sonnet-5-6") == ModelPricing.sonnet56)
        #expect(ModelPricing.rates(for: "claude-opus-5") == ModelPricing.opus5)
        #expect(ModelPricing.rates(for: "claude-sonnet-5") == ModelPricing.sonnet5)
        #expect(ModelPricing.rates(for: "claude-opus-9") == ModelPricing.opus56)
        #expect(ModelPricing.rates(for: "claude-sonnet-9") == ModelPricing.sonnet56)
        #expect(ModelPricing.rates(for: "claude-sonnet-4-5@20250929") == ModelPricing.sonnetLegacy)
        #expect(ModelPricing.rates(for: "claude-haiku-9") == ModelPricing.haiku45)
        #expect(ModelPricing.rates(for: "gpt-5") == nil)
    }
}


/// Codex plan names, the Codex home resolution, and the snapshot's provenance tag.
@Suite struct CodexRoundTwo {
    init() { Localization.use(language: "en") }

    @Test func planSlugsMapToChatGPTNames() throws {
        #expect(Naming.codexPlan("self_serve_business_prolite") == "Business Premium")
        #expect(Naming.codexPlan("plus") == "Plus")
        #expect(Naming.codexPlan("PRO") == "Pro")
        #expect(Naming.codexPlan("team") == "Team")
        #expect(Naming.codexPlan("enterprise") == "Enterprise")
        #expect(Naming.codexPlan("edu") == "Edu")
        #expect(Naming.codexPlan("some_new_tier") == "Some New Tier")
        let json = #"{"plan_type":"self_serve_business_prolite","rate_limit":{"primary_window":{"used_percent":1,"reset_at":1759352940,"limit_window_seconds":18000}}}"#
        let backend = try CodexProvider.parseBackend(Data(json.utf8))
        #expect(backend.plan == "Business Premium")
        let limits: [String: Any] = ["primary": ["used_percent": 5, "window_minutes": 300, "resets_at": 1_800_000_000], "plan_type": "self_serve_business_prolite"]
        let snapshot = try CodexProvider.reading(from: limits, observedAt: Date(timeIntervalSince1970: 1_756_720_000), now: Date(timeIntervalSince1970: 1_756_720_100))
        #expect(snapshot.plan == "Business Premium")
        #expect(snapshot.windows[0].source == .localSnapshot)
        #expect(snapshot.windows[0].source.tag == "snapshot")
    }

    /// The snapshot fallback names windows by length, as the backend read does, and keeps the same placeholders:
    /// a monthly or weekly-only plan's lone primary window is not a "session", and the set never drops to one.
    @Test func aSnapshotClassifiesItsWindowsByLengthLikeTheBackend() throws {
        let at = Date(timeIntervalSince1970: 1_756_720_000)
        let monthly: [String: Any] = ["primary": ["used_percent": 0, "window_minutes": 43200, "resets_at": 1_800_000_000]]
        let free = try CodexProvider.reading(from: monthly, observedAt: at, now: at)
        #expect(free.windows.map(\.id) == ["session", "monthly"])
        #expect(free.windows[0].usedFraction == nil)
        let weekly: [String: Any] = ["primary": ["used_percent": 40, "window_minutes": 10080, "resets_at": 1_800_000_000]]
        let weeklyOnly = try CodexProvider.reading(from: weekly, observedAt: at, now: at)
        #expect(weeklyOnly.windows.map(\.id) == ["session", "weekly"])
        #expect(weeklyOnly.windows[1].usedFraction == 0.4)
    }

    /// A newer rollout line that carries only credits must not hide the older line's windows.
    @Test func theScanSkipsARateLimitsLineWithNoWindows() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let rollout = dir.appendingPathComponent("rollout.jsonl")
        let lines = [
            #"{"timestamp":"2026-09-01T10:00:05.000Z","payload":{"type":"token_count","rate_limits":{"primary":{"used_percent":20,"window_minutes":300},"secondary":{"used_percent":5,"window_minutes":10080}}}}"#,
            #"{"timestamp":"2026-09-01T10:00:09.000Z","payload":{"type":"token_count","rate_limits":{"primary":null,"secondary":null,"credits":{"has_credits":false}}}}"#,
        ]
        try lines.joined(separator: "\n").write(to: rollout, atomically: true, encoding: .utf8)
        let found = try #require(CodexProvider.latestRateLimits(in: rollout))
        #expect(found.observedAt == DateParsing.iso8601("2026-09-01T10:00:05.000Z"))
    }

    @Test func aCreditsBalanceSentAsAStringIsRead() throws {
        let json = #"{"rate_limit":{"primary_window":{"used_percent":1,"limit_window_seconds":18000}},"credits":{"has_credits":true,"unlimited":false,"balance":"12.50"}}"#
        let reading = try CodexProvider.parseBackend(Data(json.utf8))
        let credits = reading.windows.first { $0.id == "credits" }
        // A balance left, not money spent: it reads in the note and never as spend beside a ring.
        #expect(credits?.amountUSD == nil)
        #expect(credits?.note == "$12.50 remaining")
    }

    /// A body with no measured window is not a reading, as the snapshot read already held. The backend read used
    /// to make two "No data" placeholders into one, which the store then cached over the last good figures. A
    /// per-model pair on its own still counts, and does not cost the main pair its placeholders.
    @Test func aBackendBodyWithNoMeasuredWindowIsNotAReading() throws {
        let bothNull = #"{"plan_type":"plus","rate_limit":{"primary_window":null,"secondary_window":null}}"#
        #expect(throws: ProviderError.parse("Codex reported no usage windows")) {
            try CodexProvider.parseBackend(Data(bothNull.utf8))
        }
        let renamed = #"{"plan_type":"plus","rate_limits":{"primary_window":{"used_percent":40,"limit_window_seconds":18000}}}"#
        #expect(throws: ProviderError.parse("Codex reported no usage windows")) {
            try CodexProvider.parseBackend(Data(renamed.utf8))
        }
        let sparkOnly = """
        {"plan_type":"plus","rate_limit":{"primary_window":null,"secondary_window":null},
         "additional_rate_limits":[{"limit_name":"GPT-5.3-Codex-Spark","rate_limit":{"primary_window":{"used_percent":30,"limit_window_seconds":18000},
                                    "secondary_window":{"used_percent":5,"limit_window_seconds":604800}}}]}
        """
        let spark = try CodexProvider.parseBackend(Data(sparkOnly.utf8))
        #expect(spark.windows.prefix(2).map(\.usedFraction) == [nil, nil])
        #expect(spark.windows.prefix(2).map(\.note) == ["No data", "No data"])
        #expect(spark.windows.dropFirst(2).map(\.usedFraction) == [0.3, 0.05])
    }

    /// The one branch of `fetch()` with no fallback: a 200 that parses to nothing now reads the rollouts on disk,
    /// as an expired login, a refusal, a server error and a dead network already did.
    @Test func aBackendAnswerWithNoWindowsFallsBackToTheRollouts() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("notchmeter-codex-fallback-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("sessions"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data(#"{"tokens":{"access_token":"not-a-jwt","account_id":"acct_1"}}"#.utf8).write(to: dir.appendingPathComponent("auth.json"))
        let line = #"{"timestamp":"2026-09-01T10:00:05.000Z","payload":{"type":"token_count","rate_limits":{"primary":{"used_percent":20,"window_minutes":300,"resets_at":1900000000},"secondary":{"used_percent":5,"window_minutes":10080,"resets_at":1900000000}}}}"#
        try line.write(to: dir.appendingPathComponent("sessions/rollout.jsonl"), atomically: true, encoding: .utf8)
        BackendStub.body = Data(#"{"plan_type":"plus","rate_limit":{"primary_window":null,"secondary_window":null}}"#.utf8)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [BackendStub.self]
        let provider = CodexProvider(session: URLSession(configuration: configuration), root: dir, readResetCredits: { false })
        let reading = try await provider.fetch()
        #expect(reading.windows.map(\.id) == ["session", "weekly"])
        #expect(reading.windows.map(\.usedFraction) == [0.2, 0.05])
        #expect(reading.windows.allSatisfy { $0.source == .localSnapshot })
        #expect(reading.observedAt == DateParsing.iso8601("2026-09-01T10:00:05.000Z"))
    }

    /// Answers every request with HTTP 200 and one fixed body.
    final class BackendStub: URLProtocol {
        nonisolated(unsafe) static var body = Data()

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func stopLoading() {}
        override func startLoading() {
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Self.body)
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    @Test func homeFollowsCodexHomeThenTheConfigFolderThenTheDotFolder() {
        let home = URL(fileURLWithPath: "/Users/me")
        let fromCodexHome = CodexProvider.defaultHome(environment: ["CODEX_HOME": "/srv/codex", "TERM": "x"], home: home, exists: { _ in false })
        #expect(fromCodexHome.path == "/srv/codex")
        let fromATildePath = CodexProvider.defaultHome(environment: ["CODEX_HOME": "~/cx", "TERM": "x"], home: home, exists: { _ in false })
        let expandedTilde = ("~/cx" as NSString).expandingTildeInPath
        #expect(fromATildePath.path == expandedTilde)
        let fromTheConfigFolder = CodexProvider.defaultHome(environment: ["TERM": "x"], home: home, exists: { $0.path == "/Users/me/.config/codex" })
        #expect(fromTheConfigFolder.path == "/Users/me/.config/codex")
        let fromTheDotFolder = CodexProvider.defaultHome(environment: ["TERM": "x"], home: home, exists: { _ in false })
        #expect(fromTheDotFolder.path == "/Users/me/.codex")
        #expect(ProcessEnvironment.value("NOTCHMETER_TEST_MISSING", environment: ["TERM": "x"]) == nil)
        #expect(ProcessEnvironment.value("A", environment: ["A": "b"]) == "b")
        #expect(ProcessEnvironment.value("A", environment: ["A": ""]) == nil)
    }
}

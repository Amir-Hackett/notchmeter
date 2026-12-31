import Foundation
import Testing
@testable import Notchmeter

/// The engine that runs every tool's cost scanner. Each scanner reads its own source and answers with its own
/// ProviderCost, so one that is empty, stale or missing entirely cannot empty or delay another; the figures at
/// the top of the summary are the providers added up.
@Suite struct CostEngineScans {
    init() { Localization.use(language: "en") }

    let now = DateParsing.iso8601("2026-09-01T15:00:00Z")!

    var utc: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }

    /// One Sonnet 5 line: 1000 × $2 + 200 × $10 + 3000 × $2.50 + 2000 × $4 + 40000 × $0.20 per million = $0.0275.
    static let claudeLine = #"""
    {"type":"assistant","timestamp":"2026-09-01T13:30:00.000Z","requestId":"req_b","message":{"id":"msg_b","model":"claude-sonnet-5","usage":{"input_tokens":1000,"output_tokens":200,"cache_read_input_tokens":40000,"cache_creation":{"ephemeral_5m_input_tokens":3000,"ephemeral_1h_input_tokens":2000},"inference_geo":"global"}}}
    """#

    /// A scratch home with a Claude transcript, no Codex sessions, and Cursor and Copilot history files that may be
    /// empty. Every reader points into the scratch home, so a real history under Application Support never leaks in.
    func makeEngine(cursorDays: [Date: CostHistory.Record] = [:], copilotDays: [Date: CostHistory.Record] = [:]) throws -> (engine: CostEngine, home: URL) {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("notchmeter-engine-\(UUID().uuidString)")
        let project = home.appendingPathComponent("claude/projects/-Users-someone-notchmeter")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        try Data(Self.claudeLine.utf8).write(to: project.appendingPathComponent("session.jsonl"))
        let cursorHistory = CostHistory(url: home.appendingPathComponent("cursor.jsonl"), tool: .cursor)
        if !cursorDays.isEmpty { cursorHistory.record(cursorDays, existing: [:], calendar: utc) }
        let copilotHistory = CostHistory(url: home.appendingPathComponent("copilot.jsonl"), tool: .copilot)
        if !copilotDays.isEmpty { copilotHistory.record(copilotDays, existing: [:], calendar: utc) }
        let engine = CostEngine(
            claude: ClaudeCostScanner(roots: [home.appendingPathComponent("claude")], cacheURL: nil, history: nil),
            codex: CodexCostScanner(root: home.appendingPathComponent("no-codex-here"), history: nil),
            cursor: CursorCostReader(history: cursorHistory),
            copilot: CopilotCostReader(history: copilotHistory))
        return (engine, home)
    }

    @Test func aToolWithNothingToSayLeavesTheOthersAlone() async throws {
        let (engine, home) = try makeEngine()
        defer { try? FileManager.default.removeItem(at: home) }
        let summary = await engine.scan(now: now, calendar: utc)
        // Codex has no sessions and Cursor no export: neither is a zero row, both are simply absent.
        let scanned = summary.providers.map(\.tool)
        #expect(scanned == [.claude])
        #expect(summary.provider(.codex) == nil)
        #expect(summary.provider(.cursor) == nil)
        #expect(abs(summary.today - 0.0275) < 1e-9)
        #expect(abs(summary.totals(.last30Days).cost - 0.0275) < 1e-9)
        #expect(summary.providers.first?.source == .localTranscripts)
    }

    /// `--probe` prices every tool the app does, not Claude alone, and passes each one's own problem along.
    @Test func theProbePricesEveryTool() async throws {
        let day = CostHistory.Record(cost: 1.25, tokens: TokenBreakdown(input: 4000), byModel: [:], byProject: [:])
        let (engine, home) = try makeEngine(cursorDays: [utc.startOfDay(for: now): day])
        defer { try? FileManager.default.removeItem(at: home) }
        let cost = await Probe.cost(engine: engine, statuses: [.cursor: .failed("signed out", cached: nil)], now: now, calendar: utc)
        #expect(cost.providers.map(\.tool) == [.claude, .cursor])
        #expect(abs(cost.today - 1.2775) < 1e-9)
        #expect(cost.provider(.cursor)?.problem == "signed out")
    }

    @Test func theTopFiguresAreEveryProviderAddedUp() async throws {
        let day = utc.startOfDay(for: now)
        let yesterday = utc.date(byAdding: .day, value: -1, to: day)!
        let cursorDays = [day: CostHistory.Record(cost: 1.25, tokens: TokenBreakdown(input: 4000, output: 400), byModel: ["gpt-5.3-codex": 1.25], byProject: [:]),
                          yesterday: CostHistory.Record(cost: 0.5, tokens: TokenBreakdown(input: 1000), byModel: [:], byProject: [:])]
        let (engine, home) = try makeEngine(cursorDays: cursorDays)
        defer { try? FileManager.default.removeItem(at: home) }
        let summary = await engine.scan(reads: [.cursor: ProviderReadState(readAt: now.addingTimeInterval(-120))], now: now, calendar: utc)
        let scanned = summary.providers.map(\.tool)
        let sources = summary.providers.map(\.source)
        #expect(scanned == [.claude, .cursor])
        #expect(sources == [.localTranscripts, .billingExport])
        // Claude's transcript and Cursor's export, added up: the same pair of figures reads as today's total,
        // as the last row of the daily series, and (with yesterday's 0.5) as the thirty-day total.
        let bothToday = 0.0275 + 1.25
        let bothOverThirtyDays = 0.0275 + 1.75
        #expect(abs(summary.today - bothToday) < 1e-9)
        #expect(abs(summary.yesterday - 0.5) < 1e-9)
        #expect(abs(summary.last30Days - bothOverThirtyDays) < 1e-9)
        #expect(summary.daily.count == 30)
        let lastDay = summary.daily.last?.cost ?? 0
        #expect(abs(lastDay - bothToday) < 1e-9)
        // Each tool keeps its own figures beside the total.
        let claudeToday = summary.provider(.claude)?.totals(.today).cost ?? 0
        let cursorToday = summary.provider(.cursor)?.totals(.today).cost ?? 0
        #expect(abs(claudeToday - 0.0275) < 1e-9)
        #expect(abs(cursorToday - 1.25) < 1e-9)
        #expect(summary.provider(.cursor)?.scannedAt == now.addingTimeInterval(-120))
        // The models of both tools rank together in the total.
        let ranked = summary.totals(.last30Days).models.map(\.name)
        #expect(ranked == ["gpt-5.3-codex", "claude-sonnet-5"])
    }

    /// A tool the user has turned off, or one that cannot report spend at all, is never scanned.
    @Test func onlyTheToolsAskedForAreScanned() async throws {
        let day = utc.startOfDay(for: now)
        let (engine, home) = try makeEngine(cursorDays: [day: CostHistory.Record(cost: 1.25, tokens: TokenBreakdown(), byModel: [:], byProject: [:])])
        defer { try? FileManager.default.removeItem(at: home) }
        let cursorOnly = await engine.scan(tools: [.cursor], now: now, calendar: utc)
        let scanned = cursorOnly.providers.map(\.tool)
        #expect(scanned == [.cursor])
        #expect(abs(cursorOnly.today - 1.25) < 1e-9)
        let none = await engine.scan(tools: [], now: now, calendar: utc)
        #expect(none.providers.isEmpty)
        #expect(none.today == 0)
        #expect(none.scannedAt == now)
    }

    /// The tool that publishes neither a price nor a priced count never reaches the engine at all. Copilot joined
    /// with GitHub's June 2026 move to AI credits, a cent a credit at GitHub's published rate, and OpenCode with its
    /// own database, whose every turn records its tokens, its model and the cost OpenCode put on it.
    @Test func onlyTheToolsWithASourceCanReportSpend() {
        let reportingCost = ToolID.allCases.filter(\.reportsCost)
        let withASource: [ToolID] = [.claude, .codex, .cursor, .copilot, .opencode]
        #expect(reportingCost == withASource)
        #expect(ToolID.copilot.reportsCost == true)
        #expect(ToolID.antigravity.reportsCost == false)
        #expect(ToolID.gemini.reportsCost == false, "Gemini CLI meters the same Google quota, in requests, not dollars")
        #expect(ToolID.kimi.reportsCost == false, "Kimi publishes counts and ratios of an allowance, never a price")
    }

    /// Copilot's row is the credits the provider folded into the daily history, a cent a credit, tagged as the
    /// vendor's own count rather than an export: the day is this Mac's observation.
    @Test func copilotCreditsAreAVendorCountRow() async throws {
        let day = utc.startOfDay(for: now)
        let copilotDays = [day: CostHistory.Record(cost: 0.31, tokens: TokenBreakdown(), byModel: [:], byProject: [:])]
        let (engine, home) = try makeEngine(copilotDays: copilotDays)
        defer { try? FileManager.default.removeItem(at: home) }
        let summary = await engine.scan(reads: [.copilot: ProviderReadState(readAt: now.addingTimeInterval(-60))], now: now, calendar: utc)
        let scanned = summary.providers.map(\.tool)
        #expect(scanned == [.claude, .copilot])
        let copilot = try #require(summary.provider(.copilot))
        #expect(copilot.source == .vendorCredits)
        #expect(copilot.source.isEstimate)
        #expect(copilot.source.shortLabel == "credits")
        #expect(copilot.source.provenance(of: .copilot) == "Copilot from GitHub's own credit count at a cent a credit, on the day each rise was seen")
        #expect(abs(copilot.totals(.today).cost - 0.31) < 1e-9)
        #expect(copilot.lastHour == nil)
        #expect(copilot.scannedAt == now.addingTimeInterval(-60))
        // A seat with no credits written down has no row rather than a zero one.
        let none = await engine.scan(tools: [.copilot], now: now.addingTimeInterval(-40 * 86400), calendar: utc)
        #expect(none.providers.isEmpty)
    }

    /// A tool whose vendor read failed keeps its last figures and carries the failure, rather than reading as fresh.
    @Test func aProviderCarriesItsOwnFreshnessAndProblem() async throws {
        let day = utc.startOfDay(for: now)
        let (engine, home) = try makeEngine(cursorDays: [day: CostHistory.Record(cost: 2, tokens: TokenBreakdown(), byModel: [:], byProject: [:])])
        defer { try? FileManager.default.removeItem(at: home) }
        let threeDays = 3.0 * 86400
        let stale = ProviderReadState(readAt: now.addingTimeInterval(-threeDays), problem: "Cursor's login has expired")
        let summary = await engine.scan(reads: [.cursor: stale], now: now, calendar: utc)
        let cursor = try #require(summary.provider(.cursor))
        #expect(cursor.problem == "Cursor's login has expired")
        #expect(cursor.scannedAt == now.addingTimeInterval(-threeDays))
        #expect(abs(cursor.totals(.today).cost - 2) < 1e-9)
        // The Claude scan is untouched by it.
        #expect(summary.provider(.claude)?.problem == nil)
        let claudeToday = summary.provider(.claude)?.totals(.today).cost ?? 0
        #expect(abs(claudeToday - 0.0275) < 1e-9)
    }
}

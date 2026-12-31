import Foundation
import Testing
@testable import Notchmeter

/// How the daily-history file is written: what a failed append may and may not do to the days already in it, and
/// three writers on one file at once.
///
/// Until 2026-09-19 a failed `FileHandle(forWritingTo:)` on an existing file fell through to
/// `appended.write(to: url, options: .atomic)`, which replaced the whole history with the handful of lines that
/// had just changed: every day older than the transcripts, gone, with nothing to rebuild it from. The append is
/// now an `open(2)` with O_CREAT, so the only file that branch was meant for (none yet) needs no fallback, and a
/// failure leaves the file alone until the next scan tries again.
@Suite struct DailyHistoryWrites {
    static let utc: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }()

    static func days(_ range: Range<Int>, from: Date, cost: Double) -> [Date: CostHistory.Record] {
        range.reduce(into: [:]) { days, offset in
            guard let day = utc.date(byAdding: .day, value: -offset, to: from) else { return }
            days[day] = CostHistory.Record(cost: cost + Double(offset) / 100, tokens: TokenBreakdown(input: 10), byModel: [:], byProject: [:])
        }
    }

    static func directory(_ name: String) throws -> URL {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("notchmeter-\(name)-\(UUID().uuidString)")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// A day's price sources are written with it and read back; a line an older build wrote names none. The day is
    /// appended again when the lines still on disk are priced under a source the line on file does not name (a
    /// catalog update re-priced them after half the transcripts were gone), keeping the larger total and naming
    /// both sources, and not again on the next scan, whose sources the file already names.
    @Test func aDaysPriceSourcesAreKeptAndGrowWithoutRewritingTheDayEachScan() throws {
        let dir = try Self.directory("history-sources")
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("daily.jsonl")
        let history = CostHistory(url: file, tool: .claude)
        let day = Self.utc.startOfDay(for: DateParsing.iso8601("2026-09-20T12:00:00Z")!)
        let built = PriceSource.builtIn("2026-09-24")
        let catalog = PriceSource.catalog("2026-10-01")
        func record(_ cost: Double, _ sources: Set<PriceSource>) -> CostHistory.Record {
            CostHistory.Record(cost: cost, tokens: TokenBreakdown(input: Int(cost * 10)), byModel: [:], byProject: [:], priceSources: sources)
        }
        func lines() throws -> [String] { String(decoding: try Data(contentsOf: file), as: UTF8.self).split(separator: "\n").map(String.init) }
        history.record([day: record(10, [built])], existing: [:], calendar: Self.utc)
        #expect(history.load(calendar: Self.utc)[day]?.priceSources == [built])
        #expect(try lines().count == 1)
        #expect(try lines().first?.contains(#""priceSources":["builtIn:2026-09-24"]"#) == true)
        var known = history.load(calendar: Self.utc)
        history.record([day: record(4.5, [catalog])], existing: known, calendar: Self.utc)
        #expect(try lines().count == 2)
        #expect(try lines().last?.contains(#""priceSources":["builtIn:2026-09-24","catalog:2026-10-01"]"#) == true)
        known = history.load(calendar: Self.utc)
        #expect(known[day]?.cost == 10)
        #expect(known[day]?.priceSources == [built, catalog])
        history.record([day: record(4.5, [catalog])], existing: known, calendar: Self.utc)
        #expect(try lines().count == 2)
        // Lines as an older build wrote them, and as this one does, both read.
        let tokens = #""tokens":{"input":1,"cacheWrite5m":0,"cacheWrite1h":0,"cacheRead":0,"output":0}"#
        let older = Data(#"{"day":"2026-09-19","tool":"claude","cost":1,\#(tokens),"byModel":{},"byProject":{}}"#.utf8)
        #expect(CostHistory.parse(older, tool: .claude, calendar: Self.utc).values.first?.priceSources == [])
        let dated = Data(#"{"day":"2026-09-19","tool":"claude","cost":1,\#(tokens),"byModel":{},"byProject":{},"priceSources":["builtIn:2026-09-24","family"]}"#.utf8)
        #expect(CostHistory.parse(dated, tool: .claude, calendar: Self.utc).values.first?.priceSources == [built, .family])
    }

    /// Through every layer: a day of transcripts priced at an override, the override corrected under the same name,
    /// and the file. A transcript deleted before the next correction keeps the day at the figure it had.
    @Test func aCorrectedOverrideLowersTheSavedDayWhileItsTurnsAreStillThere() async throws {
        let dir = try Self.directory("history-seal")
        defer { try? FileManager.default.removeItem(at: dir); ModelPricing.overrides = [:] }
        let projects = dir.appendingPathComponent("projects/-Users-x-app")
        try FileManager.default.createDirectory(at: projects, withIntermediateDirectories: true)
        let now = DateParsing.iso8601("2026-09-20T15:00:00Z")!
        let day = Self.utc.startOfDay(for: now)
        func write(_ name: String, at time: String, input: Int) throws {
            try Data(#"{"type":"assistant","timestamp":"2026-09-20T\#(time):00.000Z","requestId":"\#(name)","message":{"id":"\#(name)","model":"claude-opus-5","usage":{"input_tokens":\#(input),"output_tokens":1}}}"#.utf8)
                .write(to: projects.appendingPathComponent("\(name).jsonl"))
        }
        try write("a", at: "10:00", input: 1_000_000)
        try write("b", at: "11:00", input: 1_000_000)
        let file = dir.appendingPathComponent("daily.jsonl"), cache = dir.appendingPathComponent("cache.json")
        let history = CostHistory(url: file, tool: .claude)
        // A scanner of its own each time, so the turns come back from the cache on disk as well as from the transcripts.
        func saved(at input: Double) async -> CostHistory.Record? {
            ModelPricing.overrides = ["claude-opus-5": ModelRates(input: input, output: 0)]
            _ = await ClaudeCostScanner(roots: [dir.appendingPathComponent("projects")], cacheURL: cache, history: history).scan(now: now, calendar: Self.utc)
            return history.load(calendar: Self.utc)[day]
        }
        func lines() throws -> Int { String(decoding: try Data(contentsOf: file), as: UTF8.self).split(separator: "\n").count }
        let wrong = await saved(at: 4)
        #expect(wrong?.cost == 8)
        #expect(wrong?.seal != nil)
        #expect(await saved(at: 4) == wrong)
        #expect(try lines() == 1)
        let right = await saved(at: 3)
        #expect(right?.cost == 6)
        #expect(right?.priceSources == [.overrides])
        #expect(right?.seal == wrong?.seal)
        try FileManager.default.removeItem(at: projects.appendingPathComponent("b.jsonl"))
        try write("c", at: "12:00", input: 1_500_000)
        #expect(await saved(at: 2) == right)
        #expect(try lines() == 2)
    }

    /// A line an older build wrote has no seal. One that still matches the turns on disk is given theirs, once; one
    /// that does not is left alone.
    @Test func aLineFromAnOlderBuildIsSealedOnceWhereItStillMatches() throws {
        let dir = try Self.directory("history-unsealed")
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("daily.jsonl")
        let history = CostHistory(url: file, tool: .claude)
        let day = Self.utc.startOfDay(for: DateParsing.iso8601("2026-09-20T12:00:00Z")!)
        func record(_ input: Int) -> CostHistory.Record {
            CostHistory.Record(cost: 1, tokens: TokenBreakdown(input: input), byModel: ["m": 1], byProject: [:], priceSources: [.overrides])
        }
        var live = record(10)
        live.turns.add(at: day.addingTimeInterval(60), TokenBreakdown(input: 10), ["m"])
        func lines() throws -> Int { String(decoding: try Data(contentsOf: file), as: UTF8.self).split(separator: "\n").count }
        history.record([day: record(20)], existing: [:], calendar: Self.utc)
        history.record([day: live], existing: history.load(calendar: Self.utc), calendar: Self.utc)
        #expect(try lines() == 1)
        #expect(history.load(calendar: Self.utc)[day]?.seal == nil)
        history.record([day: record(10)], existing: [:], calendar: Self.utc)
        for _ in 0..<2 { history.record([day: live], existing: history.load(calendar: Self.utc), calendar: Self.utc) }
        #expect(try lines() == 3)
        #expect(history.load(calendar: Self.utc)[day]?.seal == live.turns.seal)
    }

    /// A turn that started before the last one saved and finished after it, for less than a line is worth. The day is
    /// saved again with a seal over both, so a corrected price still reaches it; a day that lost a turn is not.
    @Test func aDayThatGainsAnEarlierTurnIsSealedAgainHoweverLittleItCost() throws {
        let dir = try Self.directory("history-outgrown")
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("daily.jsonl")
        let history = CostHistory(url: file, tool: .opencode)
        let day = Self.utc.startOfDay(for: DateParsing.iso8601("2026-12-20T12:00:00Z")!)
        /// The day at so many dollars a million tokens, one turn a minute; a turn of a model with no price costs nothing.
        func record(_ turns: [(minute: Double, input: Int, priced: Bool)], rate: Double) -> CostHistory.Record {
            var record = CostHistory.Record(cost: 0, tokens: TokenBreakdown(), byModel: [:], byProject: [:], priceSources: [.overrides])
            for turn in turns {
                let cost = turn.priced ? Double(turn.input) / 1_000_000 * rate : 0, model = turn.priced ? "m" : "local"
                record.cost += cost
                record.tokens.input += turn.input
                record.byModel[model, default: 0] += cost
                record.byModelTokens[model, default: 0] += turn.input
                record.turns.add(at: day.addingTimeInterval(turn.minute * 60), TokenBreakdown(input: turn.input), [model])
            }
            return record
        }
        func save(_ record: CostHistory.Record) throws -> (lines: Int, day: CostHistory.Record?) {
            history.record([day: record], existing: history.load(calendar: Self.utc), calendar: Self.utc)
            let lines = String(decoding: try Data(contentsOf: file), as: UTF8.self).split(separator: "\n").count
            return (lines, history.load(calendar: Self.utc)[day])
        }
        let late = (minute: 1.0, input: 1_000_000, priced: true), early = (minute: 0.0, input: 100, priced: true)
        let unpriced = (minute: 0.5, input: 5_000, priced: false)
        #expect(try save(record([late], rate: 1.75)).lines == 1)
        for _ in 0..<2 {
            let grown = try save(record([early, late], rate: 1.75))
            #expect(grown.lines == 2)
            #expect(grown.day?.seal == record([early, late], rate: 1.75).turns.seal)
        }
        #expect(try save(record([early, unpriced, late], rate: 1.75)).lines == 3)
        // Gone again, at the same cost: a deleted turn, so the line keeps its tokens and its seal.
        let lost = try save(record([early, late], rate: 1.75))
        #expect(lost.lines == 3)
        #expect(lost.day?.tokens.input == 1_005_100)
        #expect(try save(record([early, late], rate: 1)).lines == 3)
        let corrected = try save(record([early, unpriced, late], rate: 1))
        #expect(corrected.lines == 4)
        #expect(abs((corrected.day?.cost ?? 0) - 1.0001) < 0.000001)
        // Every turn gone and another of the same size here, at an earlier time: no growth, and no later price lowers it.
        let kept = corrected.day?.seal
        let other = [(minute: 0.7, input: 1_000_000, priced: true), (minute: 0.8, input: 100, priced: true), (minute: 0.9, input: 5_000, priced: false)]
        for rate in [1, 0.5] {
            let replaced = try save(record(other, rate: rate))
            #expect(replaced.lines == 4)
            #expect(replaced.day?.seal == kept)
        }
    }

    /// A line can be written again for its metering or its price table alone. With its turn deleted and another of the
    /// same size in its place, it keeps the seal of the turn it counted, and a corrected price does not lower it.
    @Test func aLineWrittenAgainForSomethingElseKeepsTheSealOfTheTurnsItCounted() throws {
        let dir = try Self.directory("history-metadata")
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("daily.jsonl")
        let history = CostHistory(url: file, tool: .claude)
        let day = Self.utc.startOfDay(for: DateParsing.iso8601("2026-12-20T12:00:00Z")!)
        func record(minute: Double, cost: Double, metering: Double? = nil, sources: Set<PriceSource> = [.overrides]) -> CostHistory.Record {
            var record = CostHistory.Record(cost: cost, tokens: TokenBreakdown(input: 100_000), byModel: ["m": cost], byProject: [:],
                                            byModelTokens: ["m": 100_000], sessionTokensPerPercent: metering, priceSources: sources)
            record.turns.add(at: day.addingTimeInterval(minute * 60), record.tokens, ["m"])
            return record
        }
        func save(_ record: CostHistory.Record) throws -> (lines: Int, day: CostHistory.Record?) {
            history.record([day: record], existing: history.load(calendar: Self.utc), calendar: Self.utc)
            let lines = String(decoding: try Data(contentsOf: file), as: UTF8.self).split(separator: "\n").count
            return (lines, history.load(calendar: Self.utc)[day])
        }
        let counted = record(minute: 1, cost: 0.4).turns.seal
        #expect(try save(record(minute: 1, cost: 0.4)).lines == 1)
        // Each of these is written once, however often it is read again, the last with less on disk than was counted.
        for (lines, other) in [(2, record(minute: 0, cost: 0.4, metering: 900)), (3, record(minute: 0, cost: 0.4, sources: [.catalog("2026-12-20")])),
                               (4, record(minute: 0, cost: 0.3, metering: 700))] {
            for _ in 0..<2 {
                let saved = try save(other)
                #expect(saved.lines == lines)
                #expect(saved.day?.seal == counted)
                #expect(saved.day?.cost == 0.4)
            }
        }
        let after = try save(record(minute: 0, cost: 0.2))
        #expect(after.lines == 4)
        #expect(after.day?.sessionTokensPerPercent == 700)
        #expect(after.day?.priceSources == [.overrides, .catalog("2026-12-20")])
        #expect(try save(record(minute: 1, cost: 0.2)).day?.cost == 0.2)
    }

    /// The seal's own rule: all of its turns, and at most one more ahead of the last of them.
    @Test func aSealHoldsWithOneLateTurnAndNeverWithOneMissing() throws {
        let day = DateParsing.iso8601("2026-12-20T00:00:00Z")!
        func turns(_ list: [(minute: Double, input: Int)]) -> CostHistory.Turns {
            var turns = CostHistory.Turns()
            for turn in list { turns.add(at: day.addingTimeInterval(turn.minute * 60), TokenBreakdown(input: turn.input), ["m"]) }
            return turns
        }
        let seal = try #require(turns([(1, 10), (5, 20)]).seal)
        #expect(turns([(1, 10), (5, 20), (6, 1), (7, 1)]).holds(seal))
        #expect(!turns([(1, 10), (5, 20), (6, 1)]).outgrows(seal))
        #expect(turns([(1, 10), (3, 7), (5, 20)]).holds(seal))
        #expect(turns([(1, 10), (3, 7), (5, 20)]).outgrows(seal))
        for changed in [[(1, 10)], [(5, 20)], [(3, 10), (5, 20)], [(1, 11), (5, 20)], [(1, 10), (3, 20)], [(3, 7), (5, 20)], [(1, 10), (3, 7), (4, 7), (5, 20)], []] as [[(minute: Double, input: Int)]] {
            #expect(!turns(changed).holds(seal), "\(changed)")
            #expect(!turns(changed).outgrows(seal), "\(changed)")
        }
    }

    /// The file exists but cannot be opened for writing. The days already in it must survive; the new ones may wait.
    @Test func anAppendThatCannotOpenTheFileLeavesTheHistoryAlone() throws {
        let fm = FileManager.default
        let dir = try Self.directory("history-readonly")
        defer { try? fm.removeItem(at: dir) }
        let url = dir.appendingPathComponent("daily-history-v1.jsonl")
        let today = Self.utc.startOfDay(for: Date())
        let history = CostHistory(url: url, tool: .claude)
        history.record(Self.days(0..<10, from: today, cost: 1), existing: [:], calendar: Self.utc)
        let before = try Data(contentsOf: url)
        let storedDays = 10
        #expect(history.load(calendar: Self.utc).count == storedDays)

        try fm.setAttributes([.posixPermissions: 0o444], ofItemAtPath: url.path)
        defer { try? fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path) }
        history.record(Self.days(10..<15, from: today, cost: 2), existing: history.load(calendar: Self.utc), calendar: Self.utc)

        let after = try Data(contentsOf: url)
        #expect(after == before, "a failed open rewrote the file: \(after.count) bytes for \(before.count)")
        #expect(history.load(calendar: Self.utc).count == storedDays)
    }

    /// Three tools' scanners, each on its own actor, appending to the one file at once. Before the lock, two
    /// writers could resolve the same end offset and one line landed on top of the other.
    @Test func threeWritersAtOnceLoseNoDayAndTearNoLine() throws {
        let fm = FileManager.default
        let dir = try Self.directory("history-writers")
        defer { try? fm.removeItem(at: dir) }
        let url = dir.appendingPathComponent("daily-history-v1.jsonl")
        let today = Self.utc.startOfDay(for: Date())
        let tools: [ToolID] = [.claude, .cursor, .codex]
        let perTool = 300
        let plans = tools.enumerated().map { index, tool in
            (CostHistory(url: url, tool: tool), Self.days(0..<perTool, from: today, cost: Double(index + 1)))
        }

        DispatchQueue.concurrentPerform(iterations: plans.count) { index in
            let (history, days) = plans[index]
            for (day, record) in days {
                history.record([day: record], existing: [:], calendar: Self.utc)
            }
        }

        for (history, days) in plans {
            let loaded = history.load(calendar: Self.utc)
            #expect(loaded.count == perTool, "\(history.tool.rawValue) kept \(loaded.count) of \(perTool) days")
            for (day, record) in days {
                #expect(loaded[day]?.cost == record.cost)
            }
        }
        let lines = try Data(contentsOf: url).split(separator: 0x0A)
        let expectedLines = perTool * tools.count
        #expect(lines.count == expectedLines)
        let torn = lines.filter { (try? JSONSerialization.jsonObject(with: $0)) == nil }.count
        #expect(torn == 0, "\(torn) lines do not parse")
    }
}

/// The move from ~/Library/Caches to Application Support (2026-09-19): the file is merged, not copied over or
/// skipped, because the `notchmeter` command may have written the new file before the app first launched the build
/// that moved it; and a process that never runs the launch path performs the move itself the first time it reads
/// or writes, so no reader ever sees less than the whole history and no scan writes a smaller figure over a day
/// it never loaded.
@Suite struct DailyHistoryMigration {
    static let utc = DailyHistoryWrites.utc

    static func record(_ cost: Double) -> CostHistory.Record {
        CostHistory.Record(cost: cost, tokens: TokenBreakdown(input: Int(cost * 10)), byModel: [:], byProject: [:])
    }

    @Test func legacyAndNewFilesMergeAndTheNewerReadingWins() throws {
        let fm = FileManager.default
        let dir = try DailyHistoryWrites.directory("history-migration")
        defer { try? fm.removeItem(at: dir) }
        let old = dir.appendingPathComponent("Caches/daily-history-v1.jsonl")
        let new = dir.appendingPathComponent("Application Support/daily-history-v1.jsonl")
        let today = Self.utc.startOfDay(for: Date())
        let yesterday = Self.utc.date(byAdding: .day, value: -1, to: today)!
        let earlier = Self.utc.date(byAdding: .day, value: -40, to: today)!

        // An older build left Claude's and Cursor's days in Caches; the new build has already scanned Claude once.
        CostHistory(url: old, tool: .claude).record([earlier: Self.record(3), yesterday: Self.record(1)], existing: [:], calendar: Self.utc)
        CostHistory(url: old, tool: .cursor).record([earlier: Self.record(0.5)], existing: [:], calendar: Self.utc)
        CostHistory(url: new, tool: .claude).record([yesterday: Self.record(2), today: Self.record(4)], existing: [:], calendar: Self.utc)

        CostHistory.migrateFromCaches(old: old, new: new)

        #expect(!fm.fileExists(atPath: old.path))
        let claude = CostHistory(url: new, tool: .claude).load(calendar: Self.utc)
        let cursor = CostHistory(url: new, tool: .cursor).load(calendar: Self.utc)
        let claudeDays = 3
        #expect(claude.count == claudeDays)
        #expect(claude[earlier]?.cost == 3)
        #expect(claude[yesterday]?.cost == 2, "the reading the new build wrote lost to the legacy one")
        #expect(claude[today]?.cost == 4)
        #expect(cursor.count == 1)
        #expect(cursor[earlier]?.cost == 0.5)
    }

    @Test func aSecondCallAndANewFileAloneChangeNothing() throws {
        let fm = FileManager.default
        let dir = try DailyHistoryWrites.directory("history-migration-twice")
        defer { try? fm.removeItem(at: dir) }
        let old = dir.appendingPathComponent("Caches/daily-history-v1.jsonl")
        let new = dir.appendingPathComponent("Application Support/daily-history-v1.jsonl")
        let today = Self.utc.startOfDay(for: Date())
        CostHistory(url: old, tool: .claude).record([today: Self.record(1)], existing: [:], calendar: Self.utc)
        let legacy = try Data(contentsOf: old)

        // No new file yet: the legacy file is carried over as it stands.
        CostHistory.migrateFromCaches(old: old, new: new)
        #expect(try Data(contentsOf: new) == legacy)
        #expect(!fm.fileExists(atPath: old.path))

        // Nothing left to move: the new file is untouched, byte for byte.
        CostHistory.migrateFromCaches(old: old, new: new)
        #expect(try Data(contentsOf: new) == legacy)

        // And a fresh install with no legacy file at all ends with no new file either.
        let empty = dir.appendingPathComponent("Empty/daily-history-v1.jsonl")
        CostHistory.migrateFromCaches(old: dir.appendingPathComponent("Nowhere/daily-history-v1.jsonl"), new: empty)
        #expect(!fm.fileExists(atPath: empty.path))
    }

    /// The status line or the command reading before the app has launched the build that moved the file: the
    /// first read moves it, and reads the whole of it.
    @Test func theFirstReaderMovesTheLegacyFile() throws {
        let fm = FileManager.default
        let dir = try DailyHistoryWrites.directory("history-fallback")
        defer { try? fm.removeItem(at: dir) }
        let old = dir.appendingPathComponent("Caches/daily-history-v1.jsonl")
        let new = dir.appendingPathComponent("Application Support/daily-history-v1.jsonl")
        let today = Self.utc.startOfDay(for: Date())
        CostHistory(url: old, tool: .claude).record([today: Self.record(1.5)], existing: [:], calendar: Self.utc)

        let reader = CostHistory(url: new, tool: .claude, legacy: old)
        #expect(reader.load(calendar: Self.utc)[today]?.cost == 1.5)
        #expect(!fm.fileExists(atPath: old.path), "a reader that found the legacy file left it where it was")
        #expect(fm.fileExists(atPath: new.path))
        // A test's own URL never reaches for the real legacy file.
        #expect(CostHistory(url: new, tool: .claude).legacy == nil)
    }

    /// Two scans from a process that never runs the launch path (the MCP server, `--probe`), then the app's own
    /// launch. A day whose transcripts are partly cleaned prices lower than the legacy file remembers; until
    /// 0.5.0 the second scan found that day absent from the few lines the first had written to the new file,
    /// appended the lower figure, and the app's later merge kept it as the newer line: the day was short for good.
    @Test func scansBeforeTheAppsFirstLaunchKeepEveryLegacyDayAndTheLargerFigure() throws {
        let fm = FileManager.default
        let dir = try DailyHistoryWrites.directory("history-cli-first")
        defer { try? fm.removeItem(at: dir) }
        let old = dir.appendingPathComponent("Caches/daily-history-v1.jsonl")
        let new = dir.appendingPathComponent("Application Support/daily-history-v1.jsonl")
        let today = Self.utc.startOfDay(for: Date())
        let yesterday = Self.utc.date(byAdding: .day, value: -1, to: today)!
        let partlyCleaned = Self.utc.date(byAdding: .day, value: -29, to: today)!
        let beyondTranscripts = Self.utc.date(byAdding: .day, value: -60, to: today)!
        CostHistory(url: old, tool: .claude).record([beyondTranscripts: Self.record(3), partlyCleaned: Self.record(12), yesterday: Self.record(1)],
                                                    existing: [:], calendar: Self.utc)

        // What the transcripts price to now, scan after scan: today is new, and the cleaned day is down to 7.
        let scanned = [today: Self.record(2), partlyCleaned: Self.record(7), yesterday: Self.record(1)]
        let scanner = CostHistory(url: new, tool: .claude, legacy: old)
        for _ in 0..<2 {
            let stored = scanner.load(calendar: Self.utc)
            #expect(stored.count >= 3, "a scan before the app's launch loaded \(stored.count) days of the legacy three")
            #expect(stored[beyondTranscripts]?.cost == 3)
            scanner.record(scanned, existing: stored, calendar: Self.utc)
        }

        CostHistory.migrateFromCaches(old: old, new: new)
        let loaded = CostHistory(url: new, tool: .claude).load(calendar: Self.utc)
        let days = 4
        #expect(loaded.count == days)
        #expect(loaded[partlyCleaned]?.cost == 12, "the transcripts' lower figure replaced the one the legacy file held")
        #expect(loaded[beyondTranscripts]?.cost == 3)
        #expect(loaded[yesterday]?.cost == 1)
        #expect(loaded[today]?.cost == 2)
        #expect(!fm.fileExists(atPath: old.path))
    }

    /// A sidecar the user cannot open (one left root-owned by a probe run under sudo, say) must not make the
    /// append and the move silent no-ops for the life of the install; both go ahead without the lock.
    @Test func anUnopenableLockSidecarStillLetsTheHistoryBeWrittenAndMoved() throws {
        let fm = FileManager.default
        let dir = try DailyHistoryWrites.directory("history-lock")
        defer { try? fm.removeItem(at: dir) }
        let new = dir.appendingPathComponent("Application Support/daily-history-v1.jsonl")
        let old = dir.appendingPathComponent("Caches/daily-history-v1.jsonl")
        let today = Self.utc.startOfDay(for: Date())
        let yesterday = Self.utc.date(byAdding: .day, value: -1, to: today)!
        try fm.createDirectory(at: new.deletingLastPathComponent(), withIntermediateDirectories: true)
        let lock = new.appendingPathExtension("lock")
        try Data().write(to: lock)
        try fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: lock.path)
        defer { try? fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: lock.path) }

        CostHistory(url: old, tool: .claude).record([yesterday: Self.record(1)], existing: [:], calendar: Self.utc)
        let history = CostHistory(url: new, tool: .claude, legacy: old)
        history.record([today: Self.record(2)], existing: history.load(calendar: Self.utc), calendar: Self.utc)

        let loaded = history.load(calendar: Self.utc)
        #expect(loaded[today]?.cost == 2, "the append was skipped for want of the lock")
        #expect(loaded[yesterday]?.cost == 1)
        #expect(!fm.fileExists(atPath: old.path), "the move out of Caches was skipped for want of the lock")
    }
}

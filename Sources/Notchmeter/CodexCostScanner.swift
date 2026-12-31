import Foundation

/// One turn's token usage from a Codex session rollout, with the model and folder the turn ran under.
struct CodexUsage: Equatable, Sendable {
    let timestamp: Date
    let model: String?
    let project: String?
    let tokens: TokenBreakdown
    /// What names the turn: the rollout's `response_id`, or for a `token_count` event the running total it reports
    /// (`eventKey`). A resumed or forked session replays both.
    let dedupeKey: String?
    /// The rollout's `session_meta.model_provider` (codex-rs `SessionMeta`): `openai` on a ChatGPT or API-key login,
    /// and the id from `config.toml` for anything else (`ollama`, `lmstudio`, an Azure deployment). nil on a rollout
    /// that names none, which is read as OpenAI's.
    let provider: String?

    /// True unless the rollout names a provider other than OpenAI. Only OpenAI's own turns may take a guessed rate:
    /// a local model's turn is not a turn OpenAI bills, and its id is on no OpenAI price list to guess from.
    var isOpenAI: Bool { provider.map { $0.lowercased() == "openai" } ?? true }

    init(timestamp: Date, model: String?, project: String? = nil, tokens: TokenBreakdown, dedupeKey: String? = nil,
         provider: String? = nil) {
        self.timestamp = timestamp
        self.model = model
        self.provider = provider
        self.project = project
        self.tokens = tokens
        self.dedupeKey = dedupeKey
    }
}

/// Prices what Codex has already written to disk. Codex records each turn's token usage in its session rollouts
/// under `$CODEX_HOME/sessions`, and under `archived_sessions` once a session is archived: a `token_usage_record`
/// line per response (codex-rs `TokenUsageRecord`), and on older builds a `token_count` event carrying `TokenUsageInfo`, whose `last_token_usage` is the turn just
/// finished. The model comes from the `turn_context` line that opened the turn and the folder from its `cwd`.
/// The rules and their sources are written down in docs/accuracy.md.
///
/// With no sessions on the Mac the scan answers nil: Codex shows no cost at all rather than $0.
actor CodexCostScanner {
    private struct CachedFile {
        let size: Int
        let modified: Date
        let pricing: String
        let days: [Date: CostHistory.Record]
        /// Clock hours (UTC-aligned) with at least one entry, and what each cost.
        let costByHour: [Int: Double]
        /// Kept only while the file is inside the fine horizon, for the last-hour figure.
        let entries: [CodexUsage]?
        let unpriced: Set<String>
        /// Turns whose rollout never named a model, which cannot be priced at all.
        let unmodelled: Int
        let thread: Thread
        /// The turns of `thread` an earlier file already held when this was digested.
        let repeated: Set<String>

        func withoutEntries() -> CachedFile {
            CachedFile(size: size, modified: modified, pricing: pricing, days: days, costByHour: costByHour, entries: nil,
                       unpriced: unpriced, unmodelled: unmodelled, thread: thread, repeated: repeated)
        }
    }

    nonisolated let root: URL
    nonisolated let history: CostHistory?
    private var cache: [String: CachedFile] = [:]
    /// The last hour needs entry times; everything longer is answered from the day records and the hour buckets.
    static let fineHorizon: TimeInterval = 2 * 3600

    init(root: URL = CodexProvider.defaultHome(), history: CostHistory? = CostHistory(tool: .codex)) {
        self.root = root
        self.history = history
    }

    /// Where Codex keeps rollouts: archiving a session moves its file from the first folder to the second.
    nonisolated var rolloutFolders: [URL] { ["sessions", "archived_sessions"].map { root.appendingPathComponent($0) } }

    /// Prices every rollout touched inside the window, folds the day totals into the durable history and answers
    /// with Codex's own ProviderCost. nil when there is nothing to price.
    func scan(now: Date = Date(), daysBack: Int = 30, weekStart: Date, calendar: Calendar = .current) -> ProviderCost? {
        let cutoff = calendar.date(byAdding: .day, value: -(daysBack - 1), to: calendar.startOfDay(for: now)) ?? .distantPast
        let firstHour = Int(cutoff.timeIntervalSince1970 / 3600)
        let pricing = OpenAIPricing.fingerprint
        let fineSince = now.addingTimeInterval(-Self.fineHorizon)
        var live: Set<String> = []
        var days: [Date: CostHistory.Record] = [:]
        var costByHour: [Int: Double] = [:]
        var unpriced: Set<String> = []
        var unmodelled = 0
        var fine: [CodexUsage] = []
        let projects = ProjectName.Resolver()
        // A forked session's rollout opens with a copy of its parent's turns, so a turn is counted in the first file
        // that holds it. Files come oldest first, which puts the parent, and the day the turn really ran, ahead.
        var seen: Set<String> = []
        var threads: [String: Thread] = [:]
        var firstFork: [String: Thread] = [:]
        for url in Self.rolloutFiles(under: rolloutFolders, modifiedSince: cutoff) {
            let path = url.path
            let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            let size = values?.fileSize ?? 0
            let modified = values?.contentModificationDate ?? .distantPast
            live.insert(path)
            let needsEntries = modified >= fineSince
            var hit = cache[path]
            if let found = hit, found.size != size || found.modified != modified || found.pricing != pricing || (found.entries == nil && needsEntries) {
                hit = nil
            }
            func parse() -> Rollout { (try? Data(contentsOf: url)).map { Self.parseRollout($0, projects: projects) } ?? Rollout() }
            var rollout = hit == nil ? parse() : nil
            let thread = hit?.thread ?? rollout?.thread ?? Thread()
            // The same session in a second file repeats itself; a fork repeats what its parent held when it was made,
            // or, with the parent gone or older than the window, what the first of its forks opened with.
            var repeated = Set(thread.turns.map(\.key).filter { seen.contains($0) })
            if let id = thread.id, let earlier = threads[id] {
                repeated.formUnion(Set(thread.turns.map(\.key)).intersection(earlier.turns.map(\.key)))
            } else if let parentID = thread.parentID, let source = threads[parentID] ?? firstFork[parentID] {
                repeated.formUnion(thread.inherited(from: source))
            }
            seen.formUnion(thread.turns.map(\.key).filter { !$0.hasPrefix(Self.eventPrefix) })
            if let id = thread.id { threads[id, default: thread].add(thread) }
            if let parentID = thread.parentID, firstFork[parentID] == nil { firstFork[parentID] = thread.asForked }
            var cached: CachedFile
            if let hit, hit.repeated == repeated {
                cached = hit
            } else {
                if rollout == nil { rollout = parse() }
                let entries = Self.dedupe(rollout?.entries ?? []).filter { entry in entry.dedupeKey.map { !repeated.contains($0) } ?? true }
                cached = Self.digest(entries, size: size, modified: modified, pricing: pricing, calendar: calendar,
                                     thread: thread, repeated: repeated)
                cache[path] = cached
            }
            if !needsEntries, cached.entries != nil {
                cached = cached.withoutEntries()
                cache[path] = cached
            }
            for (day, record) in cached.days where day >= cutoff {
                days[day, default: CostHistory.Record(cost: 0, tokens: TokenBreakdown(), byModel: [:], byProject: [:])].add(record)
            }
            // A resumed rollout can be older than the window while its file is recent, so its hours are filtered
            // here as the day records are above: the average active hour is the window's, not the file's.
            for (hour, cost) in cached.costByHour where hour >= firstHour {
                costByHour[hour, default: 0] += cost
            }
            unpriced.formUnion(cached.unpriced)
            unmodelled += cached.unmodelled
            if needsEntries, let entries = cached.entries { fine.append(contentsOf: entries) }
        }
        cache = cache.filter { live.contains($0.key) }

        let stored = history?.load(calendar: calendar) ?? [:]
        // A day whose rollouts Codex has since removed keeps the larger total the history remembers for it, and
        // the sources that priced the turns still here join the ones recorded for it (ClaudeCostScanner does the same).
        // A day whose turns are all still here takes the lower figure a corrected price gives it.
        var merged = stored
        for (day, record) in days {
            if (stored[day]?.cost ?? 0) <= record.cost + 1e-9 || stored[day]?.isRepriced(by: record) == true {
                merged[day] = record
            } else {
                merged[day]?.priceSources.formUnion(record.priceSources)
            }
        }
        history?.record(days, existing: stored, calendar: calendar)

        var lastHour = 0.0
        var scratch: Set<String> = []
        for entry in fine {
            let age = now.timeIntervalSince(entry.timestamp)
            guard age >= 0, age < 3600 else { continue }
            lastHour += Self.price(entry, unpriced: &scratch)
        }
        let problem = unmodelled > 0 ? L("%ld Codex turn(s) name no model and are not priced", unmodelled) : nil
        // Each range names the price sources of its own days (RangeTotals.priceSources), recorded per priced turn.
        return ProviderCost.build(tool: .codex, source: .localSessions, days: merged, now: now, daysBack: daysBack, weekStart: weekStart,
                                  calendar: calendar, hourly: HourlyBurn(lastHour: lastHour, costByHour: costByHour),
                                  unpricedModels: unpriced, scannedAt: now, problem: problem)
    }

    /// A file's priced day records, hour buckets and unpriced models, held against its size and modification date.
    private static func digest(_ entries: [CodexUsage], size: Int, modified: Date, pricing: String, calendar: Calendar,
                               thread: Thread, repeated: Set<String>) -> CachedFile {
        var days: [Date: CostHistory.Record] = [:]
        var costByHour: [Int: Double] = [:]
        var unpriced: Set<String> = []
        var unmodelled = 0
        for entry in entries {
            let day = calendar.startOfDay(for: entry.timestamp)
            // In place, ahead of the copy below: a copy sharing the day's hashes would have them all copied each turn.
            days[day, default: CostHistory.Record(cost: 0, tokens: TokenBreakdown(), byModel: [:], byProject: [:])]
                .turns.add(at: entry.timestamp, entry.tokens, [entry.provider, entry.model])
            var record = days[day] ?? CostHistory.Record(cost: 0, tokens: TokenBreakdown(), byModel: [:], byProject: [:])
            let cost = price(entry, unpriced: &unpriced, sources: &record.priceSources)
            if entry.model == nil { unmodelled += 1 }
            record.cost += cost
            record.tokens += entry.tokens
            if let model = entry.model {
                record.byModel[model, default: 0] += cost
                record.byModelTokens[model, default: 0] += entry.tokens.total
            }
            record.byProject[entry.project ?? CostShare.other, default: 0] += cost
            record.byProjectTokens[entry.project ?? CostShare.other, default: 0] += entry.tokens.total
            days[day] = record
            costByHour[Int(entry.timestamp.timeIntervalSince1970 / 3600), default: 0] += cost
        }
        return CachedFile(size: size, modified: modified, pricing: pricing, days: days, costByHour: costByHour,
                          entries: entries, unpriced: unpriced, unmodelled: unmodelled,
                          thread: thread, repeated: repeated)
    }

    /// Tokens at OpenAI list price as of the turn, or at `OpenAIPricing.estimate`'s labelled guess for an id with no
    /// published row. A turn with no model id at all contributes nothing, and so does an unlisted id on a rollout
    /// whose provider is not OpenAI (a local model, say), which is named on the card as it always was.
    static func price(_ entry: CodexUsage, unpriced: inout Set<String>) -> Double {
        var sources: Set<PriceSource> = []
        return price(entry, unpriced: &unpriced, sources: &sources)
    }

    /// The same, recording where the list price came from in `sources`; an unpriced turn names none.
    static func price(_ entry: CodexUsage, unpriced: inout Set<String>, sources: inout Set<PriceSource>) -> Double {
        let lookup = entry.isOpenAI ? OpenAIPricing.estimate : OpenAIPricing.resolve
        if let model = entry.model, let priced = lookup(model, entry.timestamp) {
            sources.insert(priced.source)
            return priced.rates.cost(entry.tokens)
        }
        if let model = entry.model, !model.isEmpty { unpriced.insert(model) }
        return 0
    }

    /// Every rollout in `folders` touched since `modifiedSince`, oldest session first: a rollout's name opens with the
    /// time its session started (`rollout-2026-09-01T14-00-00-<id>.jsonl`), whichever folder it is in.
    static func rolloutFiles(under folders: [URL], modifiedSince: Date) -> [URL] {
        let keys: [URLResourceKey] = [.contentModificationDateKey, .isRegularFileKey]
        var files: [URL] = []
        for folder in folders {
            guard let enumerator = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles]) else { continue }
            for case let url as URL in enumerator where url.pathExtension == "jsonl" {
                let values = try? url.resourceValues(forKeys: Set(keys))
                guard values?.isRegularFile == true, (values?.contentModificationDate ?? .distantPast) >= modifiedSince else { continue }
                files.append(url)
            }
        }
        return files.sorted { ($0.lastPathComponent, $0.path) < ($1.lastPathComponent, $1.path) }
    }

    /// The session a rollout belongs to: its id, the session it was forked from and when, and the turns the file
    /// names, in order.
    struct Thread {
        struct Turn {
            let key: String
            let at: Date
        }
        var id: String?
        var parentID: String?
        var startedAt: Date?
        var turns: [Turn] = []

        mutating func add(_ other: Thread) {
            let known = Set(turns.map(\.key))
            turns += other.turns.filter { !known.contains($0.key) }
        }

        /// This fork as it was made, which is what stands in for a parent that is not there to be read. Codex stamps the
        /// turns it copies with the time of the fork, and no turn of the fork's own is back within seconds of it.
        var asForked: Thread {
            guard let startedAt else { return self }
            var thread = self
            thread.turns = turns.filter { $0.at <= startedAt.addingTimeInterval(5) }
            return thread
        }

        /// The turns this fork's file opens with that are `source`'s own, told by their running totals. Only the
        /// opening run counts, and only turns `source` had taken when the fork was made: after that the two go on
        /// apart, and a turn of the same size in each brings both to the same total.
        func inherited(from source: Thread) -> [String] {
            func events(_ turns: [Turn]) -> [Turn] { turns.filter { $0.key.hasPrefix(CodexCostScanner.eventPrefix) } }
            let theirs = events(source.turns).filter { $0.at <= startedAt ?? .distantFuture }
            return zip(events(turns), theirs).prefix { $0.key == $1.key }.map(\.0.key)
        }
    }

    /// One rollout as read: its turns, and the session they belong to.
    struct Rollout {
        var thread = Thread()
        var entries: [CodexUsage] = []
    }

    /// One rollout's turns, as `parseRollout` reads them.
    static func parseFile(_ data: Data, projects: ProjectName.Resolver = ProjectName.Resolver()) -> [CodexUsage] {
        parseRollout(data, projects: projects).entries
    }

    /// One rollout. `token_usage_record` lines are the record of a turn; once a file has any, the `token_count`
    /// events beside them describe those same turns and are left alone. A session an older Codex began and a newer
    /// one went on with has events alone for its first turns, so events ahead of the first record are kept. The last of
    /// them can be that record's own, written just before it, and is left out when the two state the same usage.
    ///
    /// A forked session's file repeats its parent's records under the parent's `thread_id`, stamped with the time of
    /// the fork. They are left out here rather than matched, since the parent may be older than the scan's window.
    /// `projects` is the scan's resolver, so a worktree's `.git` is read once per scan rather than once per rollout.
    static func parseRollout(_ data: Data, projects: ProjectName.Resolver = ProjectName.Resolver()) -> Rollout {
        // The four line types worth parsing, as the byte markers their `"type"` field carries. Everything else in
        // a rollout is the conversation itself, which is never read here.
        let markers = ["token_usage_record", "token_count", "turn_context", "session_meta"].map { Data($0.utf8) }
        var records: [CodexUsage] = []
        var events: [CodexUsage] = []
        var eventsBeforeRecords = 0
        var copiedRecords = false
        var rollout = Rollout()
        var model: String?
        var project: String?
        var provider: String?
        var start = data.startIndex
        while start < data.endIndex {
            let end = data[start...].firstIndex(of: 0x0A) ?? data.endIndex
            let line = data[start..<end]
            start = end < data.endIndex ? data.index(after: end) : data.endIndex
            guard markers.contains(where: { line.range(of: $0) != nil }),
                  let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  let type = object["type"] as? String
            else { continue }
            let payload = object["payload"] as? [String: Any]
            switch type {
            case "turn_context", "session_meta":
                // The first `session_meta` is the file's own; a fork can carry its parent's after it.
                if type == "session_meta", rollout.thread.id == nil {
                    rollout.thread.id = payload?["id"] as? String
                    rollout.thread.parentID = payload?["forked_from_id"] as? String
                    rollout.thread.startedAt = timestamp(object)
                }
                if let name = payload?["model"] as? String, !name.isEmpty { model = name }
                if let cwd = payload?["cwd"] as? String, let name = projects.name(ofPath: cwd) { project = name }
                if let name = payload?["model_provider"] as? String, !name.isEmpty { provider = name }
            case "token_usage_record":
                if records.isEmpty { eventsBeforeRecords = events.count }
                guard let stamp = timestamp(object), let tokens = tokens(payload?["usage"]) else { continue }
                if rollout.thread.parentID != nil, let own = rollout.thread.id, let thread = payload?["thread_id"] as? String, thread != own {
                    copiedRecords = true
                    continue
                }
                let named = (payload?["model"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                records.append(CodexUsage(timestamp: stamp, model: named ?? model, project: project, tokens: tokens,
                                          dedupeKey: payload?["response_id"] as? String, provider: provider))
            case "event_msg":
                guard (payload?["type"] as? String) == "token_count", let stamp = timestamp(object),
                      let info = payload?["info"] as? [String: Any], let tokens = tokens(info["last_token_usage"])
                else { continue }
                events.append(CodexUsage(timestamp: stamp, model: model, project: project, tokens: tokens,
                                         dedupeKey: eventKey(info), provider: provider))
            default:
                continue
            }
        }
        if records.isEmpty, !copiedRecords {
            rollout.entries = events
        } else {
            var earlier = copiedRecords ? [] : dedupe(Array(events.prefix(eventsBeforeRecords)))
            if let own = earlier.last, own.tokens == records.first?.tokens { earlier.removeLast() }
            rollout.entries = earlier + records
        }
        rollout.thread.turns = dedupe(rollout.entries).compactMap { entry in
            entry.dedupeKey.flatMap { $0.isEmpty ? nil : Thread.Turn(key: $0, at: entry.timestamp) }
        }
        return rollout
    }

    static let eventPrefix = "total:"

    /// What tells one `token_count` event's turn from another's: the session's running total together with the turn's
    /// own usage. Codex sends the event again, unchanged, whenever its rate limits move, and a turn that used any
    /// tokens moves the total. nil where the event states no total, which cannot be told apart.
    private static func eventKey(_ info: [String: Any]) -> String? {
        guard let total = info["total_token_usage"] as? [String: Any], (JSON.number(total["total_tokens"]) ?? 0) > 0,
              let last = info["last_token_usage"] as? [String: Any] else { return nil }
        let fields = ["input_tokens", "cached_input_tokens", "cache_write_input_tokens", "output_tokens", "total_tokens"]
        return eventPrefix + [total, last].flatMap { usage in fields.map { String(Int(JSON.number(usage[$0]) ?? 0)) } }.joined(separator: ",")
    }

    private static func timestamp(_ object: [String: Any]) -> Date? {
        (object["timestamp"] as? String).flatMap(DateParsing.iso8601)
    }

    /// codex-rs `TokenUsage`: `input_tokens` counts the cached tokens and the cache writes too, and
    /// `reasoning_output_tokens` is part of `output_tokens`, so the plain input is what is left once both are taken
    /// out and the output is taken whole.
    /// `cache_write_input_tokens` is carried into the cache-write bucket, which is billed at the write rate of the
    /// model families whose row publishes one (GPT-5.6 and later) and as plain input on every earlier row.
    static func tokens(_ value: Any?) -> TokenBreakdown? {
        guard let usage = value as? [String: Any] else { return nil }
        let input = Int(JSON.number(usage["input_tokens"]) ?? 0)
        let cached = Int(JSON.number(usage["cached_input_tokens"]) ?? 0)
        let output = Int(JSON.number(usage["output_tokens"]) ?? 0)
        let write = Int(JSON.number(usage["cache_write_input_tokens"]) ?? 0)
        guard input > 0 || output > 0 || cached > 0 else { return nil }
        let read = min(max(0, cached), max(0, input))
        let written = min(max(0, write), max(0, input) - read)
        return TokenBreakdown(input: max(0, input) - read - written, cacheWrite5m: written, cacheRead: read, output: max(0, output))
    }

    /// One entry per turn. A resumed session replays the turns it inherited under the same response id, and an older
    /// Codex repeats a turn's `token_count` event, so the first of each wins.
    static func dedupe(_ entries: [CodexUsage]) -> [CodexUsage] {
        var kept: [CodexUsage] = []
        var seen: Set<String> = []
        for entry in entries {
            guard let key = entry.dedupeKey, !key.isEmpty else {
                kept.append(entry)
                continue
            }
            if seen.insert(key).inserted { kept.append(entry) }
        }
        return kept
    }
}

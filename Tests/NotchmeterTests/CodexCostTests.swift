import Foundation
import Testing
@testable import Notchmeter

/// Codex's session rollouts priced at OpenAI's published rates. This Mac has no Codex sessions, so every fixture
/// here is a synthetic rollout written in the shape codex-rs records: a `turn_context` line naming the model and
/// the folder, then `token_usage_record` lines (or, on older builds, `token_count` events).
@Suite struct CodexCostScanning {
    init() { Localization.use(language: "en") }

    let now = DateParsing.iso8601("2026-09-01T15:00:00Z")!

    var utc: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }

    func turnContext(model: String, cwd: String = "/Users/someone/Developer/notchmeter", at: String = "2026-09-01T14:00:00.000Z") -> String {
        #"{"timestamp":"\#(at)","type":"turn_context","payload":{"cwd":"\#(cwd)","approval_policy":"on-request","model":"\#(model)","summary":"auto"}}"#
    }

    func record(_ id: String, input: Int, cached: Int, output: Int, reasoning: Int = 0, write: Int = 0,
                at: String = "2026-09-01T14:30:00.000Z") -> String {
        #"""
        {"timestamp":"\#(at)","type":"token_usage_record","payload":{"thread_id":"t1","turn_id":"u1","session_id":"s1","root_turn_id":"u1","response_id":"\#(id)","usage":{"input_tokens":\#(input),"cached_input_tokens":\#(cached),"cache_write_input_tokens":\#(write),"output_tokens":\#(output),"reasoning_output_tokens":\#(reasoning),"total_tokens":\#(input + output)},"turn_token_usage":{"input_tokens":\#(input),"cached_input_tokens":\#(cached),"cache_write_input_tokens":0,"output_tokens":\#(output),"reasoning_output_tokens":\#(reasoning),"total_tokens":\#(input + output)},"thread_token_usage":{"input_tokens":\#(input),"cached_input_tokens":\#(cached),"cache_write_input_tokens":0,"output_tokens":\#(output),"reasoning_output_tokens":\#(reasoning),"total_tokens":\#(input + output)}}}
        """#
    }

    func tokenCount(input: Int, cached: Int, output: Int, at: String) -> String {
        #"""
        {"timestamp":"\#(at)","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":0,"cached_input_tokens":0,"cache_write_input_tokens":0,"output_tokens":0,"reasoning_output_tokens":0,"total_tokens":0},"last_token_usage":{"input_tokens":\#(input),"cached_input_tokens":\#(cached),"cache_write_input_tokens":0,"output_tokens":\#(output),"reasoning_output_tokens":0,"total_tokens":\#(input + output)},"model_context_window":272000},"rate_limits":{"primary":{"used_percent":12.5,"window_minutes":300}}}}
        """#
    }

    func priced(_ jsonl: String) -> (cost: Double, unpriced: Set<String>, entries: [CodexUsage]) {
        let entries = CodexCostScanner.dedupe(CodexCostScanner.parseFile(Data(jsonl.utf8)))
        var unpriced: Set<String> = []
        let cost = entries.reduce(0.0) { $0 + CodexCostScanner.price($1, unpriced: &unpriced) }
        return (cost, unpriced, entries)
    }

    /// gpt-5.3-codex is $1.75 / $0.175 / $14.00 per million. `input_tokens` counts the cached tokens, so the
    /// billed input is 10,000 − 8,000; `reasoning_output_tokens` is inside `output_tokens` and is not added again.
    @Test func aTurnIsPricedOnFreshInputCachedInputAndWholeOutput() {
        let jsonl = [turnContext(model: "gpt-5.3-codex"), record("resp_a", input: 10_000, cached: 8000, output: 2000, reasoning: 1500)].joined(separator: "\n")
        let result = priced(jsonl)
        // 2,000 × $1.75 + 8,000 × $0.175 + 2,000 × $14.00, per million = $0.0329.
        #expect(abs(result.cost - 0.0329) < 1e-9)
        #expect(result.unpriced.isEmpty)
        #expect(result.entries.first?.model == "gpt-5.3-codex")
        #expect(result.entries.first?.project == "notchmeter")
        #expect(result.entries.first?.tokens == TokenBreakdown(input: 2000, cacheRead: 8000, output: 2000))
    }

    @Test func severalTurnsInOneRolloutAddUp() {
        let jsonl = [turnContext(model: "gpt-5.3-codex"),
                     record("resp_a", input: 10_000, cached: 8000, output: 2000, reasoning: 1500),
                     record("resp_b", input: 4000, cached: 0, output: 500)].joined(separator: "\n")
        // $0.0329 + (4,000 × $1.75 + 500 × $14.00) / 1e6 = $0.0329 + $0.014.
        #expect(abs(priced(jsonl).cost - 0.0469) < 1e-9)
    }

    /// A cache write is carried through the parse, and on a row that publishes no write rate, which is every row
    /// before GPT-5.6, writing adds no charge: the tokens are billed as the input they are.
    @Test func aCacheWriteIsBilledAsInputBeforeGPT56() {
        let jsonl = [turnContext(model: "gpt-5.3-codex"), record("resp_a", input: 51_000, cached: 0, output: 0, write: 50_000)].joined(separator: "\n")
        let result = priced(jsonl)
        #expect(result.entries.first?.tokens.cacheWrite5m == 50_000)
        // 51,000 x $1.75, per million.
        #expect(abs(result.cost - 0.08925) < 1e-9)
    }

    /// From GPT-5.6 the same write is billed, at the rate that row publishes.
    @Test func aCacheWriteIsBilledFromGPT56() {
        let jsonl = [turnContext(model: "gpt-5.6-luna"), record("resp_a", input: 51_000, cached: 0, output: 0, write: 50_000)].joined(separator: "\n")
        // 1,000 x $0.20 + 50,000 x $0.25, per million.
        #expect(abs(priced(jsonl).cost - 0.0127) < 1e-9)
    }

    /// `input_tokens` counts the cached tokens and the written ones, so the three input buckets add back up to it and
    /// no token is billed twice. The figures are OpenAI's own example: 12,000 in, 4,000 read, 7,000 written, 1,000 plain.
    @Test func aCacheWriteIsInsideTheInputAndIsNotCountedTwice() {
        let jsonl = [turnContext(model: "gpt-5.6-luna"), record("resp_a", input: 12_000, cached: 4000, output: 300, write: 7000)].joined(separator: "\n")
        #expect(priced(jsonl).entries.first?.tokens == TokenBreakdown(input: 1000, cacheWrite5m: 7000, cacheRead: 4000, output: 300))
        // The long-context threshold is on the whole prompt, written tokens included.
        let long = [turnContext(model: "gpt-5.6-luna"), record("resp_b", input: 300_000, cached: 0, output: 0, write: 200_000)].joined(separator: "\n")
        // 100,000 x $0.40 + 200,000 x $0.50, per million.
        #expect(abs(priced(long).cost - 0.14) < 1e-9)
    }

    /// Every published cache-write rate is 1.25x that row's uncached input rate, and no earlier row charges for a
    /// write at all. A new row that breaks either half is a rate this build would apply without a source.
    @Test func cacheWritesAreBilledOnlyFromGPT56AndAt125xInput() {
        for (id, rates) in OpenAIPricing.table {
            if id.hasPrefix("gpt-5.6") || id.hasPrefix("gpt-6") {
                let oneAndAQuarterInput = rates.input * 1.25
                #expect(abs(rates.cacheWrite - oneAndAQuarterInput) < 1e-9, "\(id)")
            } else {
                #expect(rates.cacheWrite == 0, "\(id)")
            }
        }
    }

    /// The long-context tier is 2x on every input bucket and 1.5x on output. These are the published long-context
    /// rows; the multipliers the code applies have to reproduce each of them exactly.
    @Test func theLongContextTierMatchesThePublishedRows() {
        let published: [(id: String, input: Double, cached: Double, write: Double, output: Double)] = [
            ("gpt-6.2-sol", 4, 0.2, 5, 15),
            ("gpt-6.2-astra", 16, 0.8, 20, 60),
            ("gpt-6.2-astra-law", 16, 0.8, 20, 60),
            ("gpt-6.2-astra-healthcare", 16, 0.8, 20, 60),
            ("gpt-6.2-sol-healthcare", 4, 0.2, 5, 15),
            ("gpt-6.1-sol", 4, 0.2, 5, 15),
            ("gpt-6.1-terra", 2, 0.1, 2.5, 7.5),
            ("gpt-6-astra", 20, 2, 25, 75),
            ("gpt-6-sol", 4, 0.4, 5, 15),
            ("gpt-6-luna", 0.2, 0.02, 0.25, 0.75),
            ("gpt-6-rosalind", 20, 2, 25, 75),
            ("gpt-5.6-sol", 8, 0.8, 10, 30),
            ("gpt-5.6-terra", 4, 0.4, 5, 18),
            ("gpt-5.6-luna", 0.4, 0.04, 0.5, 1.8),
            ("gpt-5.5", 10, 1, 0, 45),
            ("gpt-5.5-pro", 60, 60, 0, 270),
            ("gpt-5.4", 5, 0.5, 0, 22.5),
            ("gpt-5.4-pro", 60, 60, 0, 270),
        ]
        for row in published {
            let rates = try! #require(OpenAIPricing.rates(for: row.id))
            #expect(rates.longContextThreshold == 272_000, "\(row.id)")
            #expect(abs(rates.input * OpenAIRates.longInputMultiplier - row.input) < 1e-9, "\(row.id)")
            #expect(abs(rates.cachedInput * OpenAIRates.longInputMultiplier - row.cached) < 1e-9, "\(row.id)")
            #expect(abs(rates.cacheWrite * OpenAIRates.longInputMultiplier - row.write) < 1e-9, "\(row.id)")
            #expect(abs(rates.output * OpenAIRates.longOutputMultiplier - row.output) < 1e-9, "\(row.id)")
        }
        // gpt-5.6-cyber is the one id whose tier comes from its model page's rule rather than a long-context row
        // of its own, and no other row carries the tier at all, so none can pick up a surcharge nothing published
        // for it — gpt-5.5-cyber, whose page is gone and whose row leaves the long columns empty, least of all.
        let tiered = OpenAIPricing.table.filter { $0.value.longContextThreshold != nil }.keys.sorted()
        let everyRowThatCarriesTheTier = (published.map(\.id) + ["gpt-5.6-cyber", "gpt-6-cyber"]).sorted()
        #expect(tiered == everyRowThatCarriesTheTier)
        #expect(OpenAIPricing.rates(for: "gpt-5.5-cyber")?.longContextThreshold == nil)
    }

    /// A turn over the threshold is priced at the published long-context rates, and one at the threshold is not.
    @Test func aTurnOverTheThresholdIsPricedAtTheLongContextRates() {
        let long = [turnContext(model: "gpt-5.5"), record("resp_a", input: 300_000, cached: 100_000, output: 10_000)].joined(separator: "\n")
        // 200,000 x $10.00 + 100,000 x $1.00 + 10,000 x $45.00, per million.
        #expect(abs(priced(long).cost - 2.55) < 1e-9)
        let short = [turnContext(model: "gpt-5.5"), record("resp_a", input: 272_000, cached: 72_000, output: 10_000)].joined(separator: "\n")
        // 200,000 x $5.00 + 72,000 x $0.50 + 10,000 x $30.00, per million.
        #expect(abs(priced(short).cost - 1.336) < 1e-9)
    }

    /// Each Codex variant carries its own published row; a provider prefix and case are the only things normalised.
    @Test func codexVariantsCarryTheirOwnRow() {
        let jsonl = [turnContext(model: "gpt-5.1-codex"), record("resp_a", input: 2000, cached: 1000, output: 1000)].joined(separator: "\n")
        #expect(abs(priced(jsonl).cost - 0.011375) < 1e-9)
        #expect(OpenAIPricing.rates(for: "gpt-5-codex")?.output == 10)
        #expect(OpenAIPricing.rates(for: "openai/GPT-5.3-Codex")?.output == 14)
        #expect(OpenAIPricing.rates(for: "gpt-5.1-codex-mini")?.output == 2)
    }

    /// Ids resolve by exact row, with only a trailing date snapshot stripped. Nothing is matched by prefix: a
    /// family member absent from the table must price as unknown rather than collapse onto a sibling's row.
    @Test func unlistedIdsAreNamedRatherThanCollapsed() {
        #expect(OpenAIPricing.rates(for: "gpt-5-mini-2025-08-07")?.input == 0.25)
        #expect(OpenAIPricing.rates(for: "gpt-5-2025-08-07")?.input == 1.25)
        #expect(OpenAIPricing.rates(for: "gpt-5.2-pro")?.output == 168)
        #expect(OpenAIPricing.rates(for: "o3-mini")?.cachedInput == 0.55)
        #expect(OpenAIPricing.rates(for: "o3")?.cachedInput == 0.5)
        // A model with no published cached rate never prices a cached token below its input rate.
        #expect(OpenAIPricing.rates(for: "gpt-5-pro")?.cachedInput == 15)
        // The bug this replaced: an unlisted sibling used to collapse onto the first row sharing its prefix. The
        // ids that mattered were the ones inside a family the table does hold, which is what these are.
        #expect(OpenAIPricing.rates(for: "gpt-5-turbo") == nil)
        #expect(OpenAIPricing.rates(for: "gpt-5.9") == nil)
        #expect(OpenAIPricing.rates(for: "gpt-5.6-nova") == nil)
        #expect(OpenAIPricing.rates(for: "gpt-5.5-cyber-preview") == nil)
        #expect(OpenAIPricing.rates(for: "gpt-5.4-mini-high") == nil)
        // Published with a dash in every column, so there is no rate to apply to it.
        #expect(OpenAIPricing.rates(for: "gpt-5.4-cyber") == nil)
        // GPT-6.2 Sol has its own row; a sibling the table does not hold has no exact row (`estimate` guesses it).
        #expect(OpenAIPricing.rates(for: "gpt-6.2-sol") == OpenAIRates(input: 2, cachedInput: 0.1, output: 10, cacheWrite: 2.5, longContext: 272_000))
        #expect(OpenAIPricing.rates(for: "gpt-6.2-sol-mini") == nil)
        // Codex's hidden approval reviewer has no published rate of its own.
        #expect(OpenAIPricing.rates(for: "codex-auto-review") == nil)
        // Order cannot shadow: every id in the table resolves to its own row, whatever order the rows were written.
        for (id, rates) in OpenAIPricing.table { #expect(OpenAIPricing.rates(for: id) == rates, "\(id)") }
    }

    /// The fingerprint keys the day-record cache, so an edited rate has to change it even on a day the snapshot
    /// date does not move.
    @Test func theFingerprintFollowsTheRowsAndNotOnlyTheDate() {
        #expect(OpenAIPricing.fingerprint.hasPrefix(OpenAIPricing.snapshotDate))
        let one = ["a": OpenAIRates(input: 1, output: 2)]
        let theSameRow = ["a": OpenAIRates(input: 1, output: 2)]
        let dearerInput = ["a": OpenAIRates(input: 1.1, output: 2)]
        let withACacheWrite = ["a": OpenAIRates(input: 1, output: 2, cacheWrite: 1)]
        let withALongContextRow = ["a": OpenAIRates(input: 1, output: 2, longContext: 10)]
        let underAnotherId = ["b": OpenAIRates(input: 1, output: 2)]
        #expect(OpenAIPricing.digest(of: one) == OpenAIPricing.digest(of: theSameRow))
        #expect(OpenAIPricing.digest(of: one) != OpenAIPricing.digest(of: dearerInput))
        #expect(OpenAIPricing.digest(of: one) != OpenAIPricing.digest(of: withACacheWrite))
        #expect(OpenAIPricing.digest(of: one) != OpenAIPricing.digest(of: withALongContextRow))
        #expect(OpenAIPricing.digest(of: one) != OpenAIPricing.digest(of: underAnotherId))
    }

    /// No Codex turn is counted as free: an id with no published row is priced at a guess labelled `.family`, the
    /// row it is a configuration of when there is one and Codex's default model's when there is none.
    @Test func anUnlistedModelIsPricedAtALabelledGuess() {
        // gpt-5.4-cyber publishes a dash in every column; it takes gpt-5.4's row: 200K x $2.50 + 100K x $15.
        let cyber = [turnContext(model: "gpt-5.4-cyber"), record("resp_a", input: 200_000, cached: 0, output: 100_000)].joined(separator: "\n")
        #expect(abs(priced(cyber).cost - 2) < 1e-9)
        #expect(priced(cyber).unpriced.isEmpty)
        #expect(OpenAIPricing.estimate("gpt-5.4-cyber")?.source == .family)
        // gpt-6-astra-law publishes no write rate and is a configuration of gpt-6-astra.
        #expect(OpenAIPricing.estimate("gpt-6-astra-law")?.rates == OpenAIPricing.table["gpt-6-astra"])
        // Codex's approval reviewer has no line of its own and takes the default model's row: 200K x $2.
        let review = [turnContext(model: "codex-auto-review"), record("resp_b", input: 200_000, cached: 0, output: 0)].joined(separator: "\n")
        #expect(abs(priced(review).cost - 0.4) < 1e-9)
        #expect(priced(review).unpriced.isEmpty)
        #expect(OpenAIPricing.estimate("codex-auto-review")?.source == .family)
        // An exact row is never a guess.
        #expect(OpenAIPricing.estimate("gpt-6.2-sol")?.source == .builtIn(OpenAIPricing.snapshotDate))
    }

    /// The guess is for OpenAI's own turns. A rollout whose `session_meta` names another provider (Codex run against
    /// a local model) keeps an unlisted id at nothing and named, since no OpenAI row is a rate for it; an id that
    /// does have a row is priced at it whatever the provider, as before; and a rollout that names OpenAI is guessed.
    @Test func aTurnOnAnotherProviderIsNeverGuessed() {
        func meta(_ provider: String) -> String {
            #"{"timestamp":"2026-09-01T13:59:00.000Z","type":"session_meta","payload":{"id":"t1","cwd":"/Users/someone/Developer/notchmeter","originator":"codex_cli_rs","cli_version":"1.0.0","model_provider":"\#(provider)"}}"#
        }
        let turn = record("resp_a", input: 200_000, cached: 0, output: 0)
        let local = priced([meta("ollama"), turnContext(model: "qwen3-coder"), turn].joined(separator: "\n"))
        #expect(local.cost == 0)
        #expect(local.unpriced == ["qwen3-coder"])
        #expect(local.entries.first?.provider == "ollama")
        let listed = priced([meta("azure"), turnContext(model: "gpt-6.2-sol"), turn].joined(separator: "\n"))
        #expect(abs(listed.cost - 0.4) < 1e-9)
        let openAI = priced([meta("openai"), turnContext(model: "codex-auto-review"), turn].joined(separator: "\n"))
        #expect(abs(openAI.cost - 0.4) < 1e-9)
        #expect(openAI.unpriced.isEmpty)
        // An older build's rollout has only `token_count` events; they carry the rollout's provider too.
        let event = tokenCount(input: 200_000, cached: 0, output: 0, at: "2026-09-01T14:29:00.000Z")
        let localEvents = priced([meta("ollama"), turnContext(model: "qwen3-coder"), event].joined(separator: "\n"))
        #expect(localEvents.cost == 0)
        #expect(localEvents.unpriced == ["qwen3-coder"])
        #expect(localEvents.entries.first?.provider == "ollama")
        // A rollout that names no provider is read as OpenAI's, and its unlisted id is guessed.
        let unnamed = priced([turnContext(model: "codex-auto-review"), turn].joined(separator: "\n"))
        #expect(unnamed.entries.first?.provider == nil)
        #expect(abs(unnamed.cost - 0.4) < 1e-9)
        #expect(unnamed.unpriced.isEmpty)
    }

    /// A rollout an older Codex wrote carries `token_count` events instead; `last_token_usage` is the turn that
    /// just finished, so the events add up to the session rather than double-counting the running total.
    @Test func legacyTokenCountEventsArePricedFromTheLastTurn() {
        let jsonl = [turnContext(model: "gpt-5.3-codex"),
                     tokenCount(input: 1000, cached: 0, output: 100, at: "2026-09-01T14:10:00.000Z"),
                     tokenCount(input: 3000, cached: 2000, output: 400, at: "2026-09-01T14:20:00.000Z")].joined(separator: "\n")
        let result = priced(jsonl)
        #expect(result.entries.count == 2)
        // $0.00315 + $0.0077.
        #expect(abs(result.cost - 0.01085) < 1e-9)
    }

    /// A build that writes both keeps the per-response records and ignores the events, which describe the same turns.
    @Test func recordsWinOverEventsInTheSameRollout() {
        let jsonl = [turnContext(model: "gpt-5.3-codex"),
                     tokenCount(input: 10_000, cached: 8000, output: 2000, at: "2026-09-01T14:29:00.000Z"),
                     record("resp_a", input: 10_000, cached: 8000, output: 2000)].joined(separator: "\n")
        let result = priced(jsonl)
        #expect(result.entries.count == 1)
        #expect(abs(result.cost - 0.0329) < 1e-9)
    }

    /// Resuming a thread replays the turns it inherited under the same response id, so the first of each wins.
    @Test func aReplayedResponseIdIsCountedOnce() {
        let jsonl = [turnContext(model: "gpt-5.3-codex"),
                     record("resp_a", input: 10_000, cached: 8000, output: 2000),
                     record("resp_a", input: 10_000, cached: 8000, output: 2000),
                     record("resp_b", input: 4000, cached: 0, output: 500)].joined(separator: "\n")
        let result = priced(jsonl)
        #expect(result.entries.count == 2)
        #expect(abs(result.cost - 0.0469) < 1e-9)
    }

    func meta(_ id: String, forkedFrom parent: String? = nil, at: String = "2026-09-01T13:59:00.000Z") -> String {
        let fork = parent.map { #","forked_from_id":"\#($0)""# } ?? ""
        return #"{"timestamp":"\#(at)","type":"session_meta","payload":{"id":"\#(id)"\#(fork),"cwd":"/Users/someone/Developer/notchmeter","model_provider":"openai"}}"#
    }

    /// A `token_count` event with the session's running total, as Codex writes it.
    func event(total: Int, input: Int, output: Int, at: String = "2026-09-01T14:10:00.000Z") -> String {
        #"{"timestamp":"\#(at)","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":\#(total),"output_tokens":0,"total_tokens":\#(total)},"last_token_usage":{"input_tokens":\#(input),"output_tokens":\#(output),"total_tokens":\#(input + output)}},"rate_limits":null}}"#
    }

    /// Codex sends a turn's `token_count` again, unchanged, whenever its rate limits move. Two turns that used the
    /// same number of tokens are still two turns: the running total moved between them.
    @Test func aRepeatedTokenCountEventIsCountedOnce() {
        let jsonl = [turnContext(model: "gpt-5.3-codex"), event(total: 1100, input: 1000, output: 100), event(total: 1100, input: 1000, output: 100),
                     event(total: 2200, input: 1000, output: 100), event(total: 2200, input: 1000, output: 100)].joined(separator: "\n")
        #expect(priced(jsonl).entries.count == 2)
    }

    /// A session begun on a Codex that wrote events alone and continued on one that writes records keeps its first
    /// turns, and the first recorded turn's own event is not a second turn.
    @Test func eventsFromBeforeTheFirstRecordAreKept() {
        let jsonl = [turnContext(model: "gpt-5.3-codex"), event(total: 1100, input: 1000, output: 100), event(total: 5600, input: 4000, output: 500),
                     record("resp_a", input: 4000, cached: 0, output: 500), event(total: 5600, input: 4000, output: 500)].joined(separator: "\n")
        #expect(priced(jsonl).entries.map(\.tokens.total) == [1100, 4500])
    }

    /// Only the first record's own event is that record's. A later response the size of an earlier turn is a turn of
    /// its own, and the earlier one still tells which of a fork's turns are copies.
    @Test func aLaterRecordTheSizeOfAnEarlierEventIsAnotherTurn() async throws {
        let first = event(total: 1100, input: 1000, output: 100), second = event(total: 3300, input: 2000, output: 200)
        let begun = [meta("t1"), turnContext(model: "gpt-5.3-codex"), first, second]
        let later = record("resp_a", input: 1000, cached: 0, output: 100, at: "2026-09-01T14:40:00.000Z")
        #expect(priced((begun + [later]).joined(separator: "\n")).entries.map(\.tokens.total) == [1100, 2200, 1100])
        // The record's own event, said twice, is still that record's.
        let own = event(total: 4400, input: 1000, output: 100, at: "2026-09-01T14:39:59.000Z")
        #expect(priced((begun + [own, own, later]).joined(separator: "\n")).entries.map(\.tokens.total) == [1100, 2200, 1100])
        let fork = [meta("t2", forkedFrom: "t1", at: "2026-09-01T14:30:00.000Z"), turnContext(model: "gpt-5.3-codex"), first, second,
                    event(total: 6600, input: 3000, output: 300, at: "2026-09-01T14:31:00.000Z")]
        #expect(try await scanned([("sessions", "2026-09-01T14-00-00-t1", begun + [later]), ("sessions", "2026-09-01T14-30-00-t2", fork)]) == [7700, 7700])
    }

    /// Newer records name the model of their own request, which is not always the turn's.
    @Test func aRecordsOwnModelWinsOverTheTurns() {
        let named = record("resp_a", input: 4000, cached: 0, output: 500).replacingOccurrences(of: #""response_id""#, with: #""model":"gpt-5.6-luna","response_id""#)
        #expect(priced([turnContext(model: "gpt-5.3-codex"), named].joined(separator: "\n")).entries.first?.model == "gpt-5.6-luna")
    }

    @Test func aTurnWithNoModelIsNotPricedAndIsNotGuessedAt() {
        let result = priced(record("resp_a", input: 10_000, cached: 0, output: 2000))
        #expect(result.entries.count == 1)
        #expect(result.entries.first?.model == nil)
        #expect(result.cost == 0)
        #expect(result.unpriced.isEmpty)
    }

    // MARK: - The scan

    func write(_ jsonl: String, into folder: URL) throws -> URL {
        let sessions = folder.appendingPathComponent("sessions/2026/09/01")
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        let file = sessions.appendingPathComponent("rollout-2026-09-01T14-00-00-s1.jsonl")
        try Data(jsonl.utf8).write(to: file)
        return file
    }

    @Test func theScanBuildsCodexItsOwnProviderCost() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("notchmeter-codex-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        _ = try write([turnContext(model: "gpt-5.3-codex"),
                       record("resp_a", input: 10_000, cached: 8000, output: 2000, reasoning: 1500),
                       record("resp_b", input: 4000, cached: 0, output: 500)].joined(separator: "\n"), into: home)
        let history = CostHistory(url: home.appendingPathComponent("daily.jsonl"), tool: .codex)
        let scanner = CodexCostScanner(root: home, history: history)
        let cost = try #require(await scanner.scan(now: now, weekStart: utc.startOfDay(for: now), calendar: utc))
        #expect(cost.tool == .codex)
        #expect(cost.source == .localSessions)
        #expect(cost.source.label == "local sessions")
        #expect(abs(cost.totals(.today).cost - 0.0469) < 1e-9)
        #expect(abs(cost.totals(.last30Days).cost - 0.0469) < 1e-9)
        #expect(cost.daily.count == 30)
        #expect(abs((cost.daily.last?.cost ?? 0) - 0.0469) < 1e-9)
        let models = cost.totals(.today).models.map(\.name)
        #expect(models == ["gpt-5.3-codex"])
        let projects = cost.totals(.today).projects.map(\.name)
        #expect(projects == ["notchmeter"])
        // The entries carry a time of day, so Codex reports an hour of its own.
        #expect(abs((cost.lastHour ?? 0) - 0.0469) < 1e-9)
        #expect(cost.problem == nil)
        // Every turn was priced by the build's table, and each range says so of its own lines.
        #expect(cost.totals(.today).priceSources == [.builtIn(OpenAIPricing.snapshotDate)])
        #expect(cost.totals(.last30Days).priceSources == [.builtIn(OpenAIPricing.snapshotDate)])
        // The day totals outlive the rollout, so the history keeps them, and the sources with them.
        let kept = history.load(calendar: utc)[utc.startOfDay(for: now)]
        #expect(abs((kept?.cost ?? 0) - 0.0469) < 1e-9)
        #expect(kept?.priceSources == [.builtIn(OpenAIPricing.snapshotDate)])
    }

    /// The tokens a fresh scan counts today over the rollouts given as folder, name and contents, twice over the one
    /// scanner so that its cache answers the second time.
    func scanned(_ files: [(folder: String, name: String, jsonl: [String])]) async throws -> [Int] {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("notchmeter-codex-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        for file in files {
            let folder = home.appendingPathComponent(file.folder)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data(file.jsonl.joined(separator: "\n").utf8).write(to: folder.appendingPathComponent("rollout-\(file.name).jsonl"))
        }
        let scanner = CodexCostScanner(root: home, history: nil)
        var totals: [Int] = []
        for _ in 0..<2 {
            let cost = await scanner.scan(now: now, weekStart: utc.startOfDay(for: now), calendar: utc)
            totals.append(cost?.totals(.today).tokens.total ?? 0)
        }
        return totals
    }

    /// Archiving moves a session's rollout to `archived_sessions`, and its turns still happened. A file caught in
    /// both folders is one session.
    @Test func anArchivedSessionIsStillCounted() async throws {
        let one = [meta("t1"), turnContext(model: "gpt-5.3-codex"), record("resp_a", input: 4000, cached: 0, output: 500)]
        #expect(try await scanned([("archived_sessions", "2026-09-01T14-00-00-t1", one)]) == [4500, 4500])
        #expect(try await scanned([("archived_sessions", "2026-09-01T14-00-00-t1", one), ("sessions/2026/09/01", "2026-09-01T14-00-00-t1", one)]) == [4500, 4500])
    }

    /// A fork's rollout opens with its parent's records, still under the parent's thread id. They are the parent's
    /// turns whether or not the parent is there to be read: it can be older than the window.
    @Test func aForkedSessionDoesNotCountItsParentsTurnsAgain() async throws {
        let shared = record("resp_a", input: 10_000, cached: 8000, output: 2000)
        let own = record("resp_b", input: 4000, cached: 0, output: 500).replacingOccurrences(of: #""thread_id":"t1""#, with: #""thread_id":"t2""#)
        let parent = [meta("t1"), turnContext(model: "gpt-5.3-codex"), shared]
        let fork = [meta("t2", forkedFrom: "t1"), meta("t1"), turnContext(model: "gpt-5.3-codex"), shared, own]
        #expect(try await scanned([("sessions/2026/09/01", "2026-09-01T14-00-00-t1", parent), ("sessions/2026/09/01", "2026-09-01T14-30-00-t2", fork)]) == [16_500, 16_500])
        #expect(try await scanned([("sessions/2026/09/01", "2026-09-01T14-30-00-t2", fork)]) == [4500, 4500])
        // A copy under the fork's own thread id is still known by its response id.
        let restamped = [meta("t2", forkedFrom: "t1"), turnContext(model: "gpt-5.3-codex"),
                         shared.replacingOccurrences(of: #""thread_id":"t1""#, with: #""thread_id":"t2""#), own]
        #expect(try await scanned([("sessions/2026/09/01", "2026-09-01T14-00-00-t1", parent), ("archived_sessions", "2026-09-01T14-30-00-t2", restamped)]) == [16_500, 16_500])
    }

    /// Events carry no id, so a fork's copies are matched by the running total, and only within one family of
    /// sessions: two unrelated sessions that happen to open with the same turn are two turns.
    @Test func aForkedSessionsEventsAreMatchedToItsParentAndToNoOther() async throws {
        let opening = [turnContext(model: "gpt-5.3-codex"), event(total: 1100, input: 1000, output: 100)]
        let parent = [meta("t1")] + opening
        let fork = [meta("t2", forkedFrom: "t1", at: "2026-09-01T14:30:00.000Z")] + opening + [event(total: 3300, input: 2000, output: 200, at: "2026-09-01T14:31:00.000Z")]
        #expect(try await scanned([("sessions", "2026-09-01T14-00-00-t1", parent), ("sessions", "2026-09-01T14-30-00-t2", fork)]) == [3300, 3300])
        #expect(try await scanned([("sessions", "2026-09-01T14-00-00-t1", parent), ("sessions", "2026-09-01T14-30-00-t3", [meta("t3")] + opening)]) == [2200, 2200])
    }

    /// Two sessions that part ways can each take a turn of the same size, which brings both to the same running
    /// total. Only the turns a fork was made with are copies: a turn either side takes after that is its own.
    @Test func turnsTakenAfterAForkAreEachCounted() async throws {
        func opening(_ at: String) -> [String] { [turnContext(model: "gpt-5.3-codex"), event(total: 1100, input: 1000, output: 100, at: at)] }
        func next(_ at: String) -> String { event(total: 2200, input: 1000, output: 100, at: at) }
        let forked = "2026-09-01T14:20:00.000Z"
        let parent = [meta("t1")] + opening("2026-09-01T14:00:00.000Z")
        let one = [meta("t2", forkedFrom: "t1", at: forked)] + opening(forked) + [next("2026-09-01T14:21:00.000Z")]
        let two = [meta("t3", forkedFrom: "t1", at: forked)] + opening(forked) + [next("2026-09-01T14:22:00.000Z")]
        let files = [("sessions", "2026-09-01T14-00-00-t1", parent), ("sessions", "2026-09-01T14-20-00-t2", one), ("sessions", "2026-09-01T14-20-01-t3", two)]
        #expect(try await scanned(files) == [3300, 3300])
        // The parent goes on after the fork, and its next turn is the size of the fork's.
        let carriedOn = parent + [next("2026-09-01T14:25:00.000Z")]
        #expect(try await scanned([("sessions", "2026-09-01T14-00-00-t1", carriedOn), files[1]]) == [3300, 3300])
        // A fork of the fork opens with both turns.
        let third = [meta("t4", forkedFrom: "t2", at: "2026-09-01T14:30:00.000Z")] + opening("2026-09-01T14:30:00.000Z")
            + [next("2026-09-01T14:30:00.000Z"), event(total: 5500, input: 3000, output: 300, at: "2026-09-01T14:31:00.000Z")]
        #expect(try await scanned([files[0], files[1], ("sessions", "2026-09-01T14-30-00-t4", third)]) == [5500, 5500])
        // With the parent gone, what its forks both open with is still counted once.
        let other = [meta("t3", forkedFrom: "t1", at: forked)] + opening(forked) + [event(total: 4400, input: 3000, output: 300, at: "2026-09-01T14:22:00.000Z")]
        #expect(try await scanned([files[1], ("sessions", "2026-09-01T14-20-01-t3", other)]) == [5500, 5500])
        // And a turn the first fork had taken before the second was made is the first's own, though the second's next
        // is the same size and so brings it to the same total.
        let later = [meta("t3", forkedFrom: "t1", at: "2026-09-01T14:30:00.000Z")] + opening("2026-09-01T14:30:01.000Z") + [next("2026-09-01T14:31:00.000Z")]
        #expect(try await scanned([files[1], ("sessions", "2026-09-01T14-30-00-t3", later)]) == [3300, 3300])
        #expect(try await scanned([files[0], files[1], ("sessions", "2026-09-01T14-30-00-t3", later)]) == [3300, 3300])
    }

    /// The history keeps the larger figure for a day, because a smaller one is normally a deleted rollout. A day
    /// priced at a guess is the exception: once a price is published for the model and every turn is still on
    /// disk, the day takes the published figure, here and on file. A rollout deleted after that lowers nothing.
    @Test func aGuessedDayTakesThePublishedPriceOnceThereIsOneAndADeletedRolloutStillLowersNothing() async throws {
        defer { PricingCatalog.apply(nil) }
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("notchmeter-codex-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        // 200K input on the approval reviewer, guessed at gpt-6.2-sol's $2: $0.40. Beside it, $0.014 at a listed row.
        let guessed = try write([turnContext(model: "codex-auto-review"), record("resp_a", input: 200_000, cached: 0, output: 0)].joined(separator: "\n"), into: home)
        let listed = guessed.deletingLastPathComponent().appendingPathComponent("rollout-2026-09-01T14-10-00-s2.jsonl")
        try Data([turnContext(model: "gpt-5.3-codex"), record("resp_b", input: 4000, cached: 0, output: 500)].joined(separator: "\n").utf8).write(to: listed)
        let history = CostHistory(url: home.appendingPathComponent("daily.jsonl"), tool: .codex)
        let today = utc.startOfDay(for: now)
        func scan() async throws -> Double {
            let scanner = CodexCostScanner(root: home, history: history)
            return try #require(await scanner.scan(now: now, weekStart: today, calendar: utc)).totals(.today).cost
        }
        let atTheGuess = 0.414
        #expect(abs(try await scan() - atTheGuess) < 1e-9)
        #expect(history.load(calendar: utc)[today]?.priceSources.contains(.family) == true)
        // OpenAI publishes the reviewer at $0.50, in force before the turn: the same 200K is $0.10.
        let published = try PricingCatalogValidation.catalog(openai: [PricingCatalogValidation.openai("codex-auto-review", effective: "2026-08-01", input: 0.5, output: 2)])
        #expect(PricingCatalog.apply(try PricingCatalog.parse(published)))
        let atThePublishedPrice = 0.114
        #expect(abs(try await scan() - atThePublishedPrice) < 1e-9)
        let kept = try #require(history.load(calendar: utc)[today])
        #expect(abs(kept.cost - atThePublishedPrice) < 1e-9)
        #expect(!kept.priceSources.contains(.family))
        // The listed rollout is deleted: fewer tokens than the day on file, so the day keeps its figure.
        try FileManager.default.removeItem(at: listed)
        #expect(abs(try await scan() - atThePublishedPrice) < 1e-9)
        #expect(abs((history.load(calendar: utc)[today]?.cost ?? 0) - atThePublishedPrice) < 1e-9)
    }

    /// The rule under the test above, on its own: a lower recomputed day replaces the line on file only when it still
    /// counts all of that line's tokens, in every bucket and for every model, and the line's price is known to be wrong:
    /// a guess, or another table's price for a model that table had no row for.
    @Test func aLowerDayReplacesTheLineOnFileOnlyWhenNothingIsMissing() {
        func day(_ cost: Double, input: Int, models: [String: Int], sources: Set<PriceSource>) -> CostHistory.Record {
            CostHistory.Record(cost: cost, tokens: TokenBreakdown(input: input), byModel: [:], byProject: [:], byModelTokens: models, priceSources: sources)
        }
        let built = PriceSource.builtIn(OpenAIPricing.snapshotDate)
        let guessed = day(0.4, input: 200_000, models: ["codex-auto-review": 200_000], sources: [.family])
        // The same turns at a published price.
        #expect(guessed.isRepriced(by: day(0.1, input: 200_000, models: ["codex-auto-review": 200_000], sources: [built])))
        // Fewer tokens: a rollout was deleted.
        #expect(!guessed.isRepriced(by: day(0.1, input: 150_000, models: ["codex-auto-review": 150_000], sources: [built])))
        // As many tokens, on another model: the guessed rollout was deleted and a cheaper one written since.
        #expect(!guessed.isRepriced(by: day(0.03, input: 300_000, models: ["gpt-6-luna": 300_000], sources: [built])))
        // A line priced at a published row that was the wrong one is corrected too, on the same terms, for the two
        // models that is known of. On any other a fast turn may have gone, and more standard ones come.
        let older = PriceSource.builtIn("2026-08-01"), listed = PriceSource.catalog("2026-08-15")
        #expect(!day(0.4, input: 200_000, models: ["claude-opus-5": 200_000], sources: [older])
            .isRepriced(by: day(0.1, input: 220_000, models: ["claude-opus-5": 220_000], sources: [built])))
        #expect(day(0.4, input: 200_000, models: ["us.anthropic.claude-sonnet-5-6-v1:0": 150_000, "claude-opus-5": 50_000], sources: [older])
            .isRepriced(by: day(0.1, input: 200_000, models: ["us.anthropic.claude-sonnet-5-6-v1:0": 150_000, "claude-opus-5": 50_000], sources: [built])))
        let exact = day(0.4, input: 200_000, models: ["claude-opus-5-6": 200_000], sources: [older])
        #expect(!exact.isRepriced(by: day(0.1, input: 150_000, models: ["claude-opus-5-6": 150_000], sources: [built])))
        #expect(exact.isRepriced(by: day(0.1, input: 200_000, models: ["claude-opus-5-6": 200_000], sources: [built])))
        #expect(exact.isRepriced(by: day(0.1, input: 200_000, models: ["claude-opus-5-6": 200_000], sources: [older, listed])))
        // An older build that knew the new table but kept the larger figure left both names on the line.
        #expect(day(0.4, input: 200_000, models: ["claude-opus-5-6": 200_000], sources: [older, listed])
            .isRepriced(by: day(0.1, input: 200_000, models: ["claude-opus-5-6": 200_000], sources: [listed])))
        // Under one table the same turns cost the same, so these are others: a fast turn went, more standard ones came.
        #expect(!exact.isRepriced(by: day(0.1, input: 220_000, models: ["claude-opus-5-6": 220_000], sources: [older])))
        // A table that is no longer there to read leaves a guess, and a guess corrects nothing.
        #expect(!exact.isRepriced(by: day(0.1, input: 200_000, models: ["claude-opus-5-6": 200_000], sources: [.family])))
        // A higher figure is not this rule's business; the ordinary larger-wins rule takes it.
        #expect(!guessed.isRepriced(by: day(0.5, input: 200_000, models: ["codex-auto-review": 200_000], sources: [built])))
        // A model with a price on file that has none now is a price lost, not one corrected.
        var both = exact, lost = day(0.1, input: 200_000, models: ["claude-opus-5-6": 200_000], sources: [built])
        both.byModel = ["claude-opus-5-6": 0.4]
        #expect(!both.isRepriced(by: lost))
        lost.byModel = ["claude-opus-5-6": 0.1]
        #expect(both.isRepriced(by: lost))
    }

    /// A line that knows its turns goes by them alone. The same turns at a lower figure are a corrected price, whatever
    /// the tables are called; a turn gone is a deleted transcript, however much has been written since.
    @Test func aSealedDayIsLoweredOnlyWhileEveryTurnItCountedIsThere() {
        let noon = now
        func day(_ cost: Double, _ turns: [(minute: Double, input: Int, speed: String?)], sources: Set<PriceSource> = [.overrides]) -> CostHistory.Record {
            var record = CostHistory.Record(cost: cost, tokens: TokenBreakdown(), byModel: ["m": cost], byProject: [:], priceSources: sources)
            for turn in turns {
                record.tokens.input += turn.input
                record.byModelTokens["m", default: 0] += turn.input
                record.turns.add(at: noon.addingTimeInterval(turn.minute * 60), TokenBreakdown(input: turn.input), ["m", turn.speed])
            }
            return record
        }
        func sealed(_ record: CostHistory.Record) -> CostHistory.Record {
            var line = record
            line.seal = record.turns.seal
            line.turns = CostHistory.Turns()
            return line
        }
        let standard = (minute: 0.0, input: 1_000_000, speed: String?.none), fast = (minute: 1.0, input: 1_000_000, speed: Optional("fast"))
        let saved = sealed(day(15, [standard, fast]))
        // One price for both speeds, under the table's old name; and turns taken since the line was written.
        #expect(saved.isRepriced(by: day(10, [standard, fast])))
        #expect(saved.isRepriced(by: day(11, [standard, fast, (minute: 5, input: 100_000, speed: nil)])))
        // The fast turn was deleted, and more standard ones than it held have come, under this table or a new one.
        #expect(!saved.isRepriced(by: day(12, [standard, (minute: 5, input: 1_400_000, speed: nil)])))
        #expect(!saved.isRepriced(by: day(12, [standard, (minute: 5, input: 1_400_000, speed: nil)], sources: [.catalog("2026-08-15")])))
        // The same moment and tokens at the other speed is another turn, and so is one of another size.
        #expect(!saved.isRepriced(by: day(10, [standard, (minute: 1, input: 1_000_000, speed: nil)])))
        #expect(!saved.isRepriced(by: day(10, [standard, (minute: 1, input: 1_000_001, speed: "fast")])))
        // A guess corrects nothing, and a model with no price left is a price lost.
        #expect(!saved.isRepriced(by: day(10, [standard, fast], sources: [.family])))
        var unpriced = day(0, [standard, fast])
        unpriced.byModel = [:]
        #expect(!saved.isRepriced(by: unpriced))
        // Turns that share a millisecond are both counted, in either order.
        #expect(day(1, [standard, standard]).turns.seal != day(1, [standard]).turns.seal)
        #expect(day(1, [fast, standard]).turns == day(1, [standard, fast]).turns)
    }

    /// A vendor's own dollars name no table, so nothing here can call them wrong. A day of Cursor calls can state a
    /// cost and no tokens, and another account's day, or a page cut short, would pass for the whole of it.
    @Test func aDayInTheVendorsOwnDollarsIsNeverLowered() {
        let costOnly = CostHistory.Record(cost: 5, tokens: TokenBreakdown(), byModel: ["m": 5], byProject: [:])
        #expect(!costOnly.isRepriced(by: CostHistory.Record(cost: 1, tokens: TokenBreakdown(), byModel: ["m": 1], byProject: [:])))
        let mixed = CostHistory.Record(cost: 5, tokens: TokenBreakdown(input: 100), byModel: ["m": 5], byProject: [:], byModelTokens: ["m": 100])
        #expect(!mixed.isRepriced(by: CostHistory.Record(cost: 1, tokens: TokenBreakdown(input: 100), byModel: ["m": 1], byProject: [:], byModelTokens: ["m": 100])))
    }

    /// A session resumed for weeks keeps one rollout whose file is recent while most of its turns are older than
    /// the window. Those turns are outside every range, and their hours are outside the average active hour too,
    /// so a month-old burst cannot flatten the multiple a hot hour is measured against.
    @Test func turnsOlderThanTheWindowAreLeftOutOfTheAverageActiveHour() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("notchmeter-codex-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        // A $0.014 turn inside the window, and a $1.40 one 60 days back that a resumed rollout still carries.
        _ = try write([turnContext(model: "gpt-5.3-codex"),
                       record("resp_old", input: 400_000, cached: 0, output: 50_000, at: "2026-07-03T09:30:00.000Z"),
                       record("resp_new", input: 4000, cached: 0, output: 500, at: "2026-09-01T14:30:00.000Z")].joined(separator: "\n"), into: home)
        let scanner = CodexCostScanner(root: home, history: nil)
        let cost = try #require(await scanner.scan(now: now, weekStart: utc.startOfDay(for: now), calendar: utc))
        #expect(abs(cost.totals(.last30Days).cost - 0.014) < 1e-9)
        // One active hour in the window, so the average is that hour's own $0.014 — not $0.707, the mean of it
        // and a July hour the ranges above already exclude.
        #expect(abs((cost.typicalHourly ?? 0) - 0.014) < 1e-9)
    }

    /// No sessions on the Mac means no cost at all — not $0, which would read as "Codex cost you nothing".
    @Test func aMacWithNoCodexSessionsShowsNoCostAtAll() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("notchmeter-codex-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        let scanner = CodexCostScanner(root: home, history: CostHistory(url: home.appendingPathComponent("daily.jsonl"), tool: .codex))
        #expect(await scanner.scan(now: now, weekStart: utc.startOfDay(for: now), calendar: utc) == nil)
    }

    /// A rollout whose turns never name a model cannot be priced at all. The tokens are real, so Codex is not
    /// hidden, but the figure stays at nothing and the card carries the reason instead of a confident $0.
    @Test func turnsWithNoModelAreReportedRatherThanPriced() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("notchmeter-codex-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        _ = try write(record("resp_a", input: 10_000, cached: 0, output: 2000), into: home)
        let scanner = CodexCostScanner(root: home, history: CostHistory(url: home.appendingPathComponent("daily.jsonl"), tool: .codex))
        let cost = try #require(await scanner.scan(now: now, weekStart: utc.startOfDay(for: now), calendar: utc))
        #expect(cost.totals(.today).cost == 0)
        #expect(cost.totals(.today).tokens.total == 12_000)
        #expect(cost.totals(.today).priceSources.isEmpty)
        #expect(cost.problem == "1 Codex turn(s) name no model and are not priced")
    }
}

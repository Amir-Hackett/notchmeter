import Foundation
import os

/// One model id's published row, in dollars per million tokens.
///
/// `cachedInput` is its own rate; a model the page prices without one (the `pro` tiers, which do not serve the
/// prompt cache) carries the input rate there, so a cached count that should never arrive cannot come out cheaper
/// than it was. `cacheWrite` is the price of a token *written* to the prompt cache, which OpenAI sets apart for GPT-5.6
/// and later. Every earlier row carries zero, which is no price of its own: the token is billed as the input it is. `longContextThreshold` is the input-token count
/// above which the whole request is priced at the long-context tier, and is set only for the ids whose own page
/// publishes that tier.
struct OpenAIRates: Equatable, Sendable {
    let input: Double
    let cachedInput: Double
    let output: Double
    let cacheWrite: Double
    let longContextThreshold: Int?

    /// The long-context tier as the published rows state it: every input bucket at 2x and output at 1.5x. Those
    /// two numbers reproduce all seven published long-context rows exactly, which `longContextTierMatchesThe
    /// PublishedRows` pins.
    static let longInputMultiplier = 2.0
    static let longOutputMultiplier = 1.5

    init(input: Double, cachedInput: Double? = nil, output: Double, cacheWrite: Double = 0, longContext: Int? = nil) {
        self.input = input
        self.cachedInput = cachedInput ?? input
        self.output = output
        self.cacheWrite = cacheWrite
        self.longContextThreshold = longContext
    }

    /// Codex's buckets as this app stores them: `input` is the input OpenAI neither served from the prompt cache nor wrote to it,
    /// `cacheRead` the part it did, `output` everything the model wrote (reasoning tokens are inside it), and the
    /// cache-write buckets hold Codex's `cache_write_input_tokens`.
    /// The long-context threshold is on the whole prompt, which is the three input buckets together.
    func cost(_ tokens: TokenBreakdown) -> Double {
        let prompt = tokens.input + tokens.cacheRead + tokens.cacheWrite5m + tokens.cacheWrite1h
        let isLong = longContextThreshold.map { prompt > $0 } ?? false
        let onInput = isLong ? Self.longInputMultiplier : 1
        var total = (Double(tokens.input) * input + Double(tokens.cacheRead) * cachedInput) * onInput
        total += Double(tokens.cacheWrite5m + tokens.cacheWrite1h) * (cacheWrite > 0 ? cacheWrite : input) * onInput
        total += Double(tokens.output) * output * (isLong ? Self.longOutputMultiplier : 1)
        return total / 1_000_000
    }

    /// Names these rates on this model, for a day's record of what priced it (`CostHistory.Record.rates`).
    func key(for model: String) -> String {
        PricingCatalog.digest(["\(model)=\(input)/\(cachedInput)/\(output)/\(cacheWrite)/\(longContextThreshold ?? 0)"])
    }
}

/// Prices as published on developers.openai.com/api/docs/pricing and on the per-model pages under
/// developers.openai.com/api/docs/models, snapshot 2026-12-01 (`OpenAIPricing.snapshotDate`): the GPT-6 rows were read
/// that day, and the rows under them on 2026-09-02 and not re-read since. The rows, the two
/// rules below them and what each leaves unpriced are written out in docs/accuracy.md.
///
/// A lookup is an **exact match on the model id**, never a prefix scan: an id the table does not hold is reported
/// unpriced and named on the card rather than collapsed onto whichever shorter row happens to be a prefix of it.
/// That is the property `unlistedIdsAreNamedRatherThanCollapsed` pins, and it is why a row may be added anywhere
/// in the table without shadowing another. The one id rewritten before lookup is a dated snapshot, which the page
/// prices identically to the undated id it snapshots.
enum OpenAIPricing {
    static let snapshotDate = "2026-12-01"

    /// Keyed by exact model id, holding the standard tier only: Batch, Flex, Priority and Fast mode are separate
    /// published tables, and a rollout does not record which tier a turn ran on.
    ///
    /// `gpt-5.4-cyber` is deliberately absent: its row prints a dash in every column, so there is no rate to
    /// apply and it is named unpriced instead.
    static let table: [String: OpenAIRates] = [
        // GPT-6.2 Sol (launched 2026-11-17, added 2026-12-01): its own model page and the pricing table publish
        // $2/$0.10/$10 with a $2.50 cache write for 30 minutes of retention, which is the 1.25x rule again, and the
        // same >272K tier at 2x input and 1.5x output. The page's 12-hour write ($5) is not modelled: a rollout's
        // `cache_write_input_tokens` does not say which retention it bought.
        "gpt-6.2-sol": OpenAIRates(input: 2, cachedInput: 0.1, output: 10, cacheWrite: 2.5, longContext: 272_000),
        // The rest of the GPT-6 rows on the same page (read 2026-12-01), each with its 30-minute write at 1.25x input
        // and the same >272K tier. The Law, Rosalind and Healthcare rows are promotional "at least through December
        // 31, 2026". `gpt-6-astra-law`, `gpt-6-astra-healthcare` and `gpt-6.1-sol-healthcare` publish no write rate,
        // so they are left to `estimate`, which prices them at the row they are configurations of.
        "gpt-6.2-astra": OpenAIRates(input: 8, cachedInput: 0.4, output: 40, cacheWrite: 10, longContext: 272_000),
        "gpt-6.2-astra-law": OpenAIRates(input: 8, cachedInput: 0.4, output: 40, cacheWrite: 10, longContext: 272_000),
        "gpt-6.2-astra-healthcare": OpenAIRates(input: 8, cachedInput: 0.4, output: 40, cacheWrite: 10, longContext: 272_000),
        "gpt-6.2-sol-healthcare": OpenAIRates(input: 2, cachedInput: 0.1, output: 10, cacheWrite: 2.5, longContext: 272_000),
        "gpt-6.1-sol": OpenAIRates(input: 2, cachedInput: 0.1, output: 10, cacheWrite: 2.5, longContext: 272_000),
        "gpt-6.1-terra": OpenAIRates(input: 1, cachedInput: 0.05, output: 5, cacheWrite: 1.25, longContext: 272_000),
        "gpt-6-astra": OpenAIRates(input: 10, cachedInput: 1, output: 50, cacheWrite: 12.5, longContext: 272_000),
        "gpt-6-sol": OpenAIRates(input: 2, cachedInput: 0.2, output: 10, cacheWrite: 2.5, longContext: 272_000),
        "gpt-6-luna": OpenAIRates(input: 0.1, cachedInput: 0.01, output: 0.5, cacheWrite: 0.125, longContext: 272_000),
        "gpt-6-cyber": OpenAIRates(input: 20, cachedInput: 2, output: 100, cacheWrite: 25, longContext: 272_000),
        "gpt-6-rosalind": OpenAIRates(input: 10, cachedInput: 1, output: 50, cacheWrite: 12.5, longContext: 272_000),
        // Cache writes have a rate of their own for GPT-5.6 and later only, at 1.25x the uncached input rate (the prompt-caching
        // guide's rule, and each of these four write rates is that arithmetic). The same pages publish the
        // >272K long-context tier for sol, terra and luna; cyber's own model page states the rule while the
        // pricing table repeats no long-context row for it.
        "gpt-5.6-sol": OpenAIRates(input: 4, cachedInput: 0.4, output: 20, cacheWrite: 5, longContext: 272_000),
        "gpt-5.6-terra": OpenAIRates(input: 2, cachedInput: 0.2, output: 12, cacheWrite: 2.5, longContext: 272_000),
        "gpt-5.6-luna": OpenAIRates(input: 0.2, cachedInput: 0.02, output: 1.2, cacheWrite: 0.25, longContext: 272_000),
        "gpt-5.6-cyber": OpenAIRates(input: 12.5, cachedInput: 1.25, output: 75, cacheWrite: 15.625, longContext: 272_000),
        // GPT-5.5 and earlier carry no cache-write charge, and the cyber rows publish no long-context tier.
        "gpt-5.5-cyber": OpenAIRates(input: 12.5, cachedInput: 1.25, output: 75),
        "gpt-5.5": OpenAIRates(input: 5, cachedInput: 0.5, output: 30, longContext: 272_000),
        "gpt-5.5-pro": OpenAIRates(input: 30, output: 180, longContext: 272_000),
        "gpt-5.4": OpenAIRates(input: 2.5, cachedInput: 0.25, output: 15, longContext: 272_000),
        "gpt-5.4-mini": OpenAIRates(input: 0.75, cachedInput: 0.075, output: 4.5),
        "gpt-5.4-nano": OpenAIRates(input: 0.2, cachedInput: 0.02, output: 1.25),
        "gpt-5.4-pro": OpenAIRates(input: 30, output: 180, longContext: 272_000),
        // Each -codex id carries the row its own model page publishes; the pricing table lists only gpt-5.3-codex.
        "gpt-5.3-codex": OpenAIRates(input: 1.75, cachedInput: 0.175, output: 14),
        "gpt-5.2": OpenAIRates(input: 1.75, cachedInput: 0.175, output: 14),
        "gpt-5.2-codex": OpenAIRates(input: 1.75, cachedInput: 0.175, output: 14),
        "gpt-5.2-pro": OpenAIRates(input: 21, output: 168),
        "gpt-5.1": OpenAIRates(input: 1.25, cachedInput: 0.125, output: 10),
        "gpt-5.1-codex": OpenAIRates(input: 1.25, cachedInput: 0.125, output: 10),
        "gpt-5.1-codex-mini": OpenAIRates(input: 0.25, cachedInput: 0.025, output: 2),
        "gpt-5": OpenAIRates(input: 1.25, cachedInput: 0.125, output: 10),
        "gpt-5-codex": OpenAIRates(input: 1.25, cachedInput: 0.125, output: 10),
        "gpt-5-mini": OpenAIRates(input: 0.25, cachedInput: 0.025, output: 2),
        "gpt-5-nano": OpenAIRates(input: 0.05, cachedInput: 0.005, output: 0.4),
        "gpt-5-pro": OpenAIRates(input: 15, output: 120),
        "gpt-4.1": OpenAIRates(input: 2, cachedInput: 0.5, output: 8),
        "gpt-4.1-mini": OpenAIRates(input: 0.4, cachedInput: 0.1, output: 1.6),
        "gpt-4.1-nano": OpenAIRates(input: 0.1, cachedInput: 0.025, output: 0.4),
        "o3": OpenAIRates(input: 2, cachedInput: 0.5, output: 8),
        "o3-pro": OpenAIRates(input: 20, output: 80),
        "o3-mini": OpenAIRates(input: 1.1, cachedInput: 0.55, output: 4.4),
        "o4-mini": OpenAIRates(input: 1.1, cachedInput: 0.275, output: 4.4),
    ]

    /// The build's row for an id and the catalog's entries for it (PricingCatalog), either or both.
    struct Row: Equatable, Sendable {
        let builtIn: OpenAIRates?
        let catalog: PricingCatalog.Applied<PricingCatalog.OpenAIEntry>?

        /// Whether any lookup on this row can answer differently from the build alone, on the rule
        /// ModelPricing.Row.alters states: an entry that repeats the build's row is not an update, but once any
        /// entry differs every entry of the row counts, since the repeating one is then what ends the update.
        var alters: Bool {
            catalog?.entries.contains { $0.rates != builtIn } ?? false
        }
    }

    /// The table lookups read: the build's rows, with the applied catalog merged in by exact id. Rebuilt when a
    /// catalog is applied; the build's alone until then.
    struct Book: Equatable, Sendable {
        let rows: [String: Row]
        /// The catalog entries that can change an answer, as a digest for the fingerprint; empty with none.
        let digest: String

        static let builtIn = Book(catalog: [:])

        init(catalog: [String: PricingCatalog.Applied<PricingCatalog.OpenAIEntry>]) {
            var rows = OpenAIPricing.table.mapValues { Row(builtIn: $0, catalog: nil) }
            for (id, applied) in catalog {
                rows[id] = Row(builtIn: OpenAIPricing.table[id], catalog: applied)
            }
            self.rows = rows
            digest = PricingCatalog.digest(rows.values.filter(\.alters).flatMap { $0.catalog?.entries.map(\.fingerprint) ?? [] })
        }

        /// True while no catalog entry can change an answer: the build's table alone, whatever was applied.
        var isBuiltIn: Bool { digest.isEmpty }
    }

    private static let bookState = OSAllocatedUnfairLock<Book>(initialState: .builtIn)

    /// The table lookups read. Only PricingCatalog sets it.
    static var book: Book {
        get { bookState.withLock { $0 } }
        set { bookState.withLock { $0 = newValue } }
    }

    /// The snapshot date and a digest of the rows themselves, so cached day records are dropped when a rate is
    /// edited even if the snapshot date has not moved that day; and the applied catalog's digest when it has any
    /// entry in force, so a catalog that changes a rate re-prices what was cached under the old one.
    static var fingerprint: String {
        let catalog = book.digest
        return "\(snapshotDate)-\(digest(of: table))" + (catalog.isEmpty ? "" : "-catalog-\(catalog)")
    }

    /// FNV-1a over the rows in id order: same rows, same string, on any run.
    static func digest(of table: [String: OpenAIRates]) -> String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for id in table.keys.sorted() {
            guard let rates = table[id] else { continue }
            let row = "\(id):\(rates.input):\(rates.cachedInput):\(rates.output):\(rates.cacheWrite):\(rates.longContextThreshold ?? 0);"
            for byte in row.utf8 { hash = (hash ^ UInt64(byte)) &* 0x100_0000_01b3 }
        }
        return String(hash, radix: 36)
    }

    /// The rate a turn of `model` at `date` is priced at, and its source: the exact id first, then the id with a
    /// dated suffix stripped, each through the catalog's entry in force at `date` before the build's own row. A
    /// catalog entry that updates a build row prices only turns from its effective date on.
    static func resolve(_ model: String, at date: Date = Date()) -> (rates: OpenAIRates, source: PriceSource)? {
        let name = normalize(model)
        let rows = book.rows
        for id in [name, withoutDateSuffix(name)].compactMap({ $0 }) {
            guard let row = rows[id] else { continue }
            if let entry = row.catalog?.entry(at: date) {
                // An entry that repeats the build's row is the build's number, and is labelled so (ModelPricing.resolve).
                return (entry.rates, entry.rates == row.builtIn ? .builtIn(snapshotDate) : .catalog(entry.effective))
            }
            if let builtIn = row.builtIn { return (builtIn, .builtIn(snapshotDate)) }
        }
        return nil
    }

    /// The row Codex's own default model carries, which `estimate` falls back to for an id it cannot place at all.
    static let defaultModel = "gpt-6.2-sol"

    /// The rate a turn is priced at when nothing may go unpriced: `resolve` first, and failing it a guess labelled
    /// `.family`, so the card names it "a family guess" rather than counting the turn as free. The guess drops
    /// trailing `-word`s until a row matches (`gpt-6-astra-law` → `gpt-6-astra`, `gpt-5.4-cyber` → `gpt-5.4`), and
    /// an id with no row in its line at all, such as Codex's hidden `codex-auto-review` approval model, which OpenAI
    /// publishes no price for, takes `defaultModel`'s row: the model the reviewer runs beside.
    static func estimate(_ model: String, at date: Date = Date()) -> (rates: OpenAIRates, source: PriceSource)? {
        if let exact = resolve(model, at: date) { return exact }
        let name = normalize(model)
        guard !name.isEmpty else { return nil }
        var parts = name.split(separator: "-")
        while parts.count > 1 {
            parts.removeLast()
            if let parent = resolve(parts.joined(separator: "-"), at: date) { return (parent.rates, .family) }
        }
        return resolve(defaultModel, at: date).map { ($0.rates, .family) }
    }

    static func rates(for model: String, at date: Date = Date()) -> OpenAIRates? {
        resolve(model, at: date)?.rates
    }

    static func cost(of tokens: TokenBreakdown, model: String?, at date: Date = Date()) -> Double? {
        guard let model, let rates = rates(for: model, at: date) else { return nil }
        return rates.cost(tokens)
    }

    /// `openai/gpt-5.3-codex` and a capitalised id both collapse to the plain lowercase id.
    static func normalize(_ model: String) -> String {
        let name = model.lowercased().trimmingCharacters(in: .whitespaces)
        guard let slash = name.lastIndex(of: "/") else { return name }
        return String(name[name.index(after: slash)...])
    }

    /// `gpt-5-mini-2025-08-07` → `gpt-5-mini`. A dated snapshot carries the same row as the id it snapshots, which
    /// the page shows directly by listing both (`gpt-4.1` and `gpt-4.1-2025-04-14` price identically). Only a
    /// trailing `-YYYY-MM-DD` is stripped, so no other suffix can reach a row that was not written for it.
    static func withoutDateSuffix(_ name: String) -> String? {
        let parts = name.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count > 3 else { return nil }
        let widths = [4, 2, 2]
        guard zip(parts.suffix(3), widths).allSatisfy({ part, width in
            part.count == width && part.allSatisfy { $0.isASCII && $0.isNumber }
        }) else { return nil }
        return parts.dropLast(3).joined(separator: "-")
    }
}

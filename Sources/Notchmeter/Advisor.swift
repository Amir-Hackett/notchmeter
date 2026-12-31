import Foundation

/// One line saying what to do next. Priority orders the strip and the notifications; the symbol is the
/// non-colour channel beside the text; a URL, when there is one, is where the line points (a vendor's status page).
struct Advice: Identifiable, Equatable, Sendable {
    enum Priority: Int, Comparable, Sendable {
        /// A tool is waiting on the user.
        case attention
        /// A window runs out before its reset, or real money started flowing.
        case danger
        /// A concrete move is available now: switch models, wait for a reset, notice an unusual burn.
        case warn
        /// Headroom elsewhere, or the time of day.
        case info

        static func < (lhs: Priority, rhs: Priority) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    let id: String
    let tool: ToolID?
    let priority: Priority
    let symbol: String
    let text: String
    let url: URL?
    /// The headroom clause the text ends with (" Codex weekly is at 22%."), empty when it carries none, so the
    /// strip can say it once across its lines (`Advisor.withoutRepeatedHeadroom`) without parsing the sentence.
    let headroom: String

    init(id: String, tool: ToolID?, priority: Priority, symbol: String, text: String, url: URL? = nil, headroom: String = "") {
        self.id = id
        self.tool = tool
        self.priority = priority
        self.symbol = symbol
        self.text = text
        self.url = url
        self.headroom = headroom
    }

    /// The same line with its headroom clause dropped from the end; unchanged when the text does not end with it.
    func withoutHeadroom() -> Advice {
        guard !headroom.isEmpty, text.hasSuffix(headroom) else { return self }
        return Advice(id: id, tool: tool, priority: priority, symbol: symbol, text: String(text.dropLast(headroom.count)), url: url)
    }

    /// The sentence has a figure in it: a digit in any script's decimal digits, or a currency sign. What
    /// screen-share privacy (UsageStore.hidesFigures) keeps off the panel.
    var carriesFigure: Bool {
        text.unicodeScalars.contains { CharacterSet.decimalDigits.contains($0) || $0.properties.generalCategory == .currencySymbol }
    }
}

/// Extra-usage credits rose since the last reading: by how much, over how long, and whether the plan windows
/// still had room (the "why am I paying" signature).
struct ExtraUsageRise: Equatable, Sendable {
    let amountUSD: Double
    let over: TimeInterval
    /// The most-used plan window's used fraction at the time; nil with no plan window.
    let planUsed: Double?
    let firstThisMonth: Bool
}

/// The prescriptive layer: every meter in the panel says how much; these rules say what to do about it. Each
/// rule is a pure function of the current readings and the cost summary, so it can be pinned by a test. The
/// combined list is sorted by priority, capped at three, and empty when there is nothing worth saying.
enum Advisor {
    /// A login beside the one a tool uses by itself. `reading` carries the vendor's own window ids; `tagged` the
    /// same windows as they are known outside it (AccountWindows), which is what the drain log's keys name.
    struct Account {
        let id: String
        let name: String
        let reading: UsageReading
        let tagged: UsageReading
    }

    struct Context {
        /// Readings of the visible tools, in the user's tool order: the live ones and the cached reading a
        /// rate-limit wait keeps on screen; a stale reading kept beside a fault is not one (`UsageStore.readyReadings`).
        var readings: [UsageReading]
        var awaitingInput: Set<ToolID> = []
        /// The sessions waiting on the user, newest first, of every tool whose hook reports them; each carries its
        /// tool, and the waiting line filters by it.
        var waitingSessions: [AgentSession] = []
        var cost: CostSummary? = nil
        var timeFormat: TimeFormatPreference = .auto
        /// Preferences.toolOrder: lists waiting tools in this order and breaks a tie for the tool with the most room.
        var toolOrder: [ToolID] = ToolID.allCases
        /// Measured drain per window ("tool/window" → fraction per hour) from the drain log; used before the even-burn projection.
        var drainRates: [String: Double] = [:]
        /// The run-out interval per window ("tool/window") where the drain log has enough history.
        var runOuts: [String: RunOutInterval] = [:]
        /// The spend budget, in US dollars, for the calendar month and the week.
        var monthlyBudgetUSD: Double? = nil
        var weeklyBudgetUSD: Double? = nil
        var extraUsageRise: ExtraUsageRise? = nil
        /// The peak window that applies to a tool.
        var peakHours: [ToolID: PeakHours] = [:]
        /// The other logins of the tools above that have a reading to steer by (ToolAccounts.swift). Apart from
        /// `readings`, because every rule that weighs one window of a tool against another would otherwise weigh two
        /// people's plans against each other.
        var accounts: [Account] = []
        /// Tools whose session stopped on a rate limit or waits on quota, per the hook.
        var limitHitTools: Set<ToolID> = []
        /// Tools whose endpoint is answering server errors, so the wait line points at the status page.
        var serverTrouble: [ToolID: Int] = [:]
        var metering: MeteringRatio? = nil
        /// The Claude sessions' prompt-cache figures over the current 5-hour block (PromptCache.summary).
        var promptCache: PromptCacheSummary? = nil
        /// The screen is shared and the privacy setting is on (UsageStore.hidesFigures): no line may carry money
        /// or a figure. The store also leaves the spend, the budgets and the project names out of the context;
        /// this drops what the readings still put in a sentence (a percentage, a run-out time).
        var hidesFigures = false
        var now: Date = Date()
        var calendar: Calendar = .current

        func rank(_ tool: ToolID) -> Int {
            toolOrder.firstIndex(of: tool) ?? toolOrder.count
        }
    }

    static let limit = 3
    /// Another tool counts as somewhere to route work once this much of its main window is left.
    static let routingHeadroom = 0.5
    /// A per-model window this far used is worth routing away from...
    static let modelNearlyOut = 0.85
    /// ...to a model or the overall weekly window with at least this much left.
    static let modelHeadroom = 0.4
    /// A window this far used, when the hook reports a limit hit, is the one that was hit.
    static let atLimit = 0.9
    /// Claude's weekly window with at least this much left makes clearing the session window worth a line.
    static let limitResetHeadroom = 0.4
    /// The last hour costing this many times the usual active hour is worth a line.
    static let burnThreshold = 3.0
    /// A window that is out or behind and resets within this is worth waiting for rather than switching away from.
    static let waitHorizon: TimeInterval = 3600
    /// A Codex reset credit expiring within this while a window is behind is worth a line.
    static let creditHorizon: TimeInterval = 24 * 3600
    /// Off-peak arriving within this is worth telling the user to queue the long job for.
    static let offPeakHorizon: TimeInterval = 3600
    /// The plan windows both under this while extra usage rises is the mis-routing signature.
    static let planRoomForAlarm = 0.9
    /// Today's 1-hour cache-write share this far under the 30-day norm is a TTL shift.
    static let cacheShiftMargin = 0.25
    static let cacheShiftMinimumWrites = 100_000
    /// Prompt-cache misses in the current 5-hour block worth a line, or rewritten tokens worth one on their own.
    static let promptCacheMisses = 3
    static let promptCacheRewrittenTokens = 200_000

    static func advise(_ context: Context) -> [Advice] {
        let runOuts = runOut(context)
        // Another login's window running out says nothing of the tool's own.
        let alreadyRouted = Set(runOut(context, readings: context.readings).compactMap(\.tool))
        // A model already used up is the one line that says what to do now, so it goes ahead of the forecasts,
        // which say what may happen later; a model nearly out keeps its place among the other moves.
        let routing = modelRouting(context)
        let all = waiting(context)
            + extraUsage(context)
            + routing.filter { $0.priority == .danger }
            + runOuts
            + limitHit(context)
            + limitReset(context)
            + budget(context)
            + otherAccount(context)
            + routing.filter { $0.priority != .danger }
            + waitForReset(context)
            + resetCredits(context)
            + burn(context)
            + [metering(context)].compactMap { $0 }
            + [cacheShift(context.cost)].compactMap { $0 }
            + [promptCache(context)].compactMap { $0 }
            + serverTrouble(context)
            + peak(context)
            + crossProvider(context).filter { $0.tool.map { !alreadyRouted.contains($0) } ?? true }
        // Before the cap, so a line withheld for its figures leaves room for one that has none.
        let shown = context.hidesFigures ? all.map { $0.withoutHeadroom() }.filter { !$0.carriesFigure } : all
        return withoutRepeatedHeadroom(Array(shown.enumerated()
            .sorted { ($0.element.priority.rawValue, $0.offset) < ($1.element.priority.rawValue, $1.offset) }
            .map(\.element)
            .prefix(limit)))
    }

    /// The headroom clause answers every run-out line the same way ("Codex weekly is at 22%"), so the strip says
    /// it once, on the first line that carries it, and the lines under it keep their own sentence. This runs after
    /// the sort and the cap, on the strip alone: a notification body is built one line at a time through
    /// `runOutText` and keeps the clause, as does the sample notification. Two lines pointing at different tools
    /// each keep theirs, because each clause is news.
    static func withoutRepeatedHeadroom(_ lines: [Advice]) -> [Advice] {
        var said: Set<String> = []
        return lines.map { line in
            guard !line.headroom.isEmpty, !said.insert(line.headroom).inserted else { return line }
            return line.withoutHeadroom()
        }
    }

    // MARK: - Rules

    /// A tool waiting for the user outranks everything: the meters cannot move until they answer. With a hook's
    /// session ids the line names the project: "Claude Code is waiting in notchmeter (and 1 more)." The phrase is
    /// built from that tool's own waiting sessions, so one assistant's projects never appear under another's name.
    static func waiting(_ context: Context) -> [Advice] {
        ToolID.allCases.filter(context.awaitingInput.contains).sorted { context.rank($0) < context.rank($1) }.map { tool in
            let name = tool.productName
            if let phrase = SessionTracker.waitingPhrase(context.waitingSessions.filter { $0.tool == tool }) {
                return Advice(id: "waiting/\(tool.rawValue)", tool: tool, priority: .attention, symbol: "hand.raised.fill",
                              text: L("%1$@ is waiting in %2$@.", name, phrase))
            }
            return Advice(id: "waiting/\(tool.rawValue)", tool: tool, priority: .attention, symbol: "hand.raised.fill",
                          text: L("%@ is waiting for your input.", name))
        }
    }

    /// Every window behind pace with a run-out time, soonest first, each pointing at the tool with the most room.
    static func runOut(_ context: Context) -> [Advice] {
        runOut(context, readings: context.readings + context.accounts.map(\.tagged))
    }

    private static func runOut(_ context: Context, readings: [UsageReading]) -> [Advice] {
        var found: [(eta: TimeInterval, advice: Advice)] = []
        for reading in readings {
            let headroom = headroomSuffix(besides: reading.tool, in: context)
            for window in reading.windows where !window.isComparison {
                guard let eta = secondsToRunOut(window, tool: reading.tool, context: context),
                      let text = runOutText(tool: reading.tool, window: window, context: context, headroom: headroom) else { continue }
                found.append((eta, Advice(id: "run-out/\(reading.tool.rawValue)/\(window.id)", tool: reading.tool, priority: .danger,
                                          symbol: "exclamationmark.triangle.fill", text: text, headroom: headroom)))
            }
        }
        return found.sorted { $0.eta < $1.eta }.map(\.advice)
    }

    /// Real money started flowing: the first rise of extra-usage credits in a month is worth a line, and a rise
    /// while the plan windows still have room is the mis-routing signature and is said louder.
    static func extraUsage(_ context: Context) -> [Advice] {
        guard let rise = context.extraUsageRise, rise.amountUSD > 0 else { return [] }
        let over = ResetText.duration(max(60, rise.over))
        if let planUsed = rise.planUsed, planUsed < planRoomForAlarm {
            return [Advice(id: "extra/room", tool: .claude, priority: .danger, symbol: "creditcard.trianglebadge.exclamationmark",
                           text: L("Extra usage rose %1$@ in %2$@ while your plan has %3$ld%% left; check /usage.", Money.dollars(rise.amountUSD), over, percent(1 - planUsed)),
                           url: ProviderLinks.usage(.claude))]
        }
        guard rise.firstThisMonth else { return [] }
        return [Advice(id: "extra/first", tool: .claude, priority: .warn, symbol: "creditcard",
                       text: L("You are now paying: extra usage rose %@ this month.", Money.dollars(rise.amountUSD)), url: ProviderLinks.usage(.claude))]
    }

    /// The hook says a session stopped on a rate limit or waits on quota: name the reset, whatever else has room.
    /// The quieter `/limit-reset` offer is `limitReset`, a rule of its own so it does not need the hook's word.
    static func limitHit(_ context: Context) -> [Advice] {
        context.readings.flatMap { reading -> [Advice] in
            guard context.limitHitTools.contains(reading.tool) else { return [] }
            // A comparison window (Today's spend against a usual day) is full on any busy day and resets at
            // midnight; it is not a limit, so it is never the one that was hit (CodeRabbit, #178).
            let candidates = reading.windows.filter { window in
                guard !window.isComparison, let resetsAt = window.resetsAt, resetsAt > context.now, let used = window.usedFraction else { return false }
                return used >= atLimit
            }
            let hit = candidates.min(by: { ($0.resetsAt ?? .distantFuture) < ($1.resetsAt ?? .distantFuture) })
            let line: Advice
            if let hit, let resetsAt = hit.resetsAt {
                line = Advice(id: "limit/\(reading.tool.rawValue)/\(hit.id)", tool: reading.tool, priority: .warn, symbol: "clock.arrow.circlepath",
                              text: L("%1$@ hit its limit; %2$@ resets in %3$@.", reading.tool.productName, name(hit, of: reading.tool), ResetText.duration(resetsAt.timeIntervalSince(context.now))))
            } else {
                line = Advice(id: "limit/\(reading.tool.rawValue)", tool: reading.tool, priority: .warn, symbol: "clock.arrow.circlepath",
                              text: L("%@ hit its rate limit; wait for the reset.", reading.tool.productName))
            }
            return [line]
        }
    }

    /// Claude Code's `/limit-reset`, which users report as a once-a-week command that clears the 5-hour window
    /// and leaves the weekly cap where it was. The rule is community-sourced: as of 2026-09-20 Anthropic's
    /// documentation does not describe the command, so the line says "may have" and is `.info`, never louder.
    /// A rule of its own, keyed on the Claude reading rather than on the hook: it is offered whenever the
    /// session window reads at its limit, whether or not a hook is installed to say a turn stopped on it (the
    /// status line and the endpoint alone see the window full between prompts), or when the hook recorded a rate
    /// limit that no window at its limit accounts for (the reading trails the hook, and the session is the
    /// likeliest) — and only while the weekly still has room to spend, since clearing the session buys nothing
    /// when the week is what is short.
    static func limitReset(_ context: Context) -> [Advice] {
        context.readings.flatMap { reading -> [Advice] in
            guard reading.tool == .claude,
                  let session = reading.windows.first(where: { $0.id == "five_hour" }),
                  let weekly = reading.windows.first(where: { $0.id == "seven_day" }), left(of: weekly) >= limitResetHeadroom
            else { return [] }
            let sessionFull = (session.usedFraction ?? 0) >= atLimit
            let hookSaysHit = context.limitHitTools.contains(.claude)
                && !reading.windows.contains { ($0.usedFraction ?? 0) >= atLimit && ($0.resetsAt ?? .distantPast) > context.now }
            guard sessionFull || hookSaysHit else { return [] }
            return [Advice(id: "limit-reset", tool: .claude, priority: .info, symbol: "arrow.counterclockwise.circle",
                           text: L("Claude Code may have a /limit-reset this week: it clears the 5-hour window, not the weekly cap."))]
        }
    }

    /// The month (or the week since the weekly window started) projected against the budget. The budget is one
    /// number over every tool, so the spend it is measured against is the total; where more than one tool is
    /// spending, the line names whichever is most of it, because that is where a cut would come from.
    static func budget(_ context: Context) -> [Advice] {
        guard let cost = context.cost else { return [] }
        var lines: [Advice] = []
        if let budget = context.monthlyBudgetUSD, budget > 0 {
            let spent = cost.totals(.month).cost
            let elapsed = BudgetPeriod.month(now: context.now, calendar: context.calendar).elapsedFraction(now: context.now)
            lines.append(contentsOf: budgetLines(id: "month", spent: spent, budget: budget, elapsed: elapsed, period: L("month"),
                                                 leader: leader(cost, range: .month)))
        }
        if let budget = context.weeklyBudgetUSD, budget > 0, let week = cost.week {
            let elapsed = min(1, max(0, context.now.timeIntervalSince(week.start) / Period.week))
            lines.append(contentsOf: budgetLines(id: "week", spent: cost.totals(.week).cost, budget: budget, elapsed: elapsed, period: L("week"),
                                                 leader: leader(cost, range: .week)))
        }
        return lines
    }

    /// The tool that is most of a range's spend, when more than one tool is spending at all.
    static func leader(_ cost: CostSummary, range: CostRange) -> (tool: ToolID, cost: Double)? {
        let spending = cost.providers.map { (tool: $0.tool, cost: $0.totals(range).cost) }.filter { $0.cost > 0 }
        guard spending.count > 1, let top = spending.max(by: { $0.cost < $1.cost }) else { return nil }
        return top
    }

    private static func budgetLines(id: String, spent: Double, budget: Double, elapsed: Double, period: String,
                                    leader: (tool: ToolID, cost: Double)?) -> [Advice] {
        let share = leader.map { L(" %1$@ is %2$@ of it.", $0.tool.displayName, Money.dollars($0.cost, cents: false)) } ?? ""
        if spent >= budget {
            return [Advice(id: "budget/\(id)/over", tool: leader?.tool, priority: .danger, symbol: "dollarsign.circle.fill",
                           text: L("The %1$@'s %2$@ is past the %3$@ budget.", period, Money.dollars(spent, cents: false), Money.dollars(budget, cents: false)) + share)]
        }
        guard elapsed >= 0.1 else { return [] }
        let projected = spent / elapsed
        guard projected > budget else { return [] }
        return [Advice(id: "budget/\(id)", tool: leader?.tool, priority: .warn, symbol: "dollarsign.circle",
                       text: L("At this rate the %1$@ costs %2$@ against a %3$@ budget.", period, Money.dollars(projected, cents: false), Money.dollars(budget, cents: false)) + share)]
    }

    /// A tool whose main window is on track or behind, while another tool still has most of its own left.
    static func crossProvider(_ context: Context) -> [Advice] {
        context.readings.compactMap { reading in
            guard let main = mainWindow(of: reading), let pace = Pace.status(for: main, now: context.now), pace != .ahead,
                  let other = headroom(besides: reading.tool, in: context)
            else { return nil }
            return Advice(id: "route/\(reading.tool.rawValue)/\(other.tool.rawValue)", tool: reading.tool, priority: .info, symbol: "arrow.triangle.branch",
                          text: L("%1$@ has %2$ld%% of its %3$@ left.", other.tool.displayName, percent(other.left), name(other.window)))
        }
    }

    /// A per-model window nearly used up while another model, or the overall window, has room: the cheapest move
    /// there is, so it is said once per tool for the fullest model. Like is set against like: a tool that meters
    /// each model over several windows (OpenCode Go's 5-hour, 7-day and 31-day; Codex Spark's session and weekly)
    /// has a model's 5-hour share compared with another model's 5-hour share, or with the tool-wide 5-hour window,
    /// never with a month, since a percentage of one says nothing about the other.
    static func modelRouting(_ context: Context) -> [Advice] {
        context.readings.compactMap { reading in
            let scoped = reading.windows.filter { $0.model != nil && $0.usedFraction != nil }
            guard let hot = scoped.filter({ ($0.usedFraction ?? 0) >= modelNearlyOut }).max(by: { ($0.usedFraction ?? 0) < ($1.usedFraction ?? 0) }),
                  let used = hot.usedFraction
            else { return nil }
            let alike = scoped.filter { $0.periodDuration == hot.periodDuration }
            let alternative: (name: String, model: String?, used: Double)?
            if let other = alike.filter({ $0.model != hot.model && left(of: $0) >= modelHeadroom }).max(by: { left(of: $0) < left(of: $1) }),
               let otherModel = other.model, let otherUsed = other.usedFraction {
                alternative = (otherModel, otherModel, otherUsed)
            } else if let main = overallWindow(of: reading, period: hot.periodDuration), let mainUsed = main.usedFraction, 1 - mainUsed >= modelHeadroom {
                alternative = (L("Overall %@", name(main)), nil, mainUsed)
            } else {
                alternative = nil
            }
            guard let alternative else { return nil }
            return Advice(id: "model/\(reading.tool.rawValue)/\(hot.id)", tool: reading.tool, priority: used >= 1 ? .danger : .warn, symbol: "arrow.left.arrow.right",
                          text: L("%1$@ is %2$ld%%. %3$@ is %4$ld%%. Switch models, not tools.",
                                  name(hot), percent(used), alternative.name, percent(alternative.used))
                              + tokenizerCaveat(between: hot.model, and: alternative.model))
        }
    }

    /// " Fable counts about 30% more tokens for the same text." when the two models count with different
    /// vocabularies (`Tokenizer`), naming the one on the newer side whichever way the switch runs; empty when
    /// they share one or either cannot be placed. The overall window has no model and gets no clause.
    static func tokenizerCaveat(between hot: String?, and alternative: String?) -> String {
        guard let hot, let alternative, Tokenizer.straddle(hot, alternative) else { return "" }
        let newer = Tokenizer.generation(of: hot) == .current ? hot : alternative
        return L(" %@ counts about 30%% more tokens for the same text.", newer)
    }

    /// One login of a tool nearly out while another of the same tool has room: the figure, and no instruction. Which
    /// account a piece of work may be done on is the reader's to know. The window named is the other login's tightest,
    /// so the room said is room there is.
    static func otherAccount(_ context: Context) -> [Advice] {
        ToolAccount.tools.compactMap { tool in
            guard let hot = logins(of: tool, in: context).first(where: { ($0.tightest.usedFraction ?? 0) >= modelNearlyOut }),
                  let other = roomyLogin(of: tool, besides: hot.id, in: context) else { return nil }
            return Advice(id: "account/\(tool.rawValue)/\(other.id ?? "main")", tool: tool, priority: .warn, symbol: "person.2",
                          text: L("%1$@ has %2$ld%% of its %3$@ left.", other.name, percent(left(of: other.tightest)), name(other.tightest)))
        }
    }

    /// A tool's logins with a tool-wide limit to weigh, its own first, each with the most used of them. The spend
    /// limit counts though a status line gives it no period: a login that has used it up has no room, whatever its
    /// week says. Extra usage does not, being what comes on top of the limits.
    private static func logins(of tool: ToolID, in context: Context) -> [(id: String?, name: String, paid: Bool, tightest: LimitWindow)] {
        let accounts = context.accounts.filter { $0.reading.tool == tool }
        guard !accounts.isEmpty else { return [] }
        let own = context.readings.filter { $0.tool == tool }.map { (id: String?.none, name: L("%@ main login", tool.displayName), reading: $0) }
        let all = own + accounts.map { (id: String?.some($0.id), name: "\(tool.displayName) \($0.name)", reading: $0.reading) }
        return all.compactMap { login in
            let limits = login.reading.windows.filter { $0.usedFraction != nil && $0.model == nil && ($0.periodDuration != nil || $0.id == "spend_limit") && !$0.isComparison }
            guard let tightest = limits.max(by: { ($0.usedFraction ?? 0) < ($1.usedFraction ?? 0) }) else { return nil }
            return (login.id, login.name, login.reading.isPaid, tightest)
        }
    }

    /// The other login with the most room in its tightest window, when that is room enough to move to.
    private static func roomyLogin(of tool: ToolID, besides id: String?, in context: Context) -> (id: String?, name: String, paid: Bool, tightest: LimitWindow)? {
        logins(of: tool, in: context).filter { $0.id != id && $0.paid && left(of: $0.tightest) >= modelHeadroom }
            .max { left(of: $0.tightest) < left(of: $1.tightest) }
    }

    /// A window that is out or behind pace, resetting within the hour, while no other tool has room: waiting beats
    /// switching. Said once per tool for the soonest reset; it points at the status page while the tool's endpoint
    /// is answering server errors.
    static func waitForReset(_ context: Context) -> [Advice] {
        context.readings.compactMap { reading in
            guard headroom(besides: reading.tool, in: context) == nil, roomyLogin(of: reading.tool, besides: nil, in: context) == nil,
                  !context.limitHitTools.contains(reading.tool) else { return nil }
            let soon = reading.windows.filter { window in
                guard !window.isComparison, let used = window.usedFraction, let resetsAt = window.resetsAt, resetsAt > context.now,
                      resetsAt.timeIntervalSince(context.now) <= waitHorizon else { return false }
                return used >= 1 || Pace.status(for: window, now: context.now) == .behind
            }
            guard let window = soon.min(by: { ($0.resetsAt ?? .distantFuture) < ($1.resetsAt ?? .distantFuture) }), let resetsAt = window.resetsAt else { return nil }
            return Advice(id: "wait/\(reading.tool.rawValue)/\(window.id)", tool: reading.tool, priority: .warn, symbol: "clock.arrow.circlepath",
                          text: L("%1$@ %2$@ resets in %3$@; wait rather than switch.", reading.tool.displayName, name(window, of: reading.tool),
                                  ResetText.duration(resetsAt.timeIntervalSince(context.now))),
                          url: context.serverTrouble[reading.tool] != nil ? ProviderLinks.status(reading.tool) : nil)
        }
    }

    /// A Codex reset credit that expires within a day while a Codex window is behind pace: claim it in Codex.
    static func resetCredits(_ context: Context) -> [Advice] {
        context.readings.compactMap { reading in
            guard let credit = reading.windows.first(where: { $0.id == "reset_credits" }), let expiresAt = credit.resetsAt,
                  expiresAt > context.now, expiresAt.timeIntervalSince(context.now) <= creditHorizon,
                  reading.windows.contains(where: { !$0.isComparison && (Pace.status(for: $0, now: context.now) == .behind || ($0.usedFraction ?? 0) >= 1) })
            else { return nil }
            return Advice(id: "credit/\(reading.tool.rawValue)", tool: reading.tool, priority: .warn, symbol: "gift.fill",
                          text: L("A %1$@ reset credit expires in %2$@. Claim it in %1$@.", reading.tool.displayName,
                                  ResetText.duration(expiresAt.timeIntervalSince(context.now))))
        }
    }

    /// An hour that cost several times a normal one, named per tool. Only a source whose entries carry a time of
    /// day can say (Claude Code's transcripts, Codex's rollouts); a day-resolution export reports no burn at all.
    /// With no single tool over the line but every tool together over it, the total is said instead.
    static func burn(_ context: Context) -> [Advice] {
        guard let cost = context.cost else { return [] }
        let hot = cost.providers
            .filter { ($0.burnMultiple ?? 0) >= burnThreshold }
            .sorted { context.rank($0.tool) < context.rank($1.tool) }
        if !hot.isEmpty {
            return hot.map { provider in
                Advice(id: "burn/\(provider.tool.rawValue)", tool: provider.tool, priority: .warn, symbol: "flame.fill",
                       text: L("%1$@ burned %2$@ this hour — %3$@ its 30-day average.", provider.tool.productName,
                               Money.dollars(provider.lastHour ?? 0), Burn.multiple(provider.burnMultiple ?? 0)))
            }
        }
        guard cost.providers.count > 1, let burn = cost.burnMultiple, burn >= burnThreshold else { return [] }
        return [Advice(id: "burn", tool: nil, priority: .warn, symbol: "flame.fill",
                       text: L("Every tool together burned %1$@ this hour — %2$@ your 30-day average.", Money.dollars(cost.lastHour), Burn.multiple(burn)))]
    }

    /// The session window metering about twice as heavily as the 30-day norm: the number behind "did they change something".
    static func metering(_ context: Context) -> Advice? {
        guard let ratio = context.metering, ratio.isHeavier, let multiple = ratio.multiple, let median = ratio.median else { return nil }
        return Advice(id: "metering", tool: .claude, priority: .warn, symbol: "scalemass",
                      text: L("The session is metering about %1$@ heavier than your norm: %2$@ per 1%% vs %3$@.", Burn.multiple(multiple),
                              Money.tokens(Int(ratio.tokensPerPercent.rounded())), Money.tokens(Int(median.rounded()))))
    }

    /// Today's cache writes moved to the 5-minute tier against the 30-day norm: more re-caching, more quota per turn.
    /// Claude's writes alone: another tool's have no 1-hour tier and would read as a shift.
    static func cacheShift(_ cost: CostSummary?) -> Advice? {
        guard let cost = cost?.claudeOnly, let shift = CacheTTL.shift(today: cost.totals(.today).tokens, norm: cost.totals(.last30Days).tokens) else { return nil }
        return Advice(id: "cache-ttl", tool: .claude, priority: .warn, symbol: "clock.badge.exclamationmark",
                      text: L("Cache writes today are %1$ld%% 1-hour against a 30-day norm of %2$ld%%: the 5-minute tier re-caches more often and costs more quota per turn.",
                              percent(shift.today), percent(shift.norm)))
    }

    /// Claude Code's prompt cache kept missing this block: the misses and the tokens they wrote back, priced,
    /// with the cause Claude Code diagnosed and, for a changing tool list, what to look at. Claude Code's count,
    /// never Notchmeter's inference (docs/accuracy.md, "The prompt cache").
    static func promptCache(_ context: Context) -> Advice? {
        guard let cache = context.promptCache, cache.misses >= promptCacheMisses || cache.rewrittenTokens >= promptCacheRewrittenTokens else { return nil }
        var text = L("Your prompt cache missed %1$ld times — %2$@ rewritten.", cache.misses,
                     PromptCache.rewrittenText(tokens: cache.rewrittenTokens, usd: cache.rewrittenUSD))
        if let cause = cache.lastCause {
            text += " " + L("Cause: %@.", PromptCache.causeText(cause))
            if let hint = PromptCache.hint(for: cause) { text += " " + hint }
        }
        return Advice(id: "prompt-cache", tool: .claude, priority: .warn, symbol: "arrow.trianglehead.2.clockwise.rotate.90.circle", text: text)
    }

    /// A vendor answering server errors: the reading is stale through no fault of the login; the status page says why.
    static func serverTrouble(_ context: Context) -> [Advice] {
        context.serverTrouble.sorted { context.rank($0.key) < context.rank($1.key) }.map { tool, code in
            Advice(id: "status/\(tool.rawValue)", tool: tool, priority: .info, symbol: "antenna.radiowaves.left.and.right.slash",
                   text: L("%1$@'s usage endpoint is answering HTTP %2$ld; check its status page.", tool.displayName, code), url: ProviderLinks.status(tool))
        }
    }

    /// Inside Anthropic's peak window: say so, and when off-peak is under an hour away, say to queue the long job for it.
    static func peak(_ context: Context) -> [Advice] {
        context.readings.compactMap { reading in
            guard let peak = context.peakHours[reading.tool], peak.isPeak(at: context.now), let boundary = peak.nextBoundary(after: context.now) else { return nil }
            let until = boundary.date.timeIntervalSince(context.now)
            if until <= offPeakHorizon {
                return Advice(id: "peak/\(reading.tool.rawValue)/soon", tool: reading.tool, priority: .info, symbol: "moon",
                              text: L("Off-peak in %@: start the long job then.", ResetText.duration(until)))
            }
            return Advice(id: "peak/\(reading.tool.rawValue)", tool: reading.tool, priority: .info, symbol: "sun.max",
                          text: L("Peak hours until %@: the session projection assumes the peak rate.", PeakHours.clock(boundary.date, format: context.timeFormat, timeZone: context.calendar.timeZone)))
        }
    }

    // MARK: - Notification copy

    /// A spend budget reaches the scheduler as a window of a Claude reading (`NotificationScheduler.budgetReading`),
    /// because the scheduler keys its memory on a tool and the key has to hold for the whole period, whichever
    /// tool is most of the month's spend that day. The money inside it is every tool's, so the copy must not take
    /// the tool at its word: "Claude Monthly budget has run out" was what a Cursor-only spender read, while the
    /// strip's own budget line named Cursor. The same prefix `mainWindow` filters on.
    static func isBudget(_ window: LimitWindow) -> Bool {
        window.id.hasPrefix("budget_")
    }

    static func alertTitle(_ alert: PaceAlert) -> String {
        isBudget(alert.window) ? alert.window.label : "\(alert.tool.displayName) \(alert.window.label)"
    }

    /// The same prescriptive line the strip would show for the window, in the state the alert reports.
    static func alertBody(_ alert: PaceAlert, context: Context) -> String {
        let window = alert.window
        if isBudget(window), let body = budgetAlertBody(alert, context: context) { return body }
        let suffix = headroomSuffix(besides: alert.tool, in: context)
        switch alert.stage {
        case .behind, .runningOut, .limitHit:
            if let text = runOutText(tool: alert.tool, window: window, context: context) { return text }
            let reset = ResetText.line(resetsAt: window.resetsAt, hasLimit: true, display: .exact, timeFormat: context.timeFormat,
                                       now: context.now, calendar: context.calendar)
            return L("%1$@ %2$@ has run out. %3$@.%4$@", alert.tool.displayName, name(window, of: alert.tool), reset, suffix)
        case .onTrack:
            let projected = Pace.evaluate(window, now: context.now)?.projectedFraction ?? 1
            return L("%1$@ %2$@ is close to pace: ~%3$ld%% left at reset.%4$@", alert.tool.displayName, name(window, of: alert.tool), percent(max(0, 1 - projected)), suffix)
        case .reminder:
            let remaining = window.resetsAt.map { ResetText.duration($0.timeIntervalSince(context.now)) } ?? ""
            return L("%1$@ %2$@ resets in %3$@.", alert.tool.displayName, name(window, of: alert.tool), remaining)
        case .reset:
            let next = window.resetsAt.flatMap { resetsAt in
                window.periodDuration.map { period in
                    ResetText.line(resetsAt: resetsAt.addingTimeInterval(period), hasLimit: true, display: .exact, timeFormat: context.timeFormat,
                                   now: context.now, calendar: context.calendar)
                }
            }
            if let next { return L("%1$@ %2$@ reset — 100%% until it %3$@.", alert.tool.displayName, name(window, of: alert.tool), Localization.capitalisesNouns ? next : next.prefix(1).lowercased() + next.dropFirst()) }
            return L("%1$@ %2$@ reset — 100%% available.", alert.tool.displayName, name(window, of: alert.tool))
        }
    }

    /// The budget's sentences, on keys of their own with no vendor in them: "the monthly budget", never "the Claude
    /// monthly budget". The generic keys are not reused with a blank tool argument because a translation may hang
    /// a particle off that argument — ja renders "%1$@ %2$@ has run out" as "%1$@ の%2$@を…", and a blank first
    /// argument would leave "の" dangling. The headroom suffix is left off as well: room left on another tool
    /// answers a quota that is running out, not money that is, and the suffix would otherwise name a tool whose
    /// spend is already inside the total. nil for a reminder or a reset, which a budget never gets: only an
    /// adopted reading's windows are watched, and the budget reading is built for the scheduler alone.
    private static func budgetAlertBody(_ alert: PaceAlert, context: Context) -> String? {
        let window = alert.window
        switch alert.stage {
        case .behind, .runningOut, .limitHit:
            if let text = budgetRunOutText(window, tool: alert.tool, context: context) { return text }
            let reset = ResetText.line(resetsAt: window.resetsAt, hasLimit: true, display: .exact, timeFormat: context.timeFormat,
                                       now: context.now, calendar: context.calendar)
            return L("The %1$@ is spent. %2$@.", name(window), reset)
        case .onTrack:
            let projected = Pace.evaluate(window, now: context.now)?.projectedFraction ?? 1
            return L("The %1$@ is close to pace: ~%2$ld%% left at reset.", name(window), percent(max(0, 1 - projected)))
        case .reminder, .reset:
            return nil
        }
    }

    /// "At this rate you pass the monthly budget Sep 24 at 00:00, 6d before it resets." The even-burn projection
    /// only: the drain log never sees a budget window, so there is no measured interval to widen it with.
    private static func budgetRunOutText(_ window: LimitWindow, tool: ToolID, context: Context) -> String? {
        guard let resetsAt = window.resetsAt, let eta = secondsToRunOut(window, tool: tool, context: context) else { return nil }
        let runsOutAt = context.now.addingTimeInterval(eta)
        let when = L("%1$@ at %2$@", ResetText.dayPhrase(runsOutAt, now: context.now, calendar: context.calendar),
                     ResetText.time(runsOutAt, format: context.timeFormat, calendar: context.calendar))
        let margin = ResetText.duration(resetsAt.timeIntervalSince(runsOutAt))
        return L("At this rate you pass the %1$@ %2$@, %3$@ before it resets.", name(window), when, margin)
    }

    // MARK: - Pieces

    /// "At this rate you hit the Claude weekly cap tomorrow at 2:00 PM, 3d 4h before reset. Codex weekly is at 22%."
    /// With a wide run-out interval from the drain log whose edges both fall before the reset: "…cap today between
    /// 2:10 and 3:40 PM…", or, when the edges fall on different days, "…cap between today at 11:50 PM and tomorrow
    /// at 12:30 AM…": a day per edge, because one day printed for both read as "today between 23:50 and 00:30".
    /// The times are `RunOutInterval.presentation`'s, the rule the card uses, so a narrow interval reads as its
    /// midpoint here as there and the margin is measured from the same time; until 0.6.0 this quoted the earliest
    /// edge while the card above it printed the midpoint. An interval whose slow edge lasts past the reset names
    /// its near edge as a single time here, the one the card gives as "from": the strings shipped in every language
    /// have no third form. The headroom clause is the tool's own; `runOut` passes it in so the strip can drop a
    /// repeat, and a notification body, built here alone, keeps it.
    static func runOutText(tool: ToolID, window: LimitWindow, context: Context) -> String? {
        runOutText(tool: tool, window: window, context: context, headroom: headroomSuffix(besides: tool, in: context))
    }

    static func runOutText(tool: ToolID, window: LimitWindow, context: Context, headroom: String) -> String? {
        guard let resetsAt = window.resetsAt, let eta = secondsToRunOut(window, tool: tool, context: context) else { return nil }
        let runsOutAt = context.now.addingTimeInterval(eta)
        if !RecentPace.applies(to: window),
           case .range(let from, let to)? = context.runOuts["\(tool.rawValue)/\(window.id)"]?.presentation(now: context.now, resetsAt: resetsAt) {
            let fromText = ResetText.time(from, format: context.timeFormat, calendar: context.calendar)
            let toText = ResetText.time(to, format: context.timeFormat, calendar: context.calendar)
            let fromDay = ResetText.dayPhrase(from, now: context.now, calendar: context.calendar)
            guard context.calendar.isDate(from, inSameDayAs: to) else {
                let toDay = ResetText.dayPhrase(to, now: context.now, calendar: context.calendar)
                return L("At this rate you hit the %1$@ %2$@ cap between %3$@ and %4$@.%5$@", tool.displayName, name(window, of: tool),
                         L("%1$@ at %2$@", fromDay, fromText), L("%1$@ at %2$@", toDay, toText), headroom)
            }
            return L("At this rate you hit the %1$@ %2$@ cap %3$@ between %4$@ and %5$@.%6$@", tool.displayName, name(window, of: tool), fromDay, fromText, toText, headroom)
        }
        let when = L("%1$@ at %2$@", ResetText.dayPhrase(runsOutAt, now: context.now, calendar: context.calendar),
                     ResetText.time(runsOutAt, format: context.timeFormat, calendar: context.calendar))
        let margin = ResetText.duration(resetsAt.timeIntervalSince(runsOutAt))
        return L("At this rate you hit the %1$@ %2$@ cap %3$@, %4$@ before reset.%5$@",
                 tool.displayName, name(window, of: tool), when, margin, headroom)
    }

    /// The window a routing decision spends: the longest tool-wide window with a limit (weekly for Claude and
    /// Codex, the billing cycle for Cursor).
    static func mainWindow(of reading: UsageReading) -> LimitWindow? {
        reading.windows
            .filter { $0.usedFraction != nil && $0.model == nil && $0.periodDuration != nil && !$0.id.hasPrefix("budget_") && !$0.isComparison }
            .max { ($0.periodDuration ?? 0) < ($1.periodDuration ?? 0) }
    }

    /// The tool-wide window of `period`'s length, the one a per-model window of that length is a share of; with no
    /// length declared (Antigravity's buckets), the main window.
    static func overallWindow(of reading: UsageReading, period: TimeInterval?) -> LimitWindow? {
        guard let period else { return mainWindow(of: reading) }
        return reading.windows.first {
            $0.usedFraction != nil && $0.model == nil && $0.periodDuration == period && !$0.id.hasPrefix("budget_") && !$0.isComparison
        }
    }

    /// The other tool with the most of its main window left, when that is at least the routing headroom; on a tie,
    /// the one the user placed first. A tool on a free plan is never the answer, however empty its window: its
    /// room is not worth routing a paid tool's work to (`UsageReading.isPaid`), so neither the headroom clause
    /// nor the room-elsewhere line names it.
    static func headroom(besides tool: ToolID, in context: Context) -> (tool: ToolID, window: LimitWindow, left: Double)? {
        context.readings
            .filter { $0.tool != tool && $0.isPaid }
            .compactMap { reading in mainWindow(of: reading).map { (tool: reading.tool, window: $0, left: left(of: $0)) } }
            .filter { $0.left >= routingHeadroom }
            .max { ($0.left, -Double(context.rank($0.tool))) < ($1.left, -Double(context.rank($1.tool))) }
    }

    static func headroomSuffix(besides tool: ToolID, in context: Context) -> String {
        guard let other = headroom(besides: tool, in: context), let used = other.window.usedFraction else { return "" }
        return L(" %1$@ %2$@ is at %3$ld%%.", other.tool.displayName, name(other.window, of: other.tool), percent(used))
    }

    /// "weekly", "session", "included usage"; a per-model window carries its cadence: "Fable weekly", "Gemini Pro
    /// daily", or "Gemini Pro quota" while the tool declares no window length. A per-model window whose label
    /// already names its window the way the card does ("Kimi K3 5-hour", "GPT 5.3 Codex Spark Session":
    /// `WindowLabel.scoped`) is named as the card names it, so the sentence and the card agree.
    static func name(_ window: LimitWindow) -> String {
        guard let model = window.model else { return window.name.inSentence }
        if case .scoped = window.name { return window.name.inSentence }
        return "\(model) \(cadence(window.periodDuration))"
    }

    /// The window's name for a sentence that already names the tool. A per-model window is named after the label
    /// the vendor gave the model, and some vendors put their own name inside it — Cursor splits its plan into
    /// "Cursor models" and "Other models" — so the sentence would say it twice: "the Cursor Cursor models 31-day
    /// window cap". The tool's name is dropped from the front of the window's when it is already there.
    static func name(_ window: LimitWindow, of tool: ToolID) -> String {
        let full = name(window)
        let prefix = tool.displayName + " "
        guard full.hasPrefix(prefix), full.count > prefix.count else { return full }
        return String(full.dropFirst(prefix.count))
    }

    static func cadence(_ period: TimeInterval?) -> String {
        switch period {
        case nil: L("quota")
        case Period.week?: L("weekly")
        case Period.day?: L("daily")
        case Period.fiveHours?: L("session")
        case let period?: L("%@ window", ResetText.windowName(period: period))
        }
    }

    static func percent(_ fraction: Double) -> Int {
        Int((fraction * 100).rounded())
    }

    private static func left(of window: LimitWindow) -> Double {
        1 - (window.usedFraction ?? 1)
    }

    /// The moment the advice names and sorts on. A window of a day or longer has one answer, its own projection
    /// (RecentPace, else the even burn), and never the last hour's rate, which would forecast a week from one busy
    /// hour. A shorter one takes the run-out interval's presented time when the log has one (the midpoint of a
    /// narrow interval, the near edge of a wide one, which is the time the card shows, so the panel names one time
    /// for one event), else the measured drain, else the even-burn projection. An interval with nothing to show,
    /// because even its fast edge lasts past the reset, falls through like an absent one.
    private static func secondsToRunOut(_ window: LimitWindow, tool: ToolID, context: Context) -> TimeInterval? {
        guard let used = window.usedFraction, let resetsAt = window.resetsAt, let period = window.periodDuration else { return nil }
        guard Pace.status(for: window, now: context.now) == .behind else { return nil }
        if RecentPace.applies(to: window) { return Pace.secondsToRunOut(window, now: context.now) }
        if let shown = context.runOuts["\(tool.rawValue)/\(window.id)"]?.presentation(now: context.now, resetsAt: resetsAt) {
            return shown.at.timeIntervalSince(context.now)
        }
        if let measured = Pace.secondsToRunOut(usedFraction: used, rate: context.drainRates["\(tool.rawValue)/\(window.id)"], resetsAt: resetsAt, now: context.now) {
            return measured
        }
        return Pace.secondsToRunOut(usedFraction: used, resetsAt: resetsAt, period: period, now: context.now)
    }
}

/// A spend budget as it was typed: an amount in a currency, with the rate per dollar that currency converted at
/// when it was typed. Kept that way rather than in dollars so that the figure the user typed is the figure
/// Settings, the Cost card and the Advice strip show back whatever the day's rate does; the dollar figure the
/// spend is measured against is derived where it is used and follows the rate in use (docs/accuracy.md, *The
/// budget*). Before 0.9.0 the dollar figure was the one kept, which held still only while the rate did.
struct Budget: Codable, Equatable, Sendable {
    var amount: Double
    var code: String
    var rate: Double

    /// The budget field's text as a budget in the currency shown: a positive amount, a comma accepted for the
    /// decimal point; nil for anything else, which is no budget.
    static func parse(_ text: String, at conversion: CurrencyConversion) -> Budget? {
        let number = Double(text.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: "."))
        guard let amount = number, amount.isFinite, amount > 0 else { return nil }
        return Budget(amount: amount, code: conversion.code, rate: conversion.rate)
    }

    /// In dollars: at the rate in use while the budget is in the currency shown, so the comparison follows the
    /// day's rate; after a change of currency, at the rate it was typed at, the last one its own currency was
    /// known at here.
    func usd(at conversion: CurrencyConversion) -> Double {
        let divisor = code == conversion.code ? conversion.rate : rate
        return divisor > 0 ? amount / divisor : amount
    }

    /// In the currency shown: the amount as typed while it is that currency, and otherwise converted through
    /// dollars, which is what the budget field shows after a change of currency until the budget is typed again.
    func shown(at conversion: CurrencyConversion) -> Double {
        code == conversion.code ? amount : usd(at: conversion) * conversion.rate
    }

    /// For the oracle's `pref` event: the amount and its currency, the two the user chose.
    var oracleFields: [String: Any] { ["amount": amount, "code": code] }
}

/// The calendar month as a budget period: where it stands between its first and last moment.
struct BudgetPeriod: Equatable, Sendable {
    let start: Date
    let end: Date

    static func month(now: Date, calendar: Calendar = .current) -> BudgetPeriod {
        let start = calendar.date(from: calendar.dateComponents([.year, .month], from: now)) ?? now
        let end = calendar.date(byAdding: .month, value: 1, to: start) ?? now.addingTimeInterval(Period.month)
        return BudgetPeriod(start: start, end: end)
    }

    var duration: TimeInterval { end.timeIntervalSince(start) }

    func elapsedFraction(now: Date) -> Double {
        guard duration > 0 else { return 1 }
        return min(1, max(0, now.timeIntervalSince(start) / duration))
    }
}

/// The 1-hour share of cache writes, today against the 30-day norm.
enum CacheTTL {
    static func oneHourShare(_ tokens: TokenBreakdown) -> Double? {
        let writes = tokens.cacheWrite5m + tokens.cacheWrite1h
        guard writes > 0 else { return nil }
        return Double(tokens.cacheWrite1h) / Double(writes)
    }

    /// Today's share and the norm when today sits more than the margin under it and has enough writes to mean it.
    static func shift(today: TokenBreakdown, norm: TokenBreakdown) -> (today: Double, norm: Double)? {
        guard today.cacheWrite5m + today.cacheWrite1h >= Advisor.cacheShiftMinimumWrites,
              let todayShare = oneHourShare(today), let normShare = oneHourShare(norm), normShare - todayShare > Advisor.cacheShiftMargin
        else { return nil }
        return (todayShare, normShare)
    }
}

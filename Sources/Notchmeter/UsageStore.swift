import AppKit
import Foundation
import Observation
import os

private let log = Logger(subsystem: "com.amirhackett.notchmeter", category: "usage")

/// Last good reading per tool, so rings are populated the moment the app launches.
struct ReadingCache {
    private let defaults: UserDefaults
    private let key = "lastGoodReadings"

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func load() -> [ToolID: UsageReading] {
        guard let data = defaults.data(forKey: key),
              let list = try? JSONDecoder().decode([UsageReading].self, from: data)
        else { return [:] }
        return list.reduce(into: [:]) { $0[$1.tool] = $1 }
    }

    func store(_ reading: UsageReading) {
        var all = load()
        all[reading.tool] = reading
        save(all)
    }

    func remove(_ tool: ToolID) {
        var all = load()
        all[tool] = nil
        save(all)
    }

    private func save(_ all: [ToolID: UsageReading]) {
        if let data = try? JSONEncoder().encode(Array(all.values)) {
            defaults.set(data, forKey: key)
        }
    }
}

extension ProviderRegistry {
    /// Every provider, each reading its own opt-in switch (ProviderOptIn) from these defaults at fetch time. This
    /// is the only registry: a second, argument-free overload of it once shadowed this one and built providers
    /// with their second reads hard-wired off, which is how Cursor's usage export never ran in the app.
    static func all(defaults: UserDefaults = .standard) -> [any UsageProvider] {
        [ClaudeProvider(),
         CodexProvider(defaults: defaults),
         CursorProvider(defaults: defaults),
         CodeAssistProvider(tool: .gemini),
         CodeAssistProvider(tool: .antigravity),
         CopilotProvider(defaults: defaults),
         KimiProvider(),
         OpenCodeProvider()]
    }
}

/// The last extra-usage figure seen, persisted so a relaunch cannot report the same rise twice.
struct ExtraUsageMemory: Codable, Equatable {
    var amountUSD: Double
    var seenAt: Date
    /// "2026-09": the month a rise was last reported in.
    var risenIn: String?

    static let defaultsKey = "extraUsageMemory"
}

@MainActor
@Observable
final class UsageStore {
    /// Every change is reported to the oracle once the store has started; start() reports the launch state itself.
    private(set) var statuses: [ToolID: ToolStatus] = [:] {
        didSet {
            guard started else { return }
            for tool in ToolID.allCases where statuses[tool] != oldValue[tool] {
                Oracle.shared.emit("reading", Oracle.fields(tool, status(tool)))
            }
        }
    }
    /// The logins beside the ones the tools use by themselves, on or off, in the order the card lists them, and the
    /// state each one's own reading is in, by account id (ToolAccounts.swift). `statuses` never says anything of
    /// them, nor they of it: a login that stops answering takes no other login's figures with it.
    private(set) var accounts: [ToolAccount] = []
    private(set) var accountStatuses: [String: ToolStatus] = [:] {
        didSet {
            guard started else { return }
            for account in accounts where accountStatuses[account.id] != oldValue[account.id] {
                guard let status = accountStatuses[account.id] else { continue }
                Oracle.shared.emit("accountReading", Oracle.fields(account.tool, status).merging(["account": account.id]) { _, new in new })
            }
        }
    }
    private(set) var lastUpdated: Date?
    private(set) var nextRefresh: [ToolID: Date] = [:]
    private(set) var cost: CostSummary?
    private(set) var costScanning = false
    /// Why every read is on hold, for the footer; nil while polling.
    private(set) var pauseReason: PauseReason?
    private(set) var onBattery = false
    private(set) var lowPowerMode = false
    /// When each tool's files last changed, or its hook last fired (every assistant's).
    private(set) var lastActivity: [ToolID: Date] = [:]
    /// The sessions the hooks report and the ones the scan found without them, each under its tool, and which are
    /// waiting on the user.
    private(set) var sessions = SessionTracker()
    /// The newest status-line payload from Claude Code, while a session runs.
    private(set) var statusline: Statusline.Message?
    /// The last hour's move per window, and 24 hourly points per window, from the drain log.
    private(set) var drains: [DrainLog.Key: Drain] = [:]
    private(set) var drainSeries: [DrainLog.Key: [Double?]] = [:]
    /// The run-out interval per window where the drain log holds enough history.
    private(set) var runOuts: [DrainLog.Key: RunOutInterval] = [:]
    /// Set by `--smoke --idle-sim`: the idle clock pretends this much time has passed since any activity.
    private(set) var simulatedIdle: TimeInterval?
    /// Something is capturing the screen (ScreenCaptureMonitor); with the privacy setting on, figures are hidden.
    private(set) var screenCaptured = false
    /// Whether any assistant's hooks file carries Notchmeter's entry, read once the launch repair has run (and
    /// again whenever Settings looks), so the Sessions card can say "no sessions" rather than vanish before the
    /// first event arrives. A cached answer, because the view must not read files as it draws.
    var hooksInstalled = false
    /// Which assistants' files carry Notchmeter's hook, current or not, cached where `hooksInstalled` is: the
    /// Sessions card offers the hook (its upgrade line) only for a detected row whose assistant has none.
    var hookInstalledTools: Set<ToolID> = []
    /// Whether OpenCode's plugin file is in place, for the one line the Sessions card adds under rows read from
    /// OpenCode's database: with the file there, the rows are waiting for OpenCode to restart and load it rather
    /// than for the user to add it.
    var openCodePluginInstalled: Bool { hookInstalledTools.contains(.opencode) }
    /// One line the footer shows beside the schedule: a hook repaired at launch, the awake assertion held.
    private(set) var footerNote: String?
    /// Extra-usage credits rose since the last reading (kept for an hour, for the advice strip).
    private(set) var extraUsageRise: ExtraUsageRise?
    /// Tools whose endpoint last answered a server error, by status code.
    private(set) var serverTrouble: [ToolID: Int] = [:]
    /// Whether the awake assertion is held right now (AwakeKeeper mirrors it).
    private(set) var keepingAwake = false
    /// What Cursor's usage export last answered, so the Cost card can say why Cursor has no figure of its own.
    private(set) var cursorExport: CursorExportRead?
    /// What GitHub last said about the Copilot seat's AI credits, for the same line on the card.
    private(set) var copilotCredits: CopilotCreditsRead?
    /// How many polls in a row each Gemini CLI and Antigravity window has read untouched, per row, for the
    /// staleness guard (CodeAssistStaleness).
    @ObservationIgnored private var untouchedRuns: [ToolID: [String: CodeAssistStaleness.Run]] = [:]
    /// The range the Cost card on the open panel is showing. It lived in the card as `@State` until 0.6.0, which
    /// left every other render of the card guessing: "Copy as image" on the whole panel rebuilt NotchExpandedView
    /// for the pasteboard, and the fresh card inside it opened on Today whatever the panel said, so a user reading
    /// $6,412 on 90d pasted a panel saying $118. The per-card copy was seeded by hand in 0.5.0; the panel copy
    /// could not be, because the action in App.swift cannot see a card's state. Held here, the live card writes
    /// it and every card built with no range of its own reads it, so a whole-panel render matches the panel
    /// without being told. Not a preference: it is not saved, and a launch starts on Today.
    var spendRange: SpendCard.Range = .today
    let prefs: Preferences

    @ObservationIgnored private let providers: [ToolID: any UsageProvider]
    @ObservationIgnored private var loops: [ToolID: Task<Void, Never>] = [:]
    @ObservationIgnored private var sleepers: [ToolID: Task<Void, Error>] = [:]
    @ObservationIgnored private var resetTimers: [ToolID: Task<Void, Never>] = [:]
    /// The read in progress for each tool, so a second one can wait for it rather than run beside it or be lost.
    @ObservationIgnored private var inflight: [ToolID: Task<Void, Never>] = [:]
    @ObservationIgnored private var backoff: [ToolID: TimeInterval] = [:]
    /// How much longer than its base cadence a row waits after the vendor said it does not serve this account
    /// (`ProviderError.notServed`): an hour on top of the five minutes, so a permanent answer is checked about
    /// hourly rather than at every poll, and still checked, in case it stops being permanent.
    static let notServedBackoff: TimeInterval = 3600

    /// The extra wait the last read left on `tool`'s next poll: 0 after a good reading or a calm answer, the
    /// vendor's Retry-After after a 429, an hour after `notServed`. Read by the tests that pin those rules; the
    /// loop itself adds it in `waitUntilDue`.
    func backoffAfterLastRead(_ tool: ToolID) -> TimeInterval { backoff[tool] ?? 0 }
    /// Cursor's subagents (CursorSubagents): where each conversation the hook has named stands, and the events
    /// of the ones Cursor's database is still being asked about, in the order they came. The places are a test's
    /// to replace with a smaller set.
    @ObservationIgnored var cursorChats = CursorSubagents.Places()
    @ObservationIgnored private var cursorUnplaced: [String: [(message: Hook.Message, at: Date, reply: HookSocket.Reply?)]] = [:]
    /// Stands in for that read of Cursor's database, so no test opens a real one. Nil from it is a read that failed.
    /// Its second word is whether a subagent's chat's name may be read with the rest (CursorChatNames.allowed).
    @ObservationIgnored var cursorParentReader: (@Sendable (Set<String>, Bool) -> [String: CursorSubagents.Record]?)?
    /// The waits between its re-reads (CursorSubagents.retries); a test's are shorter.
    @ObservationIgnored var cursorParentRetries = CursorSubagents.retries
    /// When each subagent's chat was last read again for its line on the row (describeCursorSubagentAgain).
    @ObservationIgnored private var cursorDescribed: [String: Date] = [:]
    /// Cursor's chat names (CursorChatNames): when each conversation id was last read for, the read in flight, and
    /// the follow-up armed for a chat Cursor may name after its turn has ended.
    @ObservationIgnored private var cursorNamesTried: [String: Date] = [:]
    @ObservationIgnored private var cursorNameRead: Task<Void, Never>?
    /// Each Cursor transcript followed for its task list, by path, and the ones being read now (followCursorPlan).
    /// `cursorPlanAgain` is a conversation whose transcript changed while its read was already running; one coalesced
    /// read follows when the current one finishes, so a `TodoWrite` that lands mid-read is not left until a later event.
    @ObservationIgnored private var cursorPlans: [String: FollowedCursorPlan] = [:]
    /// Whose `~/.cursor` the plan and transcript paths are checked against; a test's is a folder of its own.
    @ObservationIgnored var cursorHome: URL = Paths.home
    @ObservationIgnored private var cursorPlanReads: Set<String> = []
    @ObservationIgnored private var cursorPlanAgain: [String: (sessionID: String, host: String?)] = [:]
    /// Cursor's own cards on screen, by session (CursorAccessibility), while *Mirror Cursor's cards* is on.
    private(set) var cursorCards: [String: [CursorCard]] = [:]
    /// What the last View Plan, Build or card press on a session came to, for the row's note; each is taken down
    /// `cursorNoteLife` after it was put up (noteCursorAction).
    private(set) var cursorActionNotes: [String: String] = [:]
    @ObservationIgnored private var cursorNoteClears: [String: Task<Void, Never>] = [:]
    static let cursorNoteLife: Duration = .seconds(20)
    @ObservationIgnored var cursorUI: CursorUIControlling = LiveCursorUI()
    @ObservationIgnored private var cursorWatch: Task<Void, Never>?
    /// When the watch last read Cursor's windows (cursorReadDue); nil once a spell of reading is over.
    @ObservationIgnored private var lastCursorRead: Date?
    /// What the last read of Cursor's windows found, as it found it (cursorCardsSeen): what a row shows is put
    /// together from this and from the questions read from Cursor's database, and either can change alone.
    @ObservationIgnored private var cursorWindowCards: [CursorCard] = []
    /// The questions Cursor's database says are waiting, as the cards their rows show, by session
    /// (CursorQuestions, readCursorQuestions); when the read they came from began; and when a question on each
    /// session was last sent from the notch. A question the database still held a moment before it was sent is
    /// not put back by that older read. A card here carries what has been picked on it in the notch
    /// (pickCursorChoice): Cursor's own card is not touched until the answers are sent (answerCursorQuestion).
    @ObservationIgnored private var cursorAsked: [String: CursorCard] = [:]
    @ObservationIgnored private var cursorAskedAt = Date.distantPast
    /// When the database was last read for them, whatever it found (CursorQuestions.reads), and whether the
    /// next read is the first after a spell when none could be made.
    @ObservationIgnored private var cursorAskedRead = Date.distantPast
    @ObservationIgnored private var cursorAskedCatchUp = true
    @ObservationIgnored private var cursorQuestionSent: [String: Date] = [:]
    /// The database's card each of them was, for the chats whose question was last sent from the notch: the wait
    /// in `cursorSentGrace` is for that question, and another the chat asks straight after is not held up by it.
    @ObservationIgnored private var cursorQuestionSentCards: [String: String] = [:]
    /// The questions whose answers are on their way to Cursor's card (answerCursorQuestion), by chat, and the
    /// ones answered from the notch, as the cards they were, each with when a window last drew it. A read of
    /// Cursor's window must not put either back on a row as the window's own card: the first is being answered,
    /// and a window that is put away can go on showing the second long after Cursor has taken its answer. An
    /// answered one is forgotten `cursorAnsweredLife` after a window last drew it.
    @ObservationIgnored private var cursorAnswering: [String: CursorCard] = [:]
    @ObservationIgnored private var cursorAnswered: [(card: CursorCard, drawn: Date)] = []
    @ObservationIgnored var cursorAnsweredLife: TimeInterval = 30
    /// How long after a question was sent from the notch a read of the database has to have begun to be believed
    /// when it still says the question is waiting: Cursor writes the answer as it takes it, a moment after the press.
    static let cursorSentGrace: TimeInterval = 3
    /// Stands in for the read of Cursor's database, so no test opens a real one. Nil from it is a read that failed.
    @ObservationIgnored var cursorQuestionReader: (@Sendable (Set<String>) -> [String: CursorAsked]?)?
    /// Question cards the notch has stopped answering, by id: a pick on one could not be read back, Cursor would
    /// not take a press on it, or its answers could not be put on Cursor's own card. Such a card is shown from
    /// then on with its choices as words and Answer in Cursor (cursorCardsSeen), since a second press would be a
    /// guess. Forgotten when the card has gone.
    @ObservationIgnored private var cursorCardsShownOnly: Set<String> = []
    /// The cards one of whose buttons is being pressed (pressCursorCard). Observed: the row holds the card's buttons
    /// until the press has come back.
    private(set) var cursorPressing: Set<String> = []
    /// Counts presses begun and ended, so a read of Cursor's window that was out across either is not applied
    /// (readCursorCards): what it saw is from before the press settled the card.
    @ObservationIgnored private var cursorPressCount = 0
    /// The row each card on screen was first put on, by card: which chat spoke last changes while a card waits.
    @ObservationIgnored private var cursorCardOwners: [String: String] = [:]
    /// Cursor's windows were read since the tree was last handed back, so Cursor is owed a `release`.
    @ObservationIgnored private var cursorTreeAsked = false
    /// Build is in its own read of Cursor's windows (`cursorPlanAction`). The tree stays up until that read,
    /// and a press it starts, have finished: handing it back in the middle drops the elements the press uses.
    @ObservationIgnored private var cursorPlanScanning = false
    /// Cards whose chat's name was looked up among Cursor's own names, and the ones whose look-up is still out
    /// (awaitsChatNames). A card is looked up once, and waits off the rows only while its look-up is out.
    @ObservationIgnored private var cursorCardNamesTried: Set<String> = []
    @ObservationIgnored private var cursorCardNameReads: Set<String> = []
    /// Reads Cursor's own chat names for conversation ids; nil reads them from Cursor's state database. A test's is
    /// a closure of its own.
    @ObservationIgnored var cursorChatNameReader: (@Sendable (Set<String>) -> [String: String])?
    @ObservationIgnored private var cursorNameFollowUp: Task<Void, Never>?
    /// OpenCode's sessions read from its own database while its plugin is silent (OpenCodeSessions): the loop, what
    /// the last read said of each session, the files' fingerprint at that read and when it was taken, and whether
    /// the plugin has spoken this run, after which the reading stands down.
    @ObservationIgnored private var openCodeWatch: Task<Void, Never>?
    @ObservationIgnored private var openCodeSeen: [String: OpenCodeSessions.Seen]?
    @ObservationIgnored private var openCodeFingerprint: String?
    @ObservationIgnored private var openCodeReadAt: Date?
    @ObservationIgnored private(set) var openCodePluginSpoke = false
    @ObservationIgnored private var lastFetch: [ToolID: Date] = [:]
    @ObservationIgnored private let cache: ReadingCache
    /// Nil where the other logins are not looked for: the tests, the demo and the asset renderers, which must never
    /// meet this Mac's own.
    @ObservationIgnored private let accountFinder: ToolAccountFinder?
    @ObservationIgnored private let accountProvider: (ToolAccount) -> (any UsageProvider)?
    @ObservationIgnored private let accountCache: AccountReadingCache
    @ObservationIgnored private var accountReads: [String: AccountRead] = [:]
    /// Counts the looks for other logins, so that only the newest one's answer is taken (`findAccounts`).
    @ObservationIgnored private var accountScan = 0
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    /// The socket the hook and status-line commands write to (HookSocket.swift); nil until `start`, and in a
    /// sidecar run, which must never take the running app's socket from under it.
    @ObservationIgnored private var hookSocket: HookSocket.Listener?
    /// IOKit's mains/battery transition source (PowerSource.observeTransitions), held so it is not collected.
    @ObservationIgnored private var powerSourceWatch: CFRunLoopSource?
    @ObservationIgnored private var costEngine: CostEngine
    @ObservationIgnored private var activity: AgentActivity
    /// Claude Cowork's watch (`startCoworkWatch`): the reader, which keeps its place in each task's log between
    /// reads (over the Claude app's own folder, or a folder a test lays out), the loop that runs it, and whether
    /// the Claude app is running, kept by the workspace's launch and quit notices so nothing is read while it is not.
    @ObservationIgnored private let coworkReader: CoworkReader
    @ObservationIgnored private var coworkWatch: Task<Void, Never>?
    @ObservationIgnored private(set) var claudeAppRunning = false
    @ObservationIgnored private let drainLog: DrainLog?
    @ObservationIgnored private(set) var drainSamples: [DrainLog.Key: [DrainSample]] = [:]
    /// The drain log's boundary rows (DrainLog.Boundary), read once at launch; the newest Claude one floors the
    /// metering median (`meteringSince`).
    @ObservationIgnored private(set) var drainBoundaries: [DrainLog.Boundary] = []
    @ObservationIgnored private var tick: Task<Void, Never>?
    @ObservationIgnored private var resetTimer: Task<Void, Never>?
    /// Releases a waiting or finished ring the moment its own clock runs out (armSignalRelease).
    @ObservationIgnored private var signalRelease: Task<Void, Never>?
    @ObservationIgnored private var lastCostScan: Date?
    @ObservationIgnored private var screenLocked = false
    @ObservationIgnored private var asleep = false
    @ObservationIgnored private var screensAsleep = false
    @ObservationIgnored private var sessionInactive = false
    /// When each tool's hook last fired (the status line counts as Claude's), and when a hook last forced that
    /// tool's refresh; per tool, so a Cursor event nudges Cursor's cadence and never Claude's. The refresh times
    /// are readable so a test can hold `hookRefreshSpacing`, and the events that override it, to their word.
    @ObservationIgnored private var lastHook: [ToolID: Date] = [:]
    @ObservationIgnored private(set) var lastHookRefresh: [ToolID: Date] = [:]
    /// Claude's last endpoint read beside a fresh status line failed, so a reading with nothing from the endpoint
    /// is a read to try again rather than an account with nothing more to say (PollingPolicy.endpointDue).
    @ObservationIgnored private var claudeEndpointFailedBesideStatusline = false
    @ObservationIgnored private var wokeAt: Date?
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var alertMemory: AlertMemory
    @ObservationIgnored private var watchedResets: [String: WatchedReset] = [:]
    @ObservationIgnored private var reportedAdvice: [String]?
    @ObservationIgnored private var started = false
    @ObservationIgnored private var extraUsageMemory: ExtraUsageMemory?
    @ObservationIgnored private var extraUsageRiseAt: Date?
    @ObservationIgnored private var lastReportWrite: Date?
    @ObservationIgnored private let reportFile: URL?
    /// Receives each batch of pace alerts the scheduler decides on; wired to the Notifier by the app delegate.
    @ObservationIgnored var deliverAlerts: ([PaceAlert]) -> Void = { _ in }
    /// Advice lines worth a banner of their own (extra usage, a cache-tier shift, heavy metering).
    @ObservationIgnored var deliverAdvice: ([Advice]) -> Void = { _ in }
    /// A session (any assistant's) began waiting, or finished a turn; wired to the Notifier by the app
    /// delegate, which names the session's tool.
    @ObservationIgnored var deliverSessionEvent: (Notifier.SessionEvent, AgentSession) -> Void = { _, _ in }
    /// Where the oracle line for each hook event goes (`hookFacts`); a test swaps it to read the line back.
    @ObservationIgnored var emitHookFacts: ([String: Any]) -> Void = { Oracle.shared.emit("hook", $0) }
    /// Notices whose state has passed, to withdraw from Notification Center.
    @ObservationIgnored var removeNotifications: ([String]) -> Void = { _ in }
    /// The meter read a hook event asks for (`hookReceived`): that tool's endpoint, forced, and the loops
    /// rescheduled after it. Set in `init` to the store's own read; a test swaps it for a count, which is what pins
    /// that a `Stop` asks for one read and that no in-turn event (`Hook.quietEvents`) ever asks for any, a promise
    /// the order of `hookReceived` alone would not keep through a refactor.
    @ObservationIgnored var refreshForHook: (ToolID) -> Void = { _ in }
    /// True while the panel is open because a request opened it (App.promptRequested on a compact panel): the
    /// panel then draws the request's card alone, and closes again when the request ends. A panel the pointer
    /// had already opened keeps everything and takes the card on top. Cleared by every collapse, and by the
    /// card's own *Show the whole panel*.
    var panelOpenedForPrompt = false
    /// The requests whose *Allow always* has its other suggestions unfolded (PromptCard), by id. Kept here and not
    /// in the card's own state so the controllers see it: the edge layout measures a fresh card to size its window
    /// (`EdgePanelController.arrangements`) and refits only when something it observes changes, so an unfold the
    /// card kept to itself would be clipped to the folded height. An id leaves with its request.
    var unfoldedSuggestions: Set<String> = []

    /// Unfolds or folds *Allow always*'s other suggestions on a request; ids of requests no longer pending are
    /// dropped on the way, so the set never outgrows the requests on screen.
    func unfoldSuggestions(_ requestID: String, _ unfolded: Bool, now: Date = Date()) {
        let pending = Set(sessions.pending(now: now).map(\.request.id))
        var ids = unfoldedSuggestions.intersection(pending)
        if unfolded, pending.contains(requestID) { ids.insert(requestID) } else { ids.remove(requestID) }
        unfoldedSuggestions = ids
    }
    /// The session a glance is about (SessionAttention.glance): while set, the panel draws its
    /// NoticeCard alone, the way `panelOpenedForPrompt` draws a request's. Cleared by every collapse and by the
    /// card's own *Show the whole panel*.
    var attentionNotice: AttentionNotice?
    /// Where the last dropped file went (FileDrop), shown on the panel for FileDrop.Notice.duration.
    var dropNotice: FileDrop.Notice?
    /// The panel the one ask for a star is on (StarAsk), by its controller's `panelID`; nil when it is on none.
    private(set) var starAskPanel: UUID?
    /// The Sessions card's open lists, as "<session id>/agents" or "<session id>/todos" (SessionsCard.listKey).
    /// Held here and not as a row's own state because the panel is sized from a separate measuring copy of its
    /// content (NotchController.expandedContentSize): a list opened in view state alone grew the drawn card and
    /// not the window, and the footer was cut off under it. Here the measure sees it and the observation re-sizes.
    var openSessionLists: Set<String> = []
    /// The plans shown on their chats' rows (View Plan), by session id, each with the file it was read from so a
    /// chat that has made another plan since is not shown the old one. Open as the row's lists are, under
    /// "<session id>/plan" in `openSessionLists`; this is what the row then draws, the measuring copy of the panel
    /// reads it the same way, and the panels re-size for a change to either (NotchController.observeContent). A plan's name and summary are its author's words:
    /// read only when the preview is opened, held only while it is open, never logged, and dropped with the titles
    /// (`dropTitles`).
    private(set) var planPreviews: [String: ShownPlan] = [:]

    struct ShownPlan: Equatable, Sendable {
        let file: String
        let preview: CursorPlanFiles.Preview
    }

    /// The Simple panel's rows open in place ("tool:claude", "cost", "notes"; SimplePanel.swift), held here for the
    /// same reason as `openSessionLists`: the measuring copy of the panel has to see a row open to size the window.
    var openPanelRows: Set<String> = []
    /// The session the panel was opened on from the news peek (NotchController.open(on:)): its request card is the
    /// one drawn when several sessions hold requests, and its own card outranks another session's request. Nil the
    /// rest of the time; cleared by every collapse.
    var promptFocus: String?
    /// What an open panel is on, as the three above say it (PanelOpening), with the notice's session's Cursor cards
    /// and note. A card that is leaving its row as this is read (`cursorCardsLeaving`) still counts: the panel that
    /// was open on it takes this as it begins to close.
    var panelOpening: PanelOpening {
        var opening = PanelOpening(promptOnly: panelOpenedForPrompt, notice: attentionNotice, focus: promptFocus)
        if let id = attentionNotice?.session.id {
            opening.noticeCards = cursorCards[id] ?? cursorCardsLeaving[id] ?? []
            opening.noticeNote = cursorActionNotes[id]
        }
        return opening
    }
    /// The cards that have just left their chats' rows, by session id, only for as long as `cursorCardsChanged` is
    /// being told so (cursorCardsSeen).
    @ObservationIgnored private var cursorCardsLeaving: [String: [CursorCard]] = [:]
    /// The news the collapsed strip is naming right now (NotchNews, the peek), for `NotchNews.shownFor`; nil the
    /// rest of the time and always while Preferences.notchNews is off.
    private(set) var peek: NotchNews?
    /// Whether the peek's words are fading out where they stand before it leaves the strip (fadePeek).
    private(set) var peekFading = false
    /// Whether the closed notch is in its work phase or quiet (ClosedNotch), the hold after the last activity
    /// included. Stored and observed rather than computed in the view, because the notch is measured from the
    /// view (NotchController.refreshRegions): a phase that ended on a clock with nothing observed changing would
    /// leave the hover region the width of readouts the strip no longer draws.
    private(set) var closedNotchPhase: ClosedNotch.Phase = .quiet
    @ObservationIgnored private var closedNotchClock = ClosedNotchClock()
    /// The one look the hold asks for, when it ends with nothing else having changed.
    @ObservationIgnored private var closedNotchRecheck: Task<Void, Never>?
    /// The latest news announced, kept after its peek has gone so a repeat inside `NotchNews.repeatAfter` is known.
    @ObservationIgnored private(set) var latestNews: NotchNews?
    /// Whether a strip that can show the peek is on screen and collapsed; wired by the app delegate to its notch
    /// presenters. News that arrives with none of them (the panel open, a full-screen app over the notch, an edge
    /// layout) is still announced, but draws no words nobody would see.
    @ObservationIgnored var canPeek: () -> Bool = { false }
    /// Posts the news to VoiceOver; wired by the app delegate (NotchNewsAnnouncer).
    @ObservationIgnored var announceNews: (NotchNews.Words) -> Void = { _ in }
    @ObservationIgnored private var peekEnd: Task<Void, Never>?
    /// A session began holding for a decision its hook is waiting on; wired to NotchActions.showPrompt by the app
    /// delegate, so the panel can open on the request.
    @ObservationIgnored var promptRequested: (AgentSession, PendingRequest) -> Void = { _, _ in }
    /// A request ended (answered, passed back, overtaken or timed out), by id; wired to NotchActions.promptEnded.
    @ObservationIgnored var promptEnded: (String) -> Void = { _ in }
    /// What one read of Cursor's window changed (cursorCardsSeen): the chats on which a card began a wait, and the
    /// chats, by session id, whose cards have all gone. One call for both, so a card leaving one chat as another's
    /// arrives is one change to the panel and not a close and an open racing each other. Wired by the app
    /// delegate, which opens the panel on the card and closes it again.
    @ObservationIgnored var cursorCardsChanged: (_ started: [AgentSession], _ ended: [String]) -> Void = { _, _ in }
    /// Opens a plan file in Cursor and says whether it could (CursorPlanOpener, `cursorPlanAction`); a test swaps it
    /// so that no app is launched.
    @ObservationIgnored var openPlan: (String) -> Bool = { CursorPlanOpener.open($0) }
    /// Whether the screen is being shared, asked of the window server on the spot: `screenCaptured` follows it only
    /// while *Hide figures while screen sharing* is on, and the ask for a star keeps off a shared screen either way.
    @ObservationIgnored var screenIsShared: () -> Bool = { ScreenCapture.isCaptured() }
    /// Whether a panel is open on any display; wired by the app delegate to its presenters (`panelClosed`).
    @ObservationIgnored var panelIsOpen: () -> Bool = { false }
    /// Reads what View Plan shows of a plan file, or nil for one that is gone, not one of Cursor's own, or says
    /// nothing (CursorPlanFiles.preview); a test swaps it for a plan of its own.
    @ObservationIgnored var readPlan: (String) -> CursorPlanFiles.Preview? = { CursorPlanFiles.allowed($0).flatMap(CursorPlanFiles.preview(in:)) }
    /// Something on the panel sent the user to another app (a plan opened in Cursor); wired by the app delegate,
    /// which closes the panel so it is not left standing over what was just opened.
    @ObservationIgnored var handedOff: () -> Void = {}
    /// When each card last left a row, by card id, and how soon after that the same card coming back is the same
    /// card seen again and no new wait to open the panel on: Cursor redraws its chat as it streams, and a card can
    /// be out of its tree for a read. Kept for that long only.
    @ObservationIgnored private var cursorCardLeft: [String: Date] = [:]
    static let cursorCardFlicker: TimeInterval = 3
    /// Reads of Cursor's window in a row that came back short (CursorUIControlling.read), and how many are waited
    /// out before one is taken as it is: a read Cursor fell behind on must not take a card off its row, and a
    /// window that never reads whole must not freeze the rows either.
    @ObservationIgnored private var cursorShortReads = 0
    static let cursorShortReadLimit = 3
    /// How long a Cursor chat in a turn has said nothing before a read of Cursor's windows first asks Cursor to
    /// bring their trees up to date (cursorRefreshWanted).
    static let cursorRefreshQuiet: TimeInterval = 2
    /// The socket replies parked on a decision, by request id. Only `decide` writes to one, which is what makes
    /// the request id a nonce: a line on the socket can start a request but never settle one (HookSocket.swift).
    @ObservationIgnored private var pendingReplies: [String: HookSocket.Reply] = [:]
    /// The app-side hold per request (Preferences.promptHoldSeconds), after which the request is passed back.
    @ObservationIgnored private var promptHolds: [String: Task<Void, Never>] = [:]
    /// The working-session count changed, or the power source did; the app applies the awake assertion.
    @ObservationIgnored var awakeChanged: (Bool) -> Void = { _ in }
    /// The hook-free tier (SessionDetection): the scanner, its loop while *Find sessions without the hook* is on,
    /// and whether the last scan saw any assistant running, which is what sets how soon the next one is.
    @ObservationIgnored private let detector = SessionDetector()
    @ObservationIgnored private var detectionLoop: Task<Void, Never>?
    @ObservationIgnored private var detectionRunning = false

    static let costInterval: TimeInterval = 60
    static let hookRefreshSpacing: TimeInterval = 30
    static let awaitingInputTimeout: TimeInterval = SessionTracker.waitingTimeout
    static let resetCheckInterval: TimeInterval = 30
    /// A refresh a few seconds after a window's reset, so the freshly reset figure is on the ring at once.
    static let resetRefreshDelay: TimeInterval = 5
    static let reportWriteSpacing: TimeInterval = 30
    static let extraUsageRiseShownFor: TimeInterval = 3600

    init(prefs: Preferences, providers: [any UsageProvider] = ProviderRegistry.all(), cache: ReadingCache = ReadingCache(),
         defaults: UserDefaults = .standard, drainLog: DrainLog? = DrainLog(), reportFile: URL? = Paths.reportFile,
         coworkReader: CoworkReader = CoworkReader(), accountFinder: ToolAccountFinder? = nil,
         accountProvider: ((ToolAccount) -> (any UsageProvider)?)? = nil) {
        self.accountFinder = accountFinder
        self.accountProvider = accountProvider ?? { ToolAccountFinder.provider(for: $0, defaults: defaults) }
        self.accountCache = AccountReadingCache(defaults: defaults)
        self.prefs = prefs
        self.cache = cache
        self.defaults = defaults
        self.drainLog = drainLog
        self.reportFile = reportFile
        self.coworkReader = coworkReader
        self.alertMemory = AlertMemory.load(from: defaults)
        self.providers = providers.reduce(into: [:]) { $0[$1.tool] = $1 }
        let roots = ClaudeCostScanner.defaultRoots(extra: prefs.extraTranscriptRoots)
        self.costEngine = CostEngine(claude: ClaudeCostScanner(roots: roots))
        self.activity = Self.activity(claudeRoots: roots, providers: self.providers)
        if let data = defaults.data(forKey: ExtraUsageMemory.defaultsKey) {
            extraUsageMemory = try? JSONDecoder().decode(ExtraUsageMemory.self, from: data)
        }
        cursorExport = CursorExportRead.load(from: defaults)
        copilotCredits = CopilotCreditsRead.load(from: defaults)
        let cached = cache.load()
        for tool in ToolID.allCases {
            statuses[tool] = initialStatus(for: tool, cached: cached[tool])
        }
        // Armed here rather than in `start`: the setting governs what the tracker holds whether or not the loops run.
        observeSessionTitles()
        observeSessionReading()
        refreshForHook = { [weak self] tool in
            Task { @MainActor in
                guard let self else { return }
                await self.refresh(tool, force: true)
                self.reschedule()
            }
        }
    }

    /// The tools on screen, in the user's order (Preferences.toolOrder), less the ones with nothing to show while
    /// `Preferences.hideEmptyTools` is on. Filtered here rather than in a view, because the panel's cards, the
    /// compact strip (`compactTools`), the footer, the presence rule and the Cost card's order check all read this
    /// one list and have to agree. The floor is WindowFloor's: a rule that hides everything shows the first one.
    var visibleTools: [ToolID] {
        let shown = prefs.toolOrder.filter(isShown)
        guard prefs.hideEmptyTools else { return shown }
        let kept = shown.filter { !isEmpty($0) }
        return kept.isEmpty ? Array(shown.prefix(1)) : kept
    }

    /// The tools `visibleTools` left out for having nothing to show, in the same order; empty while the setting is
    /// off. The panel's "Add a tool" row names them.
    var hiddenEmptyTools: [ToolID] {
        let visible = Set(visibleTools)
        return prefs.toolOrder.filter { isShown($0) && !visible.contains($0) }
    }

    /// Switched on and installed, and with nothing yet to put on a card: no reading at all (`ToolStatus.idle` — a
    /// tool set up with nothing to show, which is not a fault), no spend the cost scan found, and no session its
    /// hook has reported. A tool still waiting on its first read, or one with a problem to report, is not empty:
    /// there is something coming, or something to say.
    func isEmpty(_ tool: ToolID) -> Bool {
        status(tool).hasNothingYet && meteredAccounts(of: tool).isEmpty && cost?.provider(tool) == nil && (sessions.knownCount(of: tool) ?? 0) == 0
    }

    /// The assistants the Cost card carries, in the user's order, less any the card is set to leave out. The card
    /// draws this, the self check prints it and the oracle reports it, so a tester who cannot see the card reads
    /// the same order the card does.
    var costSelection: CostSelection {
        CostSelection(all: cost?.providers ?? [], order: prefs.toolOrder, carried: prefs.costCardTools)
    }

    /// The carried assistants that reported nothing, each with the reason the app already knows. Empty before the
    /// first scan, where every tool is missing because the scan is still running.
    var costGaps: [CostGap] {
        guard cost != nil else { return [] }
        let carried = visibleTools.filter { prefs.costCardTools.contains($0) }
        return CostAbsence.gaps(carried: carried, reporting: Set(costSelection.providers.map(\.tool)),
                                cursorUsageEvents: prefs.cursorUsageEvents, cursorExport: cursorExport, copilotCredits: copilotCredits,
                                problems: carried.reduce(into: [:]) { $0[$1] = status($1).problem },
                                nothingLocal: Set(carried.filter { status($0).hasNothingYet }))
    }

    /// The plan each assistant's reading names, where it names one (a cached reading kept beside a fault included:
    /// the plan does not change because a read failed).
    var plans: [ToolID: String] {
        ToolID.allCases.reduce(into: [:]) { plans, tool in
            if let plan = status(tool).reading?.plan { plans[tool] = plan }
        }
    }

    /// The Cost card's value line (PlanValue.line) for a card on `range`: the carried assistants' API-equivalent
    /// value against what their plans cost, over that range when it is a month or longer and over the thirty days
    /// otherwise. Nil under the same gate as the card itself (spend hidden, or figures hidden while the screen is
    /// shared) and wherever the comparison cannot honestly be made.
    func planValueLine(for range: CostRange) -> String? {
        guard prefs.showSpend, !hidesFigures else { return nil }
        let span = PlanValue.valueRange(for: range)
        guard let value = PlanValue.make(selection: costSelection, plans: plans, range: span, firstUse: cost?.firstUse) else { return nil }
        return PlanValue.line(value, range: span)
    }

    /// What the usage card is built from right now (ShareCard.Input): every assistant's spend, the plans and the
    /// windows the readings name, the drain log's week of samples, and the card's choices from the preferences.
    func shareCardInput(now: Date = Date()) -> ShareCard.Input {
        let providers = cost?.providers ?? []
        let available = ShareCard.available(providers: providers, order: prefs.toolOrder)
        return ShareCard.Input(providers: providers, order: prefs.toolOrder, tools: Set(available).subtracting(prefs.shareCardHidden),
                               plans: plans,
                               windows: ToolID.allCases.reduce(into: [:]) { windows, tool in windows[tool] = status(tool).reading?.windows },
                               samples: drainSamples, firstUse: cost?.firstUse, metric: prefs.shareCardMetric, range: prefs.shareCardRange,
                               signature: prefs.shareCardSignature, now: now)
    }

    /// The tool's own login is on this Mac, or another one is and is switched on: someone who keeps only
    /// `~/.claude-work` and `~/.claude-home` still uses Claude Code.
    func isInstalled(_ tool: ToolID) -> Bool {
        (providers[tool]?.isInstalled() ?? false) || accounts.contains { $0.tool == tool && !prefs.accounts.off.contains($0.id) }
    }

    func isShown(_ tool: ToolID) -> Bool {
        prefs.enabledTools.contains(tool) && isInstalled(tool)
    }

    func status(_ tool: ToolID) -> ToolStatus {
        statuses[tool] ?? .waiting
    }

    /// Claude Code is billed by API key on this Mac: no plan windows to meter, the Cost card is the meter.
    var claudeOnAPIKey: Bool {
        if case .idle(let message) = status(.claude), message.contains("API key") { return true }
        return false
    }

    /// Tools waiting on the user: a permission prompt or a question, reported by that tool's hook. Claude Code,
    /// Codex, Gemini CLI and Copilot document a wait; Cursor does not, so its ring is never in this set. The set is
    /// read off the sessions rather than named here, so a hook that gains a wait lights the same lamps without a
    /// change in this file.
    var awaitingInput: Set<ToolID> {
        Set(sessions.waiting.map(\.tool))
    }

    func isAwaitingInput(_ tool: ToolID) -> Bool {
        awaitingInput.contains(tool)
    }

    /// When the user last attended to the rings, from `wakeFromIdle`. Not `wokeAt`: every hook event sets that one
    /// too, so it cannot tell the user's attention from the agent's own noise.
    private(set) var attendedAt: Date?

    /// What one tool is asking of the user right now (ToolSignal). The rings, the mark beside them, the card's
    /// label, the menu bar item and VoiceOver all read this one answer, so none of them can contradict another.
    /// It answers whatever `Preferences.signalRings` says: that setting decides whether the rings take the colour,
    /// not whether the fact is told, and every mark stays either way.
    func signal(_ tool: ToolID, now: Date = Date()) -> ToolSignal? {
        ToolSignal.resolve(waiting: sessions.waiting(of: tool).count, finish: sessions.finish(of: tool, now: now),
                           working: sessions.isWorking(tool), attended: attendedAt, now: now)
    }

    /// The strongest signal across a run of tools, for the menu bar pin, which has one glyph to say it in and
    /// several tools to say it about. A wait outranks a finish for the same reason it does on a ring: only the
    /// wait is blocking.
    func strongestSignal(among tools: [ToolID]? = nil, now: Date = Date()) -> (tool: ToolID, signal: ToolSignal)? {
        let found = (tools ?? visibleTools).compactMap { tool in signal(tool, now: now).map { (tool: tool, signal: $0) } }
        return found.first(where: { $0.signal.isWaiting }) ?? found.first
    }

    /// The context window's fill from the status line, while its report is fresh, and until its session reports a
    /// compaction after it (`PostCompact`): the figure then describes a conversation that has since been summarised,
    /// and the arc waits for the next status line rather than show it.
    var contextUsed: Double? {
        guard let statusline, Date().timeIntervalSince(statusline.receivedAt) < PollingPolicy.statuslineFreshFor * 4 else { return nil }
        if let id = statusline.sessionID, let compacted = sessions.sessions[id]?.lastCompaction?.at, compacted > statusline.receivedAt { return nil }
        return statusline.contextUsed
    }

    /// How loud the compact rings are, from every visible reading; the rule is in Presence.swift. It is asked per
    /// tool and the loudest answer kept, because the rule's session count is proof about one tool only: Cursor's
    /// hook saying "no conversation open" must not quieten a Claude ring whose own hook has never spoken. Hide
    /// when idle turns quiet into hidden once no agent has been active for half an hour.
    var presence: PresenceLevel {
        let level = visibleTools.map { tool in
            // Another login's window counts once a ring is set to it: the rings do not grow louder over one they
            // do not show.
            Presence.level(windows: (status(tool).reading.map(prefs.shownWindows) ?? []) + (ringReading(tool).map(prefs.ringWindows) ?? []).filter(\.isAccount),
                           awaitingInput: isAwaitingInput(tool),
                           sessions: sessions.knownCount(of: tool))
        }.max() ?? .quiet
        guard prefs.visibility == .hideWhenIdle else { return level }
        let now = Date()
        let idleFor = simulatedIdle ?? visibleTools.compactMap { lastActivity[$0] }.max().map { now.timeIntervalSince($0) }
        let nudge = visibleTools.compactMap { lastHook[$0] }.max().map { now.timeIntervalSince($0) < PollingPolicy.idleAfter } ?? false
        return Presence.hides(level: level, idleFor: nudge ? 0 : idleFor, wokeAgo: wokeAt.map { now.timeIntervalSince($0) }) ? .hidden : level
    }

    /// Whether any visible tool has just finished a turn. `wakeFromIdle` guards its publication with this: a look
    /// releases a finish, so attendance is worth recording while one is lit and worth nothing otherwise, and this
    /// is the cheapest question that tells the two apart. It deliberately does not reach `presence`: a finish that
    /// changed how loud the rings are would change how wide they are, and the strip is fitted from that width
    /// (Presence.level says what that cost).
    private var showsFinish: Bool {
        visibleTools.contains { tool in
            if case .finished = signal(tool) { return true }
            return false
        }
    }

    /// The pointer rested on the rings, or something else that should bring hidden rings back at once. The
    /// attendance is recorded whatever the visibility setting says, because a finished ring releases on being
    /// looked at and most users never turn Hide when idle on — but only while a finish is actually lit, because
    /// `attendedAt` is observed and this runs on every pointer entry into the strip: publishing it unconditionally
    /// would re-measure the notch, re-fit the edge pill and rebuild the menu bar item's menu on every hover, which
    /// is the one moment that geometry must not move. Once the look has released the finish the guard is false
    /// again, so a turn costs at most one publication however long the pointer plays over the rings.
    func wakeFromIdle() {
        if showsFinish {
            attendedAt = Date()
            updateClosedNotch()
        }
        guard prefs.visibility == .hideWhenIdle else { return }
        wokeAt = Date()
    }

    /// `--smoke --idle-sim`: every tool has been idle this long.
    func simulateIdle(minutes: Double?) {
        simulatedIdle = minutes.map { $0 * 60 }
        wokeAt = nil
    }

    func setScreenCaptured(_ captured: Bool) {
        if screenCaptured != captured { screenCaptured = captured }
        // The line leaves the panel with this, and its own watch with it (`watchStarAsk`), so it is ended here: it must
        // not come back when the sharing stops.
        if captured, starAskPanel != nil { starAskPanel = nil }
    }

    func setFooterNote(_ note: String?) {
        footerNote = note
    }

    /// A vendor's page or a pull request, from the card. Only web links leave here: `AgentSession.prLink` already
    /// refuses anything else, but a pull request URL is the one string on this path that an untrusted process can
    /// supply, so the sink checks the scheme again rather than trusting every future caller to have done so (0.5.0).
    func openURL(_ url: URL) {
        guard let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http" else {
            Oracle.shared.emit("open", ["refused": url.scheme ?? ""])
            return
        }
        Oracle.shared.emit("open", ["host": url.host ?? url.absoluteString])
        NSWorkspace.shared.open(url)
    }

    /// Digits and dollar figures are withheld while the screen is shared and the privacy setting is on.
    var hidesFigures: Bool {
        prefs.hideFromScreenShare && screenCaptured
    }

    /// Readings the Advisor may steer by: live ones, plus the cached reading a rate-limit wait keeps on screen. A
    /// reading kept beside a fault (needsAttention, failed, offline) is left out; a 429 is a wait, not a fault, and
    /// its figures still drive the rings, the card and the JSON, so the advice strip should not empty on it. It did
    /// for the first cut of 0.5.0: a 429 used to launder the cache into `.ready` and every advice line stayed up,
    /// and marking it stale dropped the tool's lines for the whole backoff while the card under them kept the figure.
    var readyReadings: [UsageReading] {
        visibleTools.compactMap {
            switch status($0) {
            case .ready(let reading): return reading
            case .rateLimited(_, let cached): return cached
            default: return nil
            }
        }
    }

    var drainRates: [String: Double] {
        drains.reduce(into: [:]) { if let rate = $1.value.perHour { $0["\($1.key.tool.rawValue)/\($1.key.window)"] = rate } }
    }

    var runOutsByKey: [String: RunOutInterval] {
        runOuts.reduce(into: [:]) { $0["\($1.key.tool.rawValue)/\($1.key.window)"] = $1.value }
    }

    /// Inside a tool's peak window right now, for the footer.
    var peakNow: Bool {
        visibleTools.contains { prefs.peakHours(for: $0)?.isPeak(at: Date()) ?? false }
    }

    func adviceContext(now: Date = Date()) -> Advisor.Context {
        // While the screen is shared with the privacy setting on, the advice gets the spend under the same gate as
        // the Cost card (NotchExpandedView.spendCard), and no project names, as the Sessions rows hide their titles;
        // `hidesFigures` then keeps any figure the readings put in a sentence off the panel.
        let hiding = hidesFigures
        let spend = prefs.showSpend && !hiding
        var context = Advisor.Context(readings: readyReadings, awaitingInput: awaitingInput.filter(isShown), waitingSessions: hiding ? [] : sessions.waiting,
                                      cost: spend ? cost : nil, timeFormat: prefs.timeFormat, toolOrder: prefs.toolOrder, drainRates: drainRates, now: now)
        context.runOuts = runOutsByKey
        context.accounts = readyAccounts
        context.monthlyBudgetUSD = spend ? prefs.monthlyBudgetUSD : nil
        context.weeklyBudgetUSD = spend ? prefs.weeklyBudgetUSD : nil
        context.extraUsageRise = !hiding && extraUsageRiseAt.map { now.timeIntervalSince($0) < Self.extraUsageRiseShownFor } == true ? extraUsageRise : nil
        context.peakHours = visibleTools.reduce(into: [:]) { $0[$1] = prefs.peakHours(for: $1) }
        context.limitHitTools = sessions.limitHitTools(now: now, besides: Set(accounts.map(\.id))).filter(isShown)
        context.serverTrouble = serverTrouble.filter { isShown($0.key) }
        context.metering = spend ? cost?.sessionMetering : nil
        // The current 5-hour block: the cost scan's block when it has one, else the five hours behind now.
        context.promptCache = hiding ? nil : promptCache(since: cost?.block?.start ?? now.addingTimeInterval(-Period.fiveHours))
        context.hidesFigures = hiding
        return context
    }

    /// What to do next, from Advisor.swift; empty when there is nothing to say.
    var advice: [Advice] {
        Advisor.advise(adviceContext())
    }

    /// When the next scheduled provider read happens, for the footer.
    var nextUpdate: Date? {
        visibleTools.compactMap { nextRefresh[$0] }.min()
    }

    /// Why the next read is later than the provider's own cadence, for the footer.
    var scheduleNote: String? {
        guard let tool = visibleTools.min(by: { (nextRefresh[$0] ?? .distantFuture) < (nextRefresh[$1] ?? .distantFuture) }) else { return nil }
        var notes: [String] = []
        let inputs = pollingInputs(for: tool)
        if let until = inputs.exhaustedUntil, PollingPolicy.isExhausted(inputs) { notes.append(L("Resets in %@", ResetText.duration(until.timeIntervalSinceNow))) }
        if inputs.sessionInactive { notes.append(L("another user is logged in")) }
        if PollingPolicy.isIdle(inputs) { notes.append(L("no agent activity")) }
        if onBattery { notes.append(L("on battery")) }
        if lowPowerMode { notes.append(L("low power mode")) }
        if peakNow { notes.append(L("peak hours")) }
        if visibleTools.contains(where: { status($0).isOffline }) { notes.append(L("Offline, retrying")) }
        return notes.isEmpty ? nil : notes.joined(separator: ", ")
    }

    /// Everything the app knows, for `--probe --json`, the local API and the oracle.
    func report(now: Date = Date(), history: Bool = false) -> UsageReport {
        UsageReport(tools: statuses, order: prefs.toolOrder, cost: prefs.showSpend ? cost : nil, advice: advice, drains: drains, runOuts: runOuts,
                    accounts: accountReports, sessions: sessions.all, history: history ? costEngine.claude.history?.load() : nil, promptCache: promptCacheToday, now: now)
    }

    func start() {
        onBattery = PowerSource.onBattery()
        lowPowerMode = PowerSource.lowPowerMode()
        sessionInactive = !LoginSession.isOnConsole()
        for tool in ToolID.allCases {
            Oracle.shared.emit("reading", Oracle.fields(tool, status(tool)))
        }
        started = true
        loadDrains()
        observeAdvice()
        for tool in ToolID.allCases where isShown(tool) {
            startLoop(tool)
        }
        startTick()
        startResetTimer()
        Task { await findAccounts() }
        startOpenCodeWatch()
        startCursorWatch()
        observeEnvironment()
        observeDetection()
        startCoworkWatch()
    }

    /// Titles off is titles gone: the titles and session names the tracker already holds are cleared the moment
    /// *Show what a session is working on* turns off, not at each session's next event, which for an idle
    /// session may never come (docs/hooks.md: with the setting off nothing of a prompt is held anywhere), and the
    /// Cowork reader drops the task titles it holds between two polls the same moment, not at its next poll (up
    /// to thirty seconds with nobody at the screen). The tracking is one-shot, so it re-arms; the preference alone
    /// is read inside it, so a hook event does not re-arm it.
    private func observeSessionTitles() {
        let titles = withObservationTracking {
            prefs.sessionTitles
        } onChange: { [weak self] in
            Task { @MainActor in self?.observeSessionTitles() }
        }
        if !titles { dropTitles() }
    }

    /// Everything of a prompt the app holds, gone: the sessions' titles and names, the copy of its session an open
    /// notice holds (AttentionNotice, a value the tracker never sees), the titles the news kept for a session that
    /// has since ended (NotchNews.title), and the Cowork reader's.
    func dropTitles() {
        sessions.clearTitles()
        attentionNotice = attentionNotice.map { AttentionNotice(session: $0.session.withoutTitles(), event: $0.event, forCursorCard: $0.forCursorCard) }
        peek = peek?.withoutTitle()
        latestNews = latestNews?.withoutTitle()
        closePlanPreviews()
        cursorNamesTried = [:]
        let reader = coworkReader
        Task { await reader.dropTitles() }
    }

    /// Reading off is sessions gone, the way titles off is titles gone: the moment an assistant's page stops
    /// reading its sessions (Preferences.sessionReadingOff), the ones the tracker already holds go with their
    /// waits and requests, rather than lingering until events that will now never arrive. Re-armed like the
    /// titles' tracking; the set alone is read inside it. Cowork's tasks are Claude sessions, so the Claude page's
    /// switch also decides whether the Cowork watch runs (`updateCoworkWatch`): stopping it is what keeps the next
    /// poll from listing again what was just forgotten, and turning the switch back on starts it again.
    private func observeSessionReading() {
        let off = withObservationTracking {
            prefs.sessionReadingOff
        } onChange: { [weak self] in
            Task { @MainActor in self?.observeSessionReading() }
        }
        for tool in ToolID.allCases where off.contains(tool) { forgetSessions(of: tool) }
        updateCoworkWatch()
    }

    /// Takes one assistant's sessions off every surface: the rows, the waits and their notices, the requests (each
    /// parked reply released with nothing, so its terminal asks), a glance or a peek about one of them, and the
    /// keep-awake count. Nothing happens for an assistant the tracker holds nothing of.
    func forgetSessions(of tool: ToolID) {
        if tool == .cursor {
            // What was known of Cursor's chats goes with them, and an event still waiting to be placed is let go
            // of: its hook is answered nothing, as every hook is while the sessions are not read.
            cursorChats = CursorSubagents.Places(limit: cursorChats.limit)
            cursorDescribed = [:]
            for event in cursorUnplaced.values.joined() { event.reply?.answer(nil) }
            cursorUnplaced = [:]
        }
        var tracker = sessions
        let forgotten = tracker.forget(tool)
        guard tracker != sessions else { return }
        sessions = tracker
        for ended in forgotten.requests { endRequest(ended.requestID) }
        withdrawWaiting(forgotten.waiting)
        if let notice = attentionNotice, forgotten.sessions.contains(notice.session.id) { attentionNotice = nil }
        if peek?.tool == tool { endPeek() }
        pruneOpenSessionLists()
        applyAwake()
        armSignalRelease()
        Oracle.shared.emit("session", ["action": "forgotten", "tool": tool.rawValue, "count": forgotten.sessions.count])
    }

    /// Reports the advice strip to the oracle whenever its lines change; the tracking is one-shot, so it re-arms.
    private func observeAdvice() {
        guard Oracle.shared.isActive else { return }
        withObservationTracking {
            let lines = advice.map(\.text)
            if lines != reportedAdvice {
                reportedAdvice = lines
                Oracle.shared.emit("advice", ["titles": lines])
            }
        } onChange: { [weak self] in
            Task { @MainActor in self?.observeAdvice() }
        }
    }

    func setEnabled(_ tool: ToolID, _ enabled: Bool) {
        if enabled {
            prefs.enabledTools.insert(tool)
            statuses[tool] = initialStatus(for: tool, cached: nil)
            // The user just switched the tool on, so the loop's first read is theirs and may ask for the Keychain;
            // the timer reads that follow it never may.
            startLoop(tool, interactive: true)
            for account in meteredAccounts(of: tool) { Task { await refresh(account, force: true, interactive: true) } }
        } else {
            prefs.enabledTools.remove(tool)
            stopLoop(tool)
            statuses[tool] = .off
            cache.remove(tool)
            // The watched resets went with nothing until 0.6.0, so a tool switched off at 90 % still announced its
            // reset from the thirty-second timer, and one switched back on after the reset announced a period that
            // had ended while it was off. The tool's pace notices go with the watch: the reset that would have
            // withdrawn them is no longer announced. The drop lives here rather than in `stopLoop`, which
            // `startLoop` calls on every restart and which must not lose a watch to a wake or a settings change.
            dropWatches { $0.tool == tool }
            for account in accounts where account.tool == tool { forgetReading(of: account) }
        }
    }

    /// The activity check over these transcript roots, looking for Kimi Code's sessions in the share folder its
    /// provider resolved (which also asks launchd's environment for `KIMI_SHARE_DIR`), so the two never disagree.
    private static func activity(claudeRoots: [URL], providers: [ToolID: any UsageProvider]) -> AgentActivity {
        var activity = AgentActivity(claudeRoots: claudeRoots)
        if let kimi = providers[.kimi] as? KimiProvider { activity.kimiRoot = kimi.shareDirectory }
        return activity
    }

    /// The transcript roots changed in Settings: the scanner and the activity check follow, and the cost is rescanned.
    func reloadRoots() {
        let roots = ClaudeCostScanner.defaultRoots(extra: prefs.extraTranscriptRoots)
        costEngine = CostEngine(claude: ClaudeCostScanner(roots: roots))
        activity = Self.activity(claudeRoots: roots, providers: providers)
        lastCostScan = nil
        Task { await refreshCost() }
    }

    /// `interactive` marks a read the user asked for (Refresh, the ring, a card's menu): the one kind that may
    /// raise the Keychain dialog under the "On Refresh only" policy.
    func refreshAll(force: Bool = true, interactive: Bool = false) {
        for tool in visibleTools {
            Task { await refresh(tool, force: force, interactive: interactive) }
        }
        Task {
            // A Refresh is also how a login made since the last look is found.
            if interactive { await findAccounts() }
            for account in meteredAccounts { Task { await refresh(account, force: force, interactive: interactive) } }
        }
        Task { await refreshCost() }
    }

    /// Prices what every tool that can report spend has written down: Claude Code's transcripts, Codex's session
    /// rollouts, and the Cursor usage export the Cursor provider folds into the daily history. Each scanner runs
    /// against its own source, so a tool with nothing to say leaves the others alone. Incremental after the first
    /// pass, so it is cheap to call often. The live Claude reading's resets align the week and the 5-hour block.
    func refreshCost() async {
        let tools = Set(ToolID.allCases.filter { $0.reportsCost && isShown($0) })
        guard prefs.showSpend, !tools.isEmpty else { return }
        if cost == nil { costScanning = true }
        lastCostScan = Date()
        let claude = status(.claude).reading
        let weekly = claude?.windows.first { $0.id == "seven_day" }
        let session = claude?.windows.first { $0.id == "five_hour" }
        let reads = tools.reduce(into: [ToolID: ProviderReadState]()) { reads, tool in
            reads[tool] = ProviderReadState(readAt: status(tool).reading?.fetchedAt, problem: status(tool).problem)
        }
        let summary = await costEngine.scan(tools: tools, reads: reads, weeklyResetsAt: weekly?.resetsAt, weeklyUsed: weekly?.usedFraction,
                                            sessionResetsAt: session?.resetsAt, sessionUsed: session?.usedFraction, meteringSince: meteringSince())
        cost = summary
        cursorExport = CursorExportRead.load(from: defaults)
        copilotCredits = CopilotCreditsRead.load(from: defaults)
        costScanning = false
        evaluateAlerts()
        writeReportIfDue()
    }

    /// Unforced refreshes are throttled so hovering the notch cannot hammer the APIs. While the Claude Code status
    /// line is reporting the same windows, the Claude read takes them from it and the endpoint is left alone, save
    /// for a read the user asked for and the half-hourly one for figures only the endpoint carries (`read`).
    /// `interactive` marks a read the user asked for: it travels to the provider, where it is the one thing that
    /// may let the Keychain dialog appear (KeychainPromptPolicy), and it is the one kind of read that waits its
    /// turn behind a read already in flight rather than being dropped. A timer read that collides with one simply
    /// returns, as before: the figures it wanted are about to arrive anyway.
    func refresh(_ tool: ToolID, force: Bool = false, interactive: Bool = false) async {
        guard let provider = providers[tool], prefs.enabledTools.contains(tool) else { return }
        guard provider.isInstalled() else {
            statuses[tool] = .notInstalled
            return
        }
        if !force, let last = lastFetch[tool], Date().timeIntervalSince(last) < 60 { return }
        if let running = inflight[tool] {
            // A Refresh pressed while the poll was mid-fetch used to hit this guard and return having done
            // nothing, which for Claude Code meant the one read allowed to raise the Keychain dialog after a
            // token refresh had wiped the user's "Always Allow" never happened; the user pressed Refresh and
            // nothing changed. So an interactive read lets the running one finish and then goes itself. The one
            // wait plus the check after it bound this at a single re-run: if some other read has taken the slot in
            // the meantime, the figures are on their way and there is nothing left to add.
            guard interactive else { return }
            await running.value
            // The wait is an await like any other, and the guards above were checked before it. The user may have
            // switched the tool off while this read waited (setEnabled stops the loop but has no handle on a parked
            // press), or some other read may have taken the slot; either way there is nothing left for it to do.
            // Without the enabled check a Refresh pressed during the poll and followed by an untick started a full
            // read for the tool that is now off: for Claude Code that adopted the status line straight into `.ready`,
            // re-wrote the cache entry the untick had just cleared, or raised the Keychain dialog over the user's
            // work for a tool they no longer wanted read (0.5.0).
            guard inflight[tool] == nil, prefs.enabledTools.contains(tool), provider.isInstalled() else { return }
        }
        let read = Task { await self.read(tool, from: provider, interactive: interactive) }
        inflight[tool] = read
        await read.value
    }

    /// One read of the tool, start to finish; `refresh` decides whether it runs. Clearing `inflight` here, inside
    /// the task `refresh` stored, is what lets a read waiting on `running.value` find the slot empty when it wakes.
    private func read(_ tool: ToolID, from provider: any UsageProvider, interactive: Bool) async {
        defer { inflight[tool] = nil }
        // A fresh status line is Claude's first source: its windows are adopted and the endpoint is left alone,
        // unless the user asked for this read or the half-hourly read for the figures only the endpoint carries is
        // due (PollingPolicy.endpointDue). Either of those goes on to the endpoint below, and its answer is laid
        // under the status line's windows rather than over them.
        if tool == .claude, let reading = statuslineReading() {
            let due = endpointDueBesideStatusline()
            guard prefs.pollClaudeEndpoint, interactive || due.map({ $0 <= Date() }) ?? false else {
                adopt(reading)
                return
            }
        }
        // With the endpoint switched off, the status line is the whole Claude source: a fresh one was adopted
        // above, a stale one leaves the last reading standing, and with none at all the card says calmly why.
        if tool == .claude, !prefs.pollClaudeEndpoint {
            if statuses[.claude]?.reading == nil {
                statuses[.claude] = .idle(L("Claude's usage endpoint is not polled; install the status line and run a turn for a reading"))
            }
            return
        }
        lastFetch[tool] = Date()

        let cached = statuses[tool]?.reading
        let outcome: Result<UsageReading, any Error>
        do {
            outcome = .success(try await provider.fetch(interactive: interactive))
        } catch {
            outcome = .failure(error)
        }
        // The user may have switched the tool off while this read was on the wire. setEnabled has already torn
        // the state down (.off, the cache entry removed, the loop stopped), and a reading adopted past this point
        // put every piece back: the cache entry the user had just cleared, a drain-log row for a tool they had
        // disabled, and a reset timer for it. The one check sits above the switch so that a failure cannot
        // overwrite `.off` with `.failed` either; the guard above the fetch checks the same thing, and anything
        // written after an `await` has to check it again.
        guard prefs.enabledTools.contains(tool) else { return }
        // Checked again after the await: the status line may have arrived, or gone stale, while the fetch was out.
        if tool == .claude, let statusline, statusline.standsIn(at: Date()) {
            switch outcome {
            case .success(let reading):
                log.info("Claude usage beside the status line -> \(Probe.describe(reading), privacy: .public)")
                serverTrouble[tool] = nil
                claudeEndpointFailedBesideStatusline = false
                adopt(reading.replacing(windows: statusline.windows, fetchedAt: statusline.receivedAt))
            case .failure(let error):
                // The status line's windows are still good, so a refused or failed read beside them only costs the
                // endpoint's extra figures until the next one: the card is not marked failed, and no backoff is
                // taken on a loop that is not polling the endpoint. `lastFetch` was set above, so the next try is
                // half an hour away rather than at the next status line.
                log.error("Claude usage beside the status line failed: \((error as? ProviderError)?.message ?? error.localizedDescription, privacy: .public)")
                claudeEndpointFailedBesideStatusline = true
                if let fallback = statuslineReading() { adopt(fallback) }
            }
            return
        }
        switch outcome {
        case .success(let reading):
            log.info("\(tool.displayName, privacy: .public) usage -> \(Probe.describe(reading), privacy: .public)")
            serverTrouble[tool] = nil
            adopt(reading)
        case .failure(let error as ProviderError):
            log.error("\(tool.displayName, privacy: .public) failed: \(error.message, privacy: .public)")
            if case .http(let code, _) = error, code >= 500 { serverTrouble[tool] = code } else { serverTrouble[tool] = nil }
            // The status is one mapping shared with the probe (ToolStatus.init(_:cached:)); only the backoff is
            // decided here, because only the store has a loop to back off.
            statuses[tool] = ToolStatus(error, cached: cached)
            backoff[tool] = Self.backoff(after: error, previous: backoff[tool])
        case .failure(let error):
            log.error("\(tool.displayName, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
            if let offline = ProviderError.offline(from: error), case .offline = offline {
                statuses[tool] = .offline(cached: cached)
                backoff[tool] = min(300, max(30, (backoff[tool] ?? 15) * 2))
            } else {
                backoff[tool] = min(600, max(30, (backoff[tool] ?? 15) * 2))
                statuses[tool] = .failed(error.localizedDescription, cached: cached)
            }
        }
    }

    /// How much longer than its cadence a login waits after a read that failed; `previous` is the wait before it.
    static func backoff(after error: ProviderError, previous: TimeInterval?) -> TimeInterval {
        if case .notServed = error {
            // Calm, but not worth the base cadence: the vendor's answer is documented as permanent, and for
            // the Gemini CLI row it costs two loadCodeAssist calls a poll. Hourly keeps an ear open in case
            // Google changes its mind, and Refresh still reads at once.
            return notServedBackoff
        }
        if error.isCalm { return 0 }
        if case .offline = error { return min(300, max(30, (previous ?? 15) * 2)) }
        if case .rateLimited(let retry) = error {
            // Transient: keep the last good numbers on screen, marked as the old numbers they are, and try again
            // later. This branch used to set `.ready(cached)`, which presented them as a live reading everywhere
            // (ToolStatus.rateLimited says where). The wait is clamped like its neighbours' because it is the
            // only one a vendor sets: a `Retry-After: 1800` was honoured verbatim and held the reading for half
            // an hour. The clamp is in rateLimitWait, so the log line above, the footer and the probe all name
            // the wait the app really takes.
            return ProviderError.rateLimitWait(retryAfter: retry)
        }
        if error.needsAttention { return 60 }
        return min(600, max(30, (previous ?? 15) * 2))
    }

    /// A good reading: on screen, cached, logged for the drain, watched for its reset, and checked for alerts.
    private func adopt(_ reading: UsageReading, now: Date = Date()) {
        var reading = reading
        let tool = reading.tool
        if InferredPeriods.tools.contains(tool) {
            let resets = drainSamples.filter { $0.key.tool == tool }.reduce(into: [String: [Date]]()) { $0[$1.key.window] = $1.value.compactMap(\.resetsAt) }
            reading = InferredPeriods.apply(reading, resets: resets, now: now)
        }
        if CodeAssistStaleness.tools.contains(tool) {
            // The run is counted from the figure as read, before the guard strips it, so a pinned meter keeps
            // counting rather than restarting the moment it is first doubted (CodeAssistStaleness).
            let runs = CodeAssistStaleness.runs(after: reading, previous: untouchedRuns[tool] ?? [:], now: now)
            untouchedRuns[tool] = runs
            reading = CodeAssistStaleness.unverified(reading, runs: runs, activeSince: lastActivity[tool])
        }
        if reading.tool == .claude { noteExtraUsage(reading, now: now) }
        // Claude's spend rings read the history the cost scan keeps; with the Cost card off nothing keeps it.
        if reading.tool == .claude, !prefs.showSpend { reading = ClaudeProvider.withoutSpendRings(reading) }
        prefs.settleLegacyRingPicks(with: reading)
        prefs.settleHiddenRingPicks(with: reading)
        statuses[reading.tool] = .ready(reading)
        backoff[reading.tool] = 0
        cache.store(reading)
        lastUpdated = now
        recordDrain(reading, now: now)
        // A window of a day or longer is projected at how far it rose over the last day (RecentPace), read from the
        // log this reading has just been written to, so every ring, note, alert and line below paces it alike.
        let paced = RecentPace.apply(reading, samples: drainSamples, now: now)
        if paced != reading {
            reading = paced
            statuses[reading.tool] = .ready(reading)
        }
        // The notification pipeline sees one instant per period for each window, not the reset as this read
        // reported it (`NotificationScheduler.canonicalReset`). Every notification embeds its window's reset in its
        // identifier, and a Codex snapshot's reset is measured from when the snapshot was written, so it moves by
        // a few seconds on every read. 0.5.0 pinned only the watched reset, and only against itself: the reminder
        // and the reset notice held steady, but the pace notices `evaluateAlerts` planned from the reading as it
        // came carried the moved instant, and `checkResets`, withdrawing by the pinned window's identifiers at the
        // reset, left them standing. The reading on the ring and in the cache stays as the vendor gave it; only
        // what is planned, watched and remembered from it is pinned.
        watch(reading, now: now)
        scheduleResetRefresh(for: reading, now: now)
        evaluateAlerts(now: now)
        writeReportIfDue(now: now)
    }

    private func watch(_ reading: UsageReading, now: Date) {
        for window in NotificationScheduler.pinned(reading, memory: alertMemory, watched: watchedResets).windows {
            let key = AlertMemory.key(reading.tool, window)
            if let watch = WatchedReset.watch(reading.tool, window, now: now) {
                watchedResets[key] = watch
            } else if let existing = watchedResets[key], !ResetPeriod.same(existing.window.resetsAt, window.resetsAt) {
                watchedResets[key] = nil
            }
        }
    }

    /// Extra-usage credits rose since the last reading: remember it, log it with the plan windows beside it, and
    /// keep the rise for the advice strip.
    private func noteExtraUsage(_ reading: UsageReading, now: Date) {
        guard let extra = reading.windows.first(where: { $0.id == "extra_usage" }), let amount = extra.amountUSD else { return }
        let month = String(CostHistory.key(now).prefix(7))
        var memory = extraUsageMemory ?? ExtraUsageMemory(amountUSD: amount, seenAt: now, risenIn: nil)
        if amount > memory.amountUSD + 0.005 {
            let plan = reading.windows.filter { $0.id == "five_hour" || $0.id == "seven_day" }
            let rise = ExtraUsageRise(amountUSD: amount - memory.amountUSD, over: now.timeIntervalSince(memory.seenAt),
                                      planUsed: plan.compactMap(\.usedFraction).max(), firstThisMonth: memory.risenIn != month)
            drainLog?.appendExtraUsage(tool: .claude, amountUSD: amount, previousUSD: memory.amountUSD, planWindows: plan, now: now)
            log.notice("extra usage rose by \(Money.dollars(rise.amountUSD), privacy: .public)")
            extraUsageRise = rise
            extraUsageRiseAt = now
            memory.risenIn = month
        }
        memory.amountUSD = amount
        memory.seenAt = now
        if memory != extraUsageMemory {
            extraUsageMemory = memory
            if let data = try? JSONEncoder().encode(memory) { defaults.set(data, forKey: ExtraUsageMemory.defaultsKey) }
        }
    }

    /// A refresh of the tool a few seconds after its soonest reset, whatever the notification settings, so a ring
    /// at 100 % does not sit there for a poll interval after the limit has lifted.
    private func scheduleResetRefresh(for reading: UsageReading, now: Date) {
        resetTimers[reading.tool]?.cancel()
        guard let soonest = reading.windows.compactMap({ $0.usedFraction != nil ? $0.resetsAt : nil }).filter({ $0 > now }).min() else {
            resetTimers[reading.tool] = nil
            return
        }
        let wait = soonest.timeIntervalSince(now) + Self.resetRefreshDelay
        let tool = reading.tool
        resetTimers[tool] = Task { [weak self] in
            try? await Task.sleep(for: .seconds(wait))
            guard !Task.isCancelled, let self else { return }
            log.info("\(tool.displayName, privacy: .public) reset passed; refreshing")
            Oracle.shared.emit("resetRefresh", ["tool": tool.rawValue])
            await self.refresh(tool, force: true)
        }
    }

    /// The session and weekly windows from a status line that can still stand in (`standsIn`), laid over the cached reading.
    private func statuslineReading(now: Date = Date()) -> UsageReading? {
        guard let statusline, statusline.standsIn(at: now) else { return nil }
        let base = statuses[.claude]?.reading ?? UsageReading(tool: .claude, windows: [], plan: nil, fetchedAt: now, observedAt: nil)
        return base.replacing(windows: statusline.windows, fetchedAt: statusline.receivedAt)
    }

    /// When the endpoint is next read while the status line stands in (PollingPolicy.endpointDue); nil while the
    /// status line is not fresh, while the endpoint is switched off, or while it has nothing to add.
    private func endpointDueBesideStatusline(now: Date = Date()) -> Date? {
        guard prefs.pollClaudeEndpoint, let statusline, statusline.standsIn(at: now) else { return nil }
        return PollingPolicy.endpointDue(besideStatusline: statusline.windows, reading: statuses[.claude]?.reading,
                                         lastEndpointRead: lastFetch[.claude], lastReadFailed: claudeEndpointFailedBesideStatusline, now: now)
    }

    /// `--render-assets` (DemoFixtures): readings, a cost summary and a set of hook sessions in place of provider
    /// reads and of a hook that has actually run. The loops never start, so nothing is fetched, cached or written.
    ///
    /// The sessions go in whole rather than through `hookReceived`, which is the one route a live event takes.
    /// That route refreshes a provider, delivers notifications and arms a release timer, none of which a picture
    /// wants and the first of which would reach the network from a command whose whole promise is that it does
    /// not. `DemoFixtures` builds the tracker by feeding `SessionTracker.apply` the same messages a hook would
    /// send, so the state in the pictures is still the state machine's own answer rather than a hand-set field.
    /// `nothingYet` seeds a tool as set up with nothing to show (`ToolStatus.idle`, keyed by its message), the
    /// state `hideEmptyTools` acts on, which a fixture reading cannot express.
    func seed(readings: [UsageReading], cost: CostSummary, nextUpdate: Date, sessions: SessionTracker = SessionTracker(),
              nothingYet: [ToolID: String] = [:], now: Date = Date()) {
        for reading in readings {
            statuses[reading.tool] = .ready(reading)
            nextRefresh[reading.tool] = nextUpdate
            lastActivity[reading.tool] = now
        }
        for (tool, message) in nothingYet {
            statuses[tool] = .idle(message)
        }
        self.sessions = sessions
        self.cost = cost
        lastUpdated = now
        updateClosedNotch(now: now)
    }

    /// Puts news on the strip with no clock to take it down, for a still of it (`--render-assets`):
    /// a picture is one instant, and `announce` would schedule its own end and ask whether a strip is on screen.
    func seed(news: NotchNews?) {
        peek = news
        latestNews = news
    }

    /// The report file beside the drain log, for the command-line tool and the status line, at most every 30 s.
    private func writeReportIfDue(now: Date = Date()) {
        guard let reportFile, started, lastReportWrite.map({ now.timeIntervalSince($0) >= Self.reportWriteSpacing }) ?? true else { return }
        lastReportWrite = now
        let data = report(now: now).json
        Task.detached(priority: .utility) {
            try? FileManager.default.createDirectory(at: reportFile.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: reportFile, options: .atomic)
        }
    }

    // MARK: - Drain log

    private func loadDrains(now: Date = Date()) {
        guard let drainLog else { return }
        let log = drainLog
        Task.detached(priority: .utility) {
            let samples = log.load(now: now)
            // The 2026-09-14 weekly-cap boundary, once; `appendBoundary` is idempotent, so every launch may ask.
            log.appendBoundary(tool: .claude, window: "seven_day", at: DrainLog.weeklyDenominatorChangedAt, note: "weekly cap changed")
            let boundaries = log.loadBoundaries()
            await MainActor.run { [weak self] in
                guard let self else { return }
                // The loops start the moment this task is spawned, and a reading can be adopted before the file
                // comes back, so what the store holds by now is not empty: fold the file into it rather than over it.
                drainSamples = DrainLog.merged(samples, with: drainSamples)
                drainBoundaries = boundaries
                recomputeDrains(now: now)
            }
        }
    }

    /// The newest Claude boundary on file, the floor under the metering median (ClaudeCostScanner.metering).
    func meteringSince(now: Date = Date()) -> Date? {
        DrainLog.latestBoundary(drainBoundaries, tool: .claude, now: now)
    }

    /// The Claude sessions' prompt-cache figures over today, for the Cost card and the report; nil while no session
    /// has reported a status line with `prompt_cache`, or while Claude is not shown.
    var promptCacheToday: PromptCacheSummary? {
        promptCache(since: Calendar.current.startOfDay(for: Date()))
    }

    func promptCache(since: Date) -> PromptCacheSummary? {
        guard isShown(.claude) else { return nil }
        return PromptCache.summary(sessions: sessions.all, since: since)
    }

    /// Internal rather than private so `DrainLogRules` can pin the statement order below, which is the whole bug.
    func recordDrain(_ reading: UsageReading, now: Date) {
        // The log skips a window whose figure has not moved since its last row, so it must be handed the samples as
        // they stood *before* this reading. Handing it the mutated dictionary made every window its own predecessor
        // — nothing ever moved, nothing was ever written, and the file was never created.
        let previous = drainSamples
        // The same skip applies in memory, so this dictionary stays a mirror of what `load` returns after a relaunch
        // rather than growing on every poll, and rows past the seven-day keep window leave from the front the way
        // they leave the file. Nothing downstream looks back further: the drain spans an hour, the sparkline a day,
        // the run-out estimate a week. Without the trim a month's uptime meant a third of a million samples that
        // `recomputeDrains` filtered afresh several times a minute.
        let cutoff = now.addingTimeInterval(-DrainLog.keepFor)
        for window in reading.windows {
            guard let used = window.usedFraction else { continue }
            let key = DrainLog.Key(tool: reading.tool, window: window.id)
            var samples = drainSamples[key] ?? []
            if DrainLog.moved(samples.last, used: used, resetsAt: window.resetsAt, now: now) {
                samples.append(DrainSample(t: now, used: used, resetsAt: window.resetsAt))
            }
            samples.removeFirst(samples.prefix { $0.t < cutoff }.count)
            drainSamples[key] = samples
        }
        drainLog?.append(reading, previous: previous, now: now)
        recomputeDrains(now: now)
    }

    private func recomputeDrains(now: Date) {
        var drains: [DrainLog.Key: Drain] = [:]
        var series: [DrainLog.Key: [Double?]] = [:]
        var runOuts: [DrainLog.Key: RunOutInterval] = [:]
        let accountWindows = accountReadings.reduce(into: [DrainLog.Key: LimitWindow]()) { found, reading in
            for window in reading.windows { found[DrainLog.Key(tool: reading.tool, window: window.id)] = window }
        }
        for (key, samples) in drainSamples {
            if let drain = DrainLog.drain(samples, now: now) { drains[key] = drain }
            series[key] = DrainLog.hourly(samples, now: now)
            if let window = accountWindows[key] ?? statuses[key.tool]?.reading?.windows.first(where: { $0.id == key.window }), !window.isComparison,
               let used = window.usedFraction, let resetsAt = window.resetsAt,
               let interval = RunOutInterval.estimate(samples: samples, usedFraction: used, resetsAt: resetsAt, now: now, period: window.periodDuration,
                                                      peak: prefs.peakHours(for: key.tool)) {
                runOuts[key] = interval
            }
        }
        self.drains = drains
        drainSeries = series
        self.runOuts = runOuts
    }

    func drain(for tool: ToolID, window: LimitWindow) -> Drain? {
        drains[DrainLog.Key(tool: tool, window: window.id)]
    }

    func drainSeries(for tool: ToolID, window: LimitWindow) -> [Double?]? {
        drainSeries[DrainLog.Key(tool: tool, window: window.id)]
    }

    func runOut(for tool: ToolID, window: LimitWindow) -> RunOutInterval? {
        runOuts[DrainLog.Key(tool: tool, window: window.id)]
    }

    // MARK: - Pace alerts

    private var alertOptions: NotificationScheduler.Options {
        NotificationScheduler.Options(onTrack: prefs.notifyOnTrack, behind: prefs.notifyBehind, runningOut: prefs.notifyRunningOut,
                                      reset: prefs.notifyOnReset, reminderLead: prefs.resetReminder.lead)
    }

    /// Only new readings can make a pace worse, so this runs after each one; nothing is remembered while the
    /// setting is off, so switching it on reports whatever is behind at that moment. An assistant whose own page
    /// has its limit notices off (Preferences.limitNoticesOff) is left out the same way, before anything is
    /// planned, so it too reports whatever is behind when it is switched back on. The budget rides along as a
    /// window of its own, spread across every assistant, so no one page's switch holds it back; advice lines
    /// worth a banner go out here too, under the same page switch as the readings: Claude's extra-usage,
    /// cache-tier and metering notices are its limit notices as much as its pace ones, and a line about no one
    /// assistant (the burn across every card) belongs to no page and stays.
    private func evaluateAlerts(now: Date = Date()) {
        guard prefs.notificationsEnabled else { return }
        var readings = (readyReadings + readyAccounts.map(\.tagged)).filter { prefs.notifiesLimits(of: $0.tool) }
            .map { NotificationScheduler.pinned($0, memory: alertMemory, watched: watchedResets) }
        if let budget = NotificationScheduler.budgetReading(cost: prefs.showSpend ? cost : nil, monthlyUSD: prefs.monthlyBudgetUSD, weeklyUSD: prefs.weeklyBudgetUSD, now: now) {
            readings.append(budget)
        }
        let plan = NotificationScheduler.plan(memory: alertMemory, readings: readings, now: now, options: alertOptions, rates: drainRates, runOuts: runOutsByKey)
        remember(plan.memory)
        send(plan.alerts)
        let heard = advice.filter { $0.tool.map(prefs.notifiesLimits(of:)) ?? true }
        let lines = NotificationScheduler.planAdvice(memory: alertMemory, advice: heard, now: now) { line in
            if line.id.hasPrefix("extra/") { return prefs.notifyExtraUsage ? (line.id == "extra/room" ? 3600 : 30 * 86400) : nil }
            if line.id == "cache-ttl" { return prefs.notifyCacheShift ? 86400 : nil }
            if line.id == "metering" { return prefs.notifyCacheShift ? 86400 : nil }
            if line.id == "prompt-cache" { return prefs.notifyPromptCache ? 86400 : nil }
            return nil
        }
        remember(lines.memory)
        if !lines.advice.isEmpty {
            for line in lines.advice { Oracle.shared.emit("notification", ["action": "scheduled", "title": line.text, "stage": "advice"]) }
            deliverAdvice(lines.advice)
        }
    }

    /// The timer's half: resets and reminders for windows that were nearly gone when last seen; the pace notices
    /// of a window that has reset are withdrawn. Only the tools on screen are checked: a watch belonging to a tool
    /// that is off or no longer installed is dropped here rather than kept, because a watch kept through an
    /// absence would announce, the moment the tool came back, a reset that passed while nobody was metering it.
    /// The next reading re-watches whatever is still worth watching. Internal, not private, so a test can drive
    /// the clock past a reset without the thirty-second timer.
    ///
    /// A watch whose assistant has its limit notices off on its own page is held back from the plan and kept as
    /// it is, not dropped: the tool is still on screen and still read, so the watch is still true, and the page's
    /// switch turned back on before the reset should find it there. Once its reset has passed it goes the way a
    /// heard watch goes at its reset, taking its period's pace notices down, but unannounced: switching the page
    /// back on later must not announce a reset that passed while it was off.
    func checkResets(now: Date = Date()) {
        guard prefs.notificationsEnabled else { return }
        dropWatches { !isShown($0.tool) || (!prefs.notifiesLimits(of: $0.tool) && ($0.window.resetsAt.map { $0 <= now } ?? true)) }
        guard !watchedResets.isEmpty else { return }
        let held = watchedResets.filter { !prefs.notifiesLimits(of: $0.value.tool) }
        let heard = watchedResets.values.filter { prefs.notifiesLimits(of: $0.tool) }
        let plan = NotificationScheduler.planResets(memory: alertMemory, watched: Array(heard), now: now, options: alertOptions)
        watchedResets = plan.watched.reduce(into: held) { $0[AlertMemory.key($1.tool, $1.window)] = $1 }
        remember(plan.memory)
        send(plan.alerts)
        let passed = plan.alerts.filter { $0.stage == .reset }
        if !passed.isEmpty {
            removeNotifications(passed.flatMap { PaceAlert.identifiers(tool: $0.tool, window: $0.window) })
        }
    }

    /// Drops every watch that `dropped` selects and takes its period's pace notices down with it. A watch is the
    /// only thing that withdraws a window's notices (`checkResets`, once the reset has passed), so a watch dropped
    /// early, for a tool switched off or no longer installed, would otherwise leave a "running out" or "limit hit"
    /// banner in Notification Center for good: the tool's next period builds identifiers from its own reset and
    /// never matches the old ones. Until 0.6.0 the withdrawal rode on the reset announcement that a dropped watch
    /// wrongly kept making; now it happens at the drop, whether or not resets are announced at all.
    private func dropWatches(where dropped: (WatchedReset) -> Bool) {
        let gone = watchedResets.values.filter(dropped)
        guard !gone.isEmpty else { return }
        watchedResets = watchedResets.filter { !dropped($0.value) }
        removeNotifications(gone.flatMap { PaceAlert.identifiers(tool: $0.tool, window: $0.window) })
    }

    /// Takes down the "is waiting" notices of sessions that have stopped waiting, however they stopped: answered,
    /// ended, timed out or gone stale.
    private func withdrawWaiting(_ ids: [String]) {
        guard !ids.isEmpty else { return }
        removeNotifications(ids.map { Notifier.identifier(session: $0, kind: "waiting") })
    }

    /// Takes down the trouble notices whose state has passed (Notifier's contract: a notice is withdrawn once what
    /// it announced is over): "may be stuck" for the sessions whose run of failures ended, however it ended, and
    /// "is compacting" for the ones whose compaction did. Each caller hands in the sessions that were in the state
    /// before its change and are not after it, so nothing is withdrawn that was not announced. The turn's first
    /// auto-mode refusal has no notice to withdraw: a refusal is a thing that happened, not a state that passes.
    private func withdrawTrouble(stuck: Set<String>, compacting: Set<String>) {
        let identifiers = stuck.sorted().map { Notifier.identifier(session: $0, kind: SessionTrouble.stuck(failures: 0).name) }
            + compacting.sorted().map { Notifier.identifier(session: $0, kind: SessionTrouble.compacting(context: nil).name) }
        guard !identifiers.isEmpty else { return }
        removeNotifications(identifiers)
    }

    /// The trouble notices standing for `ids` at `now`, for a removal that takes the sessions off the card
    /// (`dismissSession`, `dismissIdleSessions`): a session the reader has removed is not one to keep a banner for.
    private func withdrawTrouble(of ids: [String], now: Date) {
        let removed = ids.compactMap { sessions.sessions[$0] }
        withdrawTrouble(stuck: Set(removed.filter { $0.mayBeStuck(now: now) }.map(\.id)),
                        compacting: Set(removed.filter { $0.compacting != nil }.map(\.id)))
    }

    private func remember(_ memory: AlertMemory) {
        if memory != alertMemory {
            alertMemory = memory
            alertMemory.save(to: defaults)
        }
    }

    private func send(_ alerts: [PaceAlert]) {
        guard !alerts.isEmpty else { return }
        for alert in alerts {
            log.info("pace alert \(alert.identifier, privacy: .public)")
            Oracle.shared.emit("notification", ["action": "scheduled", "title": Advisor.alertTitle(alert), "stage": alert.stage.rawValue])
        }
        deliverAlerts(alerts)
    }

    // MARK: - Scheduling

    func pollingInputs(for tool: ToolID, base: TimeInterval? = nil, now: Date = Date()) -> PollingInputs {
        let main = status(tool).reading.flatMap(Advisor.mainWindow(of:))
        return PollingInputs(
            baseInterval: base ?? providers[tool]?.refreshInterval ?? 60,
            screenLocked: screenLocked,
            asleep: asleep,
            screensAsleep: screensAsleep,
            onBattery: onBattery,
            lowPowerMode: lowPowerMode,
            minutesSinceLastAgentActivity: simulatedIdle.map { $0 / 60 } ?? lastActivity[tool].map { now.timeIntervalSince($0) / 60 },
            hookNudge: simulatedIdle == nil && (lastHook[tool].map { now.timeIntervalSince($0) < PollingPolicy.idleAfter } ?? false),
            secondsSinceStatusline: tool == .claude && base == nil ? statusline.flatMap { $0.standsIn(at: now) ? now.timeIntervalSince($0.receivedAt) : nil } : nil,
            sessionInactive: sessionInactive,
            exhaustedUntil: main.flatMap { ($0.usedFraction ?? 0) >= 1 ? $0.resetsAt : nil },
            now: now
        )
    }

    /// One line for `--smoke`: the environment and each tool's cadence.
    func scheduleDescription() -> String {
        var parts = ["battery=\(onBattery)", "lowPower=\(lowPowerMode)", "locked=\(screenLocked)", "asleep=\(asleep)", "screensAsleep=\(screensAsleep)", "sessionInactive=\(sessionInactive)"]
        for tool in visibleTools {
            let seen = lastActivity[tool].map { RelativeTime.ago($0) } ?? "never"
            let cadence: String = switch PollingPolicy.decide(pollingInputs(for: tool)) {
            case .paused(let reason): reason.footerText.lowercased()
            case .after(let seconds): "every \(ResetText.duration(seconds))"
            }
            parts.append("\(tool.displayName.lowercased()) active \(seen) → \(cadence)")
        }
        return parts.joined(separator: "; ")
    }

    /// `interactive` marks the loop's first read as one the user asked for (the Assistants toggle); the reads the
    /// timer takes after it are never interactive.
    private func startLoop(_ tool: ToolID, interactive: Bool = false) {
        stopLoop(tool)
        loops[tool] = Task { [weak self] in
            var interactive = interactive
            while !Task.isCancelled {
                guard let self else { return }
                await self.refresh(tool, force: true, interactive: interactive)
                interactive = false
                await self.waitUntilDue(tool)
            }
        }
    }

    private func stopLoop(_ tool: ToolID) {
        loops[tool]?.cancel()
        loops[tool] = nil
        sleepers[tool]?.cancel()
        resetTimers[tool]?.cancel()
        resetTimers[tool] = nil
        nextRefresh[tool] = nil
    }

    /// Sleeps until the policy says the tool's next read is due, waking early whenever the inputs change.
    private func waitUntilDue(_ tool: ToolID) async {
        while !Task.isCancelled {
            switch PollingPolicy.decide(pollingInputs(for: tool)) {
            case .paused(.statusline):
                // The status line is feeding the windows; check again when its report would go stale, or sooner
                // when the endpoint's half-hourly read for the figures only it carries falls due first.
                let stale = (statusline?.receivedAt ?? Date()).addingTimeInterval(PollingPolicy.statuslineFreshFor)
                let wake = min(stale, (tool == .claude ? endpointDueBesideStatusline() : nil) ?? stale)
                nextRefresh[tool] = wake
                if await sleep(tool, for: max(1, wake.timeIntervalSinceNow)) { return }
            case .paused:
                nextRefresh[tool] = nil
                await sleep(tool, for: nil)
            case .after(let interval):
                let due = (lastFetch[tool] ?? Date()).addingTimeInterval(interval + (backoff[tool] ?? 0))
                nextRefresh[tool] = due
                let remaining = due.timeIntervalSinceNow
                if remaining <= 0 { return }
                if await sleep(tool, for: remaining) { return }
            }
        }
    }

    /// True when the whole interval passed, false when `reschedule` cut it short. nil sleeps until rescheduled.
    @discardableResult
    private func sleep(_ tool: ToolID, for seconds: TimeInterval?) async -> Bool {
        let sleeper = Task<Void, Error> {
            if let seconds {
                try await Task.sleep(for: .seconds(seconds))
            } else {
                while true { try await Task.sleep(for: .seconds(3600)) }
            }
        }
        sleepers[tool] = sleeper
        defer { if sleepers[tool] == sleeper { sleepers[tool] = nil } }
        do {
            try await sleeper.value
            return true
        } catch {
            return false
        }
    }

    private func reschedule() {
        for sleeper in sleepers.values { sleeper.cancel() }
    }

    private func restartLoops() {
        for tool in ToolID.allCases where isShown(tool) {
            startLoop(tool)
        }
        for account in meteredAccounts { Task { await refresh(account, force: true) } }
    }

    // MARK: - Environment

    /// Once a minute: power source, each tool's newest file, and the cost scan when its own cadence says so.
    private func startTick() {
        tick?.cancel()
        tick = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.sampleEnvironment()
                await self.refreshCostIfDue()
                try? await Task.sleep(for: .seconds(60))
            }
        }
    }

    /// Every thirty seconds: resets and reminders, which depend on the clock rather than on a reading.
    private func startResetTimer() {
        resetTimer?.cancel()
        resetTimer = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(Self.resetCheckInterval))
                guard !Task.isCancelled, let self else { return }
                self.sweepSessions()
                self.checkResets()
                await self.pollAccounts()
            }
        }
    }

    /// The clock's pass over the sessions: waits past ten minutes, finished marks past ninety seconds and sessions
    /// silent for four hours are retired (SessionTracker.expire), and the notices of any wait that ended this way
    /// are withdrawn. The tracker is copied out, expired, and written back only when the copy differs. `sessions`
    /// is a stored property of an `@Observable` class, and a `mutating` call straight on it goes through the
    /// generated accessor, which publishes to every observer whether or not the call changed a thing; an equality
    /// check after the fact is too late, the notification has already gone out. Until 0.5.0 the thirty-second
    /// sweep did exactly that, so with no assistant running and nothing to expire, every presenter on every screen
    /// re-measured the whole expanded card, reframed its window and rebuilt the menu bar item twice a minute for
    /// the life of the process, to arrive at the frame it already had. Both clocks that retire sessions, the sweep
    /// and `armSignalRelease`, come through here so neither can drift back to the in-place call. The awake
    /// assertion is re-applied on a change because a session dropped for silence may have been the last one working.
    /// Closes the Sessions card's lists of every session no longer on it: ended, removed, set aside or aged out.
    /// A session that comes back starts with its lists closed, and the set does not grow for the life of the
    /// process. Written only on a change, since every write re-sizes the panels (NotchController).
    func pruneOpenSessionLists() {
        guard !openSessionLists.isEmpty else { return }
        let live = Set(sessions.all.map(\.id))
        let kept = openSessionLists.filter { key in
            guard let slash = key.range(of: "/", options: .backwards) else { return false }
            return live.contains(String(key[..<slash.lowerBound]))
        }
        if kept != openSessionLists { openSessionLists = kept }
        // A plan shown on a row goes with the row, words and all.
        if planPreviews.keys.contains(where: { !live.contains($0) }) { planPreviews = planPreviews.filter { live.contains($0.key) } }
    }

    /// The Sessions card's Remove (SessionTracker.dismiss): the row goes until the session sends another event.
    func dismissSession(_ id: String, now: Date = Date()) {
        var tracker = sessions
        let result = tracker.dismiss(id)
        guard result.removed else { return }
        // Read before the tracker is replaced: the notices to take down are the ones the session stood in.
        withdrawTrouble(of: [id], now: now)
        sessions = tracker
        pruneOpenSessionLists()
        if attentionNotice?.session.id == id { attentionNotice = nil }
        if result.wasWaiting { withdrawWaiting([id]) }
        applyAwake()
        updateClosedNotch()
        Oracle.shared.emit("session", ["action": "dismissed", "session": id])
    }

    /// *Remove all idle sessions* from the card's menu.
    func dismissIdleSessions(now: Date = Date()) {
        var tracker = sessions
        let removed = tracker.dismissIdle()
        guard !removed.isEmpty else { return }
        withdrawTrouble(of: removed, now: now)
        sessions = tracker
        pruneOpenSessionLists()
        if let notice = attentionNotice, removed.contains(notice.session.id) { attentionNotice = nil }
        applyAwake()
        updateClosedNotch()
        Oracle.shared.emit("session", ["action": "dismissedIdle", "count": removed.count])
    }

    /// Whether Cursor's waits are seen as its own cards, which makes the quiet-turn guess unnecessary
    /// (SessionTracker.cursorCardsWatched).
    private var cursorCardsWatched: Bool { prefs.cursorControl && cursorUI.trusted }

    func sweepSessions(now: Date = Date()) {
        var expired = sessions
        expired.quietAfter = TimeInterval(prefs.quietNudgeSeconds)
        expired.cursorCardsWatched = cursorCardsWatched
        let stuckBefore = sessions.stuck(now: now)
        let compactingBefore = sessions.compacting()
        let stopped = expired.expire(now: now)
        let nudged = expired.quietNudges(now: now)
        if expired != sessions {
            sessions = expired
            pruneOpenSessionLists()
            applyAwake()
        }
        updateClosedNotch(now: now)
        withdrawWaiting(stopped)
        // A run of failures whose last one is now `SessionTracker.stuckFor` old says "may be stuck" no longer, a
        // compaction that never reported its end is retired after ten minutes, and neither outlives a session that
        // went: the clock ends them here.
        withdrawTrouble(stuck: stuckBefore.subtracting(sessions.stuck(now: now)), compacting: compactingBefore.subtracting(sessions.compacting()))
        // A quiet Cursor turn (SessionTracker.quietNudges) is reported as a wait that may be one, through the same
        // notice, rules and attention setting as a wait a hook announced. As a blocking one: what it stands for is
        // an approval the turn has stopped for, and a non-blocking wait is held back while an editor is in front,
        // which for Cursor is exactly when it asks (the ten-minute ceiling on blocking banners still applies).
        for session in nudged {
            Oracle.shared.emit("session", ["action": "nudged", "session": session.id, "muted": prefs.mutesNudges(for: session),
                                           "quietFalseAlarms": session.quietFalseAlarms])
        }
        if prefs.notifyWaiting {
            for session in nudged where prefs.notifiesSessions(of: session.tool) && !prefs.mutesNudges(for: session) {
                deliverSessionEvent(.waiting(blocking: true, kind: .permission), session)
            }
        }
    }

    // MARK: - Sessions found without the hook

    /// Starts or stops the scan as *Find sessions without the hook* says, taking the rows it found off the list
    /// when it is turned off. The tracking is one-shot, so it re-arms; only the preference is read inside it.
    private func observeDetection() {
        let on = withObservationTracking {
            prefs.detectSessions
        } onChange: { [weak self] in
            Task { @MainActor in self?.observeDetection() }
        }
        if on { startDetection() } else { stopDetection() }
    }

    /// The scan's loop (SessionDetector), off the main thread for the scan itself and back on it for the tracker.
    /// It waits out whatever `detectionInterval` says, and while that is nil (nobody can see the screen) it only
    /// looks again at the discovery pace, scanning nothing.
    private func startDetection() {
        guard detectionLoop == nil else { return }
        detectionLoop = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                guard self.detectionInterval() != nil else {
                    try? await Task.sleep(for: .seconds(SessionDetection.discoveryInterval))
                    continue
                }
                let scan = await self.detector.scan(titles: self.prefs.sessionTitles && !self.hidesFigures)
                guard !Task.isCancelled else { return }
                self.detectionReceived(scan.sessions, running: scan.running)
                try? await Task.sleep(for: .seconds(self.detectionInterval() ?? SessionDetection.discoveryInterval))
            }
        }
    }

    private func stopDetection() {
        detectionLoop?.cancel()
        detectionLoop = nil
        detectionReceived([], running: false)
    }

    /// Seconds to the next scan (SessionDetection.interval): three while an assistant runs and fifteen while none
    /// does, doubled on battery or in Low Power Mode, and nil while the Mac or its displays sleep, the screen is
    /// locked or another user's session is in front.
    func detectionInterval() -> TimeInterval? {
        SessionDetection.interval(running: detectionRunning, paused: asleep || screenLocked || screensAsleep || sessionInactive,
                                  onBattery: onBattery, lowPower: lowPowerMode)
    }

    /// One scan's rows into the tracker (SessionTracker.detected), written back only when they changed something,
    /// as the sweep is (`sweepSessions`): a scan every three seconds that republished an unchanged tracker would
    /// lay out every panel as often. An assistant whose page has *Read its sessions* off is left out of the scan's
    /// rows before the tracker sees them, the way its hook events are (`hookReceived`): otherwise the next scan
    /// would put back, as a detected row, the sessions that switching it off had just taken away, and the tracker's
    /// own pass takes any such row already listed off with the ones the scan no longer finds. The oracle hears
    /// what changed and never a title or a path.
    func detectionReceived(_ found: [DetectedSession], running: Bool = true, now: Date = Date()) {
        detectionRunning = running
        let found = found.filter { prefs.readsSessions(of: $0.tool) }
        var tracker = sessions
        let change = tracker.detected(found, now: now)
        if tracker != sessions {
            sessions = tracker
            pruneOpenSessionLists()
        }
        if !change.isEmpty {
            Oracle.shared.emit("detection", Self.detectionFields(added: change.added, removed: change.removed, working: change.working))
        }
    }

    /// The oracle's `detection` line: the rows a scan added and took off, the detected rows working, and the ones a
    /// hook's event took over (`adopted`); ids only.
    nonisolated static func detectionFields(added: [String] = [], removed: [String] = [], working: [String], adopted: [String] = []) -> [String: Any] {
        ["added": added, "removed": removed, "working": working, "adopted": adopted]
    }

    private func sampleEnvironment() async {
        let activity = self.activity
        var sampled = await Task.detached(priority: .utility) { activity.sample() }.value
        for (tool, at) in lastHook where sampled[tool].map({ at > $0 }) ?? true { sampled[tool] = at }
        let battery = PowerSource.onBattery()
        let lowPower = PowerSource.lowPowerMode()
        let before = visibleTools.map { PollingPolicy.decide(pollingInputs(for: $0)) }
        if sampled != lastActivity { lastActivity = sampled }
        setOnBattery(battery)
        if lowPower != lowPowerMode { lowPowerMode = lowPower }
        let after = visibleTools.map { PollingPolicy.decide(pollingInputs(for: $0)) }
        if before != after { reschedule() }
    }

    private func refreshCostIfDue(now: Date = Date()) async {
        guard case .after(let interval) = PollingPolicy.decide(pollingInputs(for: .claude, base: Self.costInterval, now: now)) else { return }
        if let lastCostScan, now.timeIntervalSince(lastCostScan) < interval { return }
        await refreshCost()
    }

    private func observeEnvironment() {
        let workspace = NSWorkspace.shared.notificationCenter
        let distributed = DistributedNotificationCenter.default()
        observers.append(workspace.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.setAsleep(true) }
        })
        observers.append(workspace.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.setAsleep(false) }
        })
        observers.append(workspace.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.setScreensAsleep(true) }
        })
        observers.append(workspace.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.setScreensAsleep(false) }
        })
        observers.append(workspace.addObserver(forName: NSWorkspace.sessionDidResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.setSessionInactive(true) }
        })
        observers.append(workspace.addObserver(forName: NSWorkspace.sessionDidBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.setSessionInactive(false) }
        })
        observers.append(distributed.addObserver(forName: Notification.Name("com.apple.screenIsLocked"), object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.setScreenLocked(true) }
        })
        observers.append(distributed.addObserver(forName: Notification.Name("com.apple.screenIsUnlocked"), object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.setScreenLocked(false) }
        })
        observers.append(NotificationCenter.default.addObserver(forName: .NSProcessInfoPowerStateDidChange, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.setLowPowerMode(PowerSource.lowPowerMode()) }
        })
        // The power-state notification above is Low Power Mode, not the charger: nothing here heard the Mac
        // move to battery until 0.5.0, so `onBattery` was the minute tick's alone, and the tick is parked while
        // the display sleeps or the screen is locked. That is where an unattended run spends its time, so the
        // charger came out and the awake assertion kept holding on the last snapshot it had. IOKit tells us
        // directly, tick or no tick.
        powerSourceWatch = PowerSource.observeTransitions { [weak self] in
            Task { @MainActor in self?.setOnBattery(PowerSource.onBattery()) }
        }
        listenForHooks()
    }

    /// The hook and status-line commands reach the store over a socket only this app's own signature may write to
    /// (HookSocket.swift). Until 0.6.0 they were two distributed notifications, which any process of the same
    /// user could read as they went by and post in an assistant's name. The listener is the app's alone: a
    /// `--smoke` or `--probe` run beside the installed copy goes through this same `start`, and binding here would
    /// unlink the running app's socket and leave its hooks talking to a process about to exit, so a sidecar never
    /// listens. Delivery is on a background queue and hops to the main actor, as the observers did.
    private func listenForHooks(arguments: [String] = CommandLine.arguments) {
        guard hookSocket == nil, !SingleInstance.isSidecar(arguments: arguments) else { return }
        let listener = HookSocket.Listener { [weak self] message, reply in
            Task { @MainActor in
                guard let self else {
                    reply.answer(nil)
                    return
                }
                switch message {
                case .hook(let hook): self.hookReceived(hook, reply: reply)
                case .statusline(let line):
                    reply.answer(nil)
                    self.statuslineReceived(line)
                }
            }
        }
        listener.start()
        hookSocket = listener
    }

    /// Removes the socket at quit, so a hook that fires afterwards finds nothing rather than a file that refuses it.
    func stopListeningForHooks() {
        hookSocket?.stop()
        hookSocket = nil
    }

    private func setAsleep(_ value: Bool) {
        guard asleep != value else { return }
        asleep = value
        environmentChanged(delayed: !value)
    }

    private func setScreensAsleep(_ value: Bool) {
        guard screensAsleep != value else { return }
        screensAsleep = value
        environmentChanged(delayed: !value)
    }

    private func setScreenLocked(_ value: Bool) {
        guard screenLocked != value else { return }
        screenLocked = value
        environmentChanged()
    }

    /// Fast user switching: the session behind another user's reads at the ceiling rather than pausing, because
    /// its agents keep running and its limits are the account's rather than the Mac's. The app may also have been
    /// launched straight into an inactive session, which sends no notification at all; `start()` seeds the flag
    /// from the window server for that, and `--smoke` sets it here directly, which it cannot otherwise simulate.
    func setSessionInactive(_ value: Bool) {
        guard sessionInactive != value else { return }
        sessionInactive = value
        Oracle.shared.emit("session", ["inactive": value])
        environmentChanged(delayed: !value)
    }

    var isSessionInactive: Bool { sessionInactive }

    private func setLowPowerMode(_ value: Bool) {
        guard lowPowerMode != value else { return }
        lowPowerMode = value
        reschedule()
    }

    /// The one writer for `onBattery` after `start()`, fed by IOKit's transition callback and backstopped by the
    /// minute tick. The awake assertion is re-decided here because the power source is one of its two inputs and
    /// nothing else asks again when it moves; the loops are rescheduled because the cadence multiplier reads it
    /// too. Internal rather than private so a test can move the power source, which the hardware will not do on
    /// cue.
    func setOnBattery(_ value: Bool) {
        guard onBattery != value else { return }
        onBattery = value
        applyAwake()
        reschedule()
    }

    /// Pausing parks every loop and the minute tick; resuming reads everything at once, a few seconds after a wake
    /// so the network has come back first.
    private func environmentChanged(delayed: Bool = false) {
        if case .paused(let reason) = PollingPolicy.decide(pollingInputs(for: .claude, base: 1)) {
            pauseReason = reason
            tick?.cancel()
            reschedule()
        } else {
            pauseReason = nil
            if delayed {
                Task { [weak self] in
                    try? await Task.sleep(for: .seconds(4))
                    self?.restartLoops()
                    self?.startTick()
                }
            } else {
                restartLoops()
                startTick()
            }
        }
    }

    // MARK: - Signals

    /// A waiting or finished colour must leave the rings when it stops being true, whether or not another hook
    /// event ever arrives. The state is already a pure function of the clock, so this timer is not what makes the
    /// answer right; it is what makes the screen ask again at the moment the answer changes, since `Date()` is not
    /// something the observation machinery can watch. Neither existing clock is fine enough — the environment tick
    /// is a minute and the reset sweep thirty seconds — and a ring holding a ninety-second state for two minutes
    /// would be telling the reader something that stopped being true while they were looking at it. One task for
    /// the whole app, armed for the earliest state still running and re-armed after it fires so several retire in
    /// turn; nothing is armed when nothing is on. The handle is dropped before the re-arm so the task cannot
    /// cancel itself on the way out.
    private func armSignalRelease(now: Date = Date()) {
        signalRelease?.cancel()
        let quietAfter = TimeInterval(prefs.quietNudgeSeconds)
        if sessions.quietAfter != quietAfter { sessions.quietAfter = quietAfter }
        if sessions.cursorCardsWatched != cursorCardsWatched { sessions.cursorCardsWatched = cursorCardsWatched }
        guard let due = sessions.nextRelease(now: now) else { return }
        let interval = max(0.25, due.timeIntervalSince(now))
        signalRelease = Task { [weak self] in
            try? await Task.sleep(for: .seconds(interval))
            guard !Task.isCancelled, let self else { return }
            signalRelease = nil
            // One reading of the clock for the sweep and for the look ahead. Each taking its own, a state that fell
            // due between the two was not yet due for the sweep and already past for `nextRelease`, which names only
            // what is still to come: nothing retired it until the thirty-second sweep (a second quiet Cursor turn
            // due a millisecond after the first, in CI on 2026-10-05).
            let now = Date()
            sweepSessions(now: now)
            armSignalRelease(now: now)
        }
    }

    // MARK: - Keep awake

    /// The rule in AwakeKeeper.swift over the working sessions and the power source; the app holds the assertion.
    func applyAwake() {
        let hold = AwakeRule.shouldHold(working: sessions.hookWorking.count, enabled: prefs.keepAwake, onBattery: onBattery, allowOnBattery: prefs.keepAwakeOnBattery)
        guard hold != keepingAwake else { return }
        keepingAwake = hold
        awakeChanged(hold)
    }

    // MARK: - Claude Cowork

    /// Follows Claude Cowork's tasks (CoworkSessions). The Claude app's launch and quit are watched, so the reader
    /// runs only while the app is running and *Show Claude Cowork tasks* is on; the setting is watched too, so
    /// switching it off takes every Cowork row away at once rather than at the next read.
    private func startCoworkWatch() {
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                guard app?.bundleIdentifier == CoworkSessions.bundleID else { return }
                Task { @MainActor in self?.claudeAppChanged() }
            })
        }
        claudeAppChanged()
        observeCoworkSetting()
    }

    /// Reads whether the Claude app is running (this login's own apps only, so another account's copy of it is
    /// never taken for this one's) and starts or stops the watch to match.
    private func claudeAppChanged() {
        claudeAppRunning = NSRunningApplication.runningApplications(withBundleIdentifier: CoworkSessions.bundleID).contains { !$0.isTerminated }
        updateCoworkWatch()
    }

    /// The tracking is one-shot, so it re-arms, as `observeSessionTitles` does.
    private func observeCoworkSetting() {
        withObservationTracking {
            _ = prefs.coworkSessions
        } onChange: { [weak self] in
            Task { @MainActor in
                self?.updateCoworkWatch()
                self?.observeCoworkSetting()
            }
        }
    }

    /// Runs the watch while the setting is on, the Claude app is running and Claude Code's page reads its sessions
    /// (a Cowork task is a Claude session to the tracker, so *Read its sessions* off on that page is off for these
    /// too), and stops it otherwise. Stopping takes every Cowork row away: with the app gone no task can be
    /// running, and with either switch off none may be shown. Each pass reads off the main actor (CoworkReader)
    /// and applies here, against the clock taken before the read, so a turn's end written during the read is never
    /// older than the start the row was given.
    private func updateCoworkWatch() {
        let wanted = prefs.coworkSessions && claudeAppRunning && prefs.readsSessions(of: .claude)
        if wanted, coworkWatch == nil {
            let reader = coworkReader
            coworkWatch = Task { [weak self] in
                while !Task.isCancelled {
                    guard let titles = self?.prefs.sessionTitles else { return }
                    let now = Date()
                    let tasks = await reader.poll(now: now, titles: titles)
                    guard !Task.isCancelled, let self else { return }
                    self.coworkObserved(tasks, now: now)
                    let interval = self.coworkInterval
                    try? await Task.sleep(for: .seconds(interval))
                }
            }
            Oracle.shared.emit("cowork", ["action": "watch", "watching": true])
        } else if !wanted, let watch = coworkWatch {
            watch.cancel()
            coworkWatch = nil
            coworkObserved([])
            Oracle.shared.emit("cowork", ["action": "watch", "watching": false])
        }
    }

    /// CoworkSessions.pollInterval for the power source, whether anyone is at the screen, and whether any task is
    /// listed (a task set aside with Clear still counts: its next write is what brings it back).
    private var coworkInterval: TimeInterval {
        let listed = sessions.all.contains { $0.source == .coworkLog } || sessions.dismissed.values.contains { $0.source == .coworkLog }
        return CoworkSessions.pollInterval(onBattery: onBattery, lowPower: lowPowerMode, unattended: screenLocked || screensAsleep || sessionInactive,
                                           listed: listed)
    }

    /// One read of Cowork's tasks, applied (SessionTracker.observeCowork) and written back only when it changed
    /// something, since every write re-measures the panels (`sweepSessions`). A turn that ended is announced the way a
    /// hook's `Stop` is: the finished banner past *Only turns longer than*, and only while Claude Code's page
    /// notifies about its sessions, as a hook's finish is delivered (`hookReceived`), and the news in the notch past
    /// twenty seconds while Claude is shown. Titles off is titles never held, as for a hook's prompt line
    /// (`hookReceived`), and Claude Code's sessions not read is an empty read (every Cowork row goes), for a poll
    /// already under way when the switch flipped and the watch was stopped. The oracle hears each change by its
    /// kind and the task's key, never its title or its folder.
    func coworkObserved(_ tasks: [CoworkSessions.Observation], now: Date = Date()) {
        let read = prefs.readsSessions(of: .claude) ? tasks : []
        let tasks = prefs.sessionTitles ? read : read.map { task in
            var task = task
            task.title = nil
            return task
        }
        var tracker = sessions
        let outcome = tracker.observeCowork(tasks, now: now)
        withdrawWaiting(outcome.stoppedWaiting)
        guard tracker != sessions else { return }
        sessions = tracker
        pruneOpenSessionLists()
        applyAwake()
        armSignalRelease(now: now)
        for change in outcome.changes { Oracle.shared.emit("cowork", Self.coworkFacts(change)) }
        for (session, turn) in outcome.finished {
            if prefs.notifyFinished, prefs.notifiesSessions(of: .claude), turn >= TimeInterval(prefs.finishedAfterMinutes * 60) {
                deliverSessionEvent(.finished(turn: turn), session)
            }
            if isShown(.claude), let news = NotchNews.finished(session, turn: turn, now: now) { announce(news, now: now) }
        }
    }

    /// What the oracle records for a Cowork task's change: its kind, the task's key and a finished turn's length.
    nonisolated static func coworkFacts(_ change: SessionTracker.CoworkChange) -> [String: Any] {
        var facts: [String: Any] = ["action": change.kind.rawValue, "session": change.session]
        if let turn = change.turn { facts["turn"] = Int(turn.rounded()) }
        return facts
    }

    /// The self check's line for the watch: the setting, the Claude app, the reader, the folder and what is listed.
    var coworkSummary: String {
        let tasks = sessions.all.filter { $0.source == .coworkLog }
        let root = FileManager.default.fileExists(atPath: CoworkSessions.root.path) ? "present" : "absent"
        return "cowork: setting \(prefs.coworkSessions ? "on" : "off"); Claude app \(claudeAppRunning ? "running" : "not running"); "
            + "watch \(coworkWatch == nil ? "stopped" : "running"); folder \(root); \(tasks.count) listed, \(tasks.filter(\.isWorking).count) working"
    }

    // MARK: - The closed notch

    /// Re-reads whether anything is active (ClosedNotch.active) and moves the phase, with the hold after activity
    /// ends; while a hold runs, one look is booked for when it ends. Every path that changes the sessions or the
    /// signals comes through here: a hook event, the sweep and the signal release it runs, a row removed, and a
    /// look at the rings that releases a finish. The phase is written only when it changes, since every write
    /// re-measures the notch (NotchController.observeContent).
    func updateClosedNotch(now: Date = Date()) {
        let visible = Set(visibleTools)
        let active = ClosedNotch.active(sessions: sessions.all.filter { visible.contains($0.tool) },
                                        signalled: visible.contains { signal($0, now: now) != nil })
        let recheck = closedNotchClock.update(active: active, now: now)
        if closedNotchClock.phase != closedNotchPhase {
            closedNotchPhase = closedNotchClock.phase
            Oracle.shared.emit("closedNotch", ["phase": closedNotchPhase.rawValue, "shows": closedNotchShows.rawValue])
        }
        closedNotchRecheck?.cancel()
        closedNotchRecheck = nil
        guard let recheck else { return }
        closedNotchRecheck = Task { [weak self] in
            try? await Task.sleep(for: .seconds(max(0.05, recheck.timeIntervalSince(now))))
            guard !Task.isCancelled, let self else { return }
            self.closedNotchRecheck = nil
            self.updateClosedNotch()
        }
    }

    /// What the closed notch draws now: the mode chosen for the phase, the readouts in place of nothing while the
    /// rings are urgent (ClosedNotch.shows).
    var closedNotchShows: ClosedNotchMode {
        ClosedNotch.shows(phase: closedNotchPhase, whileWorking: prefs.closedWhileWorking, whenQuiet: prefs.closedWhenQuiet,
                          urgent: presence == .urgent)
    }

    /// One assistant's state for the symbols mode (AgentGlyph).
    func agentGlyphState(_ tool: ToolID, now: Date = Date()) -> AgentGlyphState {
        AgentGlyphState.of(signal: signal(tool, now: now), working: sessions.isWorking(tool), sessions: sessions.knownCount(of: tool))
    }

    // MARK: - The hooks (every assistant's) and Claude Code's status line

    /// Every event is activity for the tool that sent it; that tool's meter refreshes at most once every 30 s, and
    /// the session tracker keeps who is working, idle or waiting for the user. A remote host's event arrives here
    /// through the local API. The log line and the oracle name the tool only when it is not Claude Code, so
    /// Claude's output reads exactly as it always has. `reply` is the socket's end of a local event, parked while
    /// the message awaits a decision: it is kept under the request's id for `decide`, or answered nothing at once
    /// when the request is not going to be shown (answering from the notch is off, or the tracker did not take
    /// it). The title, the summary and the terminal never reach the log or the oracle (`hookFacts`).
    ///
    /// Since 0.11 the in-turn events (`Hook.quietEvents`) take a quieter path through the same steps. None of them
    /// asks for a meter read, and a batch boundary, which arrives once per model step, is published to the views
    /// only when it changes something beyond the session's clock (`SessionTracker.differs`), logs at debug, and
    /// moves the activity the polling policy reads at most once a minute: the batch boundary is where a turn's state
    /// settles, not a reason to redraw the notch or read the vendor's endpoint every few seconds.
    func hookReceived(_ message: Hook.Message, now: Date = Date(), reply: HookSocket.Reply? = nil) {
        // A headless Cursor agent's events stay off the panel, and off the activity they would otherwise count as
        // (`Hook.Message.headless`): it has nothing to open and each run is a new conversation. A request still goes
        // through, and once a request has given the session a row, its later events reach it, so a Stop or a
        // SessionEnd ends that row instead of leaving it working.
        if message.headless, message.request == nil, !sessions.holdsRow(for: message) { return }
        guard prefs.readsSessions(of: message.tool) else {
            meterOnly(message, now: now, reply: reply)
            return
        }
        var message = message
        // A Cursor subagent's own chat is not a session: its events go on the row of the chat it works for, and
        // those of a conversation not yet placed wait for Cursor's database to say whose it is.
        if message.tool == .cursor {
            guard let placed = placedCursorEvent(message, now: now, reply: reply) else { return }
            message = placed
        }
        // A Build whose payload named no plan: the plan this chat's transcript made names the turn.
        if message.planBuild, message.title == nil, message.tool == .cursor, let sessionID = message.sessionID {
            let key = SessionTracker.key(tool: .cursor, session: sessionID, host: message.host)
            if let name = cursorPlans.values.first(where: { $0.key == key })?.follower.planName,
               let title = Hook.title(fromPrompt: "Build: " + name) {
                message.title = title
                message.harnessTurn = false
            }
        }
        if !prefs.sessionTitles {
            message.title = nil
            message.todos = message.todos?.withoutContent()
            message.task?.subject = nil
            // A teammate's name is the lead's word for the work, so it goes with the titles; an opaque key keeps
            // two teammates apart without it.
            if let name = message.teammate?.name { message.teammate = Teammate(key: Teammate.opaqueKey(for: name), name: nil) }
        }
        // Settled before the request can be dropped below: with answering from the notch off, the request is the
        // only thing that says a permission is a plan's, and the sound for it should not depend on that setting.
        let waitKind = message.waitKind
        if message.request != nil, !prefs.answersFromNotch(message.tool) || (message.tool == .cursor && !prefs.cursorRequireApproval) {
            reply?.answer(nil)
            message.request = nil
        }
        let tool = message.tool
        // The plugin reports exactly what the database reading can only infer, so its first event ends the reading,
        // and the sessions the reading was still following end their turns before this event applies: they will
        // not be read again, and a working row nothing will ever close is worse than one ended unseen. The session
        // this event is about is left to the event, which knows better (a Stop for it is a finish, not a failure).
        if tool == .opencode, message.source == .hook, !openCodePluginSpoke {
            openCodePluginSpoke = true
            standDownOpenCodeReading(except: [message.sessionID, message.agentID].compactMap { $0 }, now: now)
        }
        let quiet = Hook.quietEvents.contains(message.event)
        let batch = message.event == Hook.batchEvent
        let line = "hook \(message.event)\(tool == .claude ? "" : " (\(tool.rawValue))")\(message.needsInput ? " (needs input)" : "")\(message.request.map { " (\($0.kind.name) request)" } ?? "")\(message.host.map { " from \($0)" } ?? "")"
        if batch { log.debug("\(line, privacy: .public)") } else { log.info("\(line, privacy: .public)") }
        emitHookFacts(Self.hookFacts(message, wait: waitKind))
        let heardBefore = lastHook[tool]
        lastHook[tool] = now
        if !batch || lastActivity[tool].map({ now.timeIntervalSince($0) >= Hook.batchSlack }) ?? true { lastActivity[tool] = now }
        wokeAt = now
        let scannedBefore = sessions.scanned
        let stuckBefore = sessions.stuck(now: now)
        let compactingBefore = sessions.compacting()
        var tracker = sessions
        let outcome = tracker.apply(message, now: now)
        let publish = !batch || tracker.differs(from: sessions, slack: Hook.batchSlack)
        if publish { sessions = tracker }
        // A row the scan found that this event took over, by id or as its project's twin (SessionTracker.detected).
        let adopted = scannedBefore.subtracting(sessions.scanned)
        if !adopted.isEmpty {
            Oracle.shared.emit("detection", Self.detectionFields(working: sessions.all.filter { $0.isDetected && $0.isWorking }.map(\.id).sorted(),
                                                                 adopted: adopted.sorted()))
        }
        if tool == .cursor {
            lookUpCursorNames(now: now)
            followCursorPlan(message)
        }
        if publish {
            pruneOpenSessionLists()
            applyAwake()
            armSignalRelease(now: now)
            updateClosedNotch(now: now)
        }
        // A "may be stuck" notice comes down the moment its streak ends, however it ends, and an "is compacting"
        // one the moment the compaction does (`PostCompact`, or the turn ending first).
        withdrawTrouble(stuck: stuckBefore.subtracting(sessions.stuck(now: now)), compacting: compactingBefore.subtracting(sessions.compacting()))
        // The withdrawal goes first because one message can end a wait and start another for the same session:
        // `apply` seeds stoppedWaiting from `expire`, so a needsInput arriving after its own wait timed out is
        // demoted and re-raised inside the one call, and both lists name it. Delivered first, the withdrawal took
        // the new banner straight back down — and the notifier had already spent that session's ten minutes on a
        // banner nobody saw. Withdrawn first, the notice standing for the wait that expired goes, and the new one
        // is what is left.
        withdrawWaiting(outcome.stoppedWaiting)
        for ended in outcome.requestsEnded { endRequest(ended.requestID) }
        if let requested = outcome.requested {
            let requestID = requested.request.id
            if let reply {
                // A Reply already parked under this id (a replayed line; the tracker refuses the duplicate, so
                // this is belt and braces) is released rather than left holding a slot for the whole cap.
                pendingReplies.updateValue(reply, forKey: requestID)?.answer(nil)
                reply.whenPeerCloses { [weak self] in
                    Task { @MainActor in self?.requestPeerGone(requestID) }
                }
            }
            holdPrompt(requestID)
            promptRequested(requested.session, requested.request)
        } else {
            reply?.answer(nil)
        }
        if let waiting = outcome.startedWaiting, prefs.notifyWaiting, prefs.notifiesSessions(of: tool),
           message.blocksSession || !prefs.mutesNudges(for: waiting) {
            deliverSessionEvent(.waiting(blocking: message.blocksSession, kind: waitKind), waiting)
        }
        if let finished = outcome.finished, prefs.notifyFinished, prefs.notifiesSessions(of: tool),
           finished.turn >= TimeInterval(prefs.finishedAfterMinutes * 60) {
            deliverSessionEvent(.finished(turn: finished.turn), finished.session)
        }
        if let trouble = outcome.trouble {
            // Said whatever the notices are set to, so a run can see the row's own state change (scripts/e2e.sh).
            Oracle.shared.emit("session", ["action": "trouble", "session": trouble.session.id, "kind": trouble.trouble.name])
            if prefs.notifySessionTrouble, prefs.notifiesSessions(of: tool) { deliverSessionEvent(.trouble(trouble.trouble), trouble.session) }
        }
        let account = noteAccount(message.account, of: tool, now: now)
        guard isShown(tool) else { return }
        if let news = NotchNews.from(message, outcome: outcome, now: now) { announce(news, now: now) }
        if outcome.limitHit != nil, prefs.notificationsEnabled, prefs.notifiesLimits(of: tool) {
            let hit = account.map { account in accountStatuses[account.id]?.reading.map { tagged($0, of: account) } } ?? status(tool).reading
            let reading = hit.map { NotificationScheduler.pinned($0, memory: alertMemory, watched: watchedResets) }
            let plan = NotificationScheduler.planLimitHit(memory: alertMemory, tool: tool, reading: reading, now: now, options: alertOptions)
            remember(plan.memory)
            send(plan.alerts)
        }
        // The quiet events never ask for a read, and reschedule the loops only when the tool's hook had gone quiet
        // long enough for the polling policy's answer to change.
        if quiet {
            if heardBefore.map({ now.timeIntervalSince($0) >= Hook.batchSlack }) ?? true { reschedule() }
            return
        }
        refreshAfterHook(tool, account: account, urgent: outcome.limitHit != nil || outcome.quotaResumed, now: now)
    }

    /// An event from an assistant whose sessions are not read (Preferences.sessionReadingOff): it is still proof
    /// the assistant is at work, so its meter's cadence follows it as for any event, and nothing else of it is
    /// kept. The tracker never sees it — no row, no wait, no news, no notice, no keep-awake — and a request is
    /// answered nothing at once, so the terminal asks as it always has. The oracle hears the event's name and
    /// that it was not read, and no more than `hookFacts` would ever carry.
    private func meterOnly(_ message: Hook.Message, now: Date, reply: HookSocket.Reply?) {
        reply?.answer(nil)
        let tool = message.tool
        if message.event == Hook.batchEvent {
            log.debug("hook \(message.event, privacy: .public) (\(tool.rawValue, privacy: .public), sessions not read)")
        } else {
            log.info("hook \(message.event, privacy: .public) (\(tool.rawValue, privacy: .public), sessions not read)")
        }
        emitHookFacts(["name": message.event, "tool": tool.rawValue, "sessions": "off"])
        lastHook[tool] = now
        lastActivity[tool] = now
        wokeAt = now
        guard isShown(tool) else { return }
        // The in-turn events 0.11 added never ask for a read, here as on the read path (`Hook.quietEvents`).
        if Hook.quietEvents.contains(message.event) { return }
        // A limit hit or a quota resume is news about the meter, not the session, and is read off the message
        // itself (`hitRateLimit`, `resumesFromQuota`) where the read path reads it off the tracker's outcome: the
        // meter refreshes at once for either, as it does with the sessions read, rather than waiting out the
        // spacing on the one event that says the figure on the ring is wrong.
        refreshAfterHook(tool, account: noteAccount(message.account, of: tool, now: now), urgent: message.hitRateLimit || message.resumesFromQuota, now: now)
    }

    /// A hook event's refresh of its own tool's meter: at once for a limit hit or a quota resume, otherwise at
    /// most every `hookRefreshSpacing`. With another user at the Mac the spacing is the polling ceiling, as the
    /// timer's is (PollingPolicy): a switched-out login's agents fire hooks all day, and each one was a read of
    /// the meter every 30 seconds for a panel nobody could see.
    ///
    /// A session of another login moves that login's meter and not the tool's own, so it is that one that is read,
    /// at the spacing every unforced read of it keeps (`refresh(_:force:interactive:)`).
    private func refreshAfterHook(_ tool: ToolID, account: ToolAccount?, urgent: Bool, now: Date) {
        if let account {
            guard urgent || !sessionInactive else { return }
            Task { await refresh(account, force: urgent) }
            return
        }
        let spacing = sessionInactive ? PollingPolicy.ceiling : Self.hookRefreshSpacing
        if urgent || (lastHookRefresh[tool].map({ now.timeIntervalSince($0) >= spacing }) ?? true) {
            lastHookRefresh[tool] = now
            refreshForHook(tool)
        } else {
            reschedule()
        }
    }

    // MARK: - OpenCode without its plugin

    /// The loop behind OpenCode's sessions read from its database (OpenCodeSessions), for the life of the app: every
    /// few seconds, slower on battery or in Low Power Mode, the database's fingerprint is taken and the sessions are
    /// read only when it moved, or a minute has passed (a turn can go quiet without a write). Each pass costs a few
    /// `stat` calls while nothing changes, and nothing but a wake-up a minute while OpenCode is not on this Mac,
    /// switched off under Assistants, read by its plugin, or every read is paused (asleep, locked, another user).
    private func startOpenCodeWatch() {
        openCodeWatch?.cancel()
        openCodeWatch = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.readOpenCodeSessions()
                let pace = !self.readsOpenCodeSessions ? OpenCodeSessions.idleInterval
                    : self.onBattery || self.lowPowerMode ? OpenCodeSessions.slowInterval : OpenCodeSessions.interval
                try? await Task.sleep(for: .seconds(pace))
            }
        }
    }

    /// Whether OpenCode's sessions are read from its database right now.
    var readsOpenCodeSessions: Bool {
        prefs.openCodeStorageSessions && isShown(.opencode) && !openCodePluginSpoke && pauseReason == nil
    }

    /// One pass: off the main thread, the fingerprint, and when it moved the sessions and the events they imply,
    /// then each event replayed through `hookReceived` at the moment the database says it happened, so a
    /// session read this way lights the rings, counts and notifies exactly as a hooked one does. OpenCode's own titles
    /// are read only while titles are on and the screen is not shared, and land as each session's name.
    ///
    /// A read with a problem (a database held past its busy timeout while OpenCode migrates or checkpoints, or one
    /// that cannot be read at all) is not a read of no sessions: nothing is replayed and the last record stands, since
    /// an empty read would end every working turn and the next good read would start them all again from now. The
    /// fingerprint is kept, so an unchanged file is tried again a minute later rather than every few seconds.
    func readOpenCodeSessions(now: Date = Date()) async {
        guard readsOpenCodeSessions, let provider = providers[.opencode] as? OpenCodeProvider else { return }
        let data = provider.reader.data
        let environment = provider.reader.environment
        let titles = CursorChatNames.allowed(titles: prefs.sessionTitles, hidesFigures: hidesFigures)
        let previous = openCodeSeen
        let known = openCodeFingerprint
        let due = openCodeReadAt.map { now.timeIntervalSince($0) >= 60 } ?? true
        struct Pass: Sendable {
            let fingerprint: String
            let events: [OpenCodeSessions.Event]
            let seen: [String: OpenCodeSessions.Seen]
            let names: [String: String]
            let problem: String?
        }
        let pass = await Task.detached(priority: .utility) { () -> Pass? in
            let fingerprint = OpenCodePaths.fingerprint(data: data, environment: environment)
            guard fingerprint != known || due else { return nil }
            let read = OpenCodeStore.sessions(data: data, environment: environment, since: now.addingTimeInterval(-OpenCodeSessions.lookBack),
                                              titles: titles, now: now)
            if let problem = read.problem { return Pass(fingerprint: fingerprint, events: [], seen: previous ?? [:], names: [:], problem: problem) }
            let diff = OpenCodeSessions.events(previous: previous, current: read.sessions, now: now)
            return Pass(fingerprint: fingerprint, events: diff.events, seen: diff.seen, names: OpenCodeSessions.names(read.sessions), problem: nil)
        }.value
        guard let pass, readsOpenCodeSessions else { return }
        openCodeFingerprint = pass.fingerprint
        openCodeReadAt = now
        if let problem = pass.problem {
            log.warning("OpenCode sessions not read: \(problem, privacy: .public)")
            Oracle.shared.emit("session", ["action": "openCodeReadFailed", "problem": problem])
            return
        }
        openCodeSeen = pass.seen
        for event in pass.events { hookReceived(event.message, now: event.at) }
        guard CursorChatNames.allowed(titles: prefs.sessionTitles, hidesFigures: hidesFigures) else { return }
        for (key, name) in pass.names where sessions.sessions[key].map({ $0.sessionName != name }) == true {
            sessions.name(key, name)
        }
    }

    /// The reading's farewell on the plugin's first event: every session it last saw working, bar `except`, ends its
    /// turn now with no finish claimed, exactly as a session that vanished between two reads does, and the record
    /// is dropped. Nothing will read those sessions again; a plugin event for one of them makes it a hooked session
    /// again as it arrives.
    private func standDownOpenCodeReading(except: [String], now: Date) {
        guard let seen = openCodeSeen else { return }
        openCodeSeen = nil
        let following = seen.filter { !except.contains($0.key) }
        for event in OpenCodeSessions.events(previous: following, current: [], now: now).events { hookReceived(event.message, now: event.at) }
    }

    /// Cursor's own name for each Cursor chat that has no title yet (CursorChatNames), read from the running
    /// user's Cursor state database off the main thread, one read at a time and each id at most every 30 s. Only
    /// while titles are on and the screen is not shared, checked again when the read comes back; a store with no
    /// Cursor provider (a test's) has no database to read.
    /// Reads what Cursor added to the conversation's transcript since the last event, off the main actor, and puts
    /// the task list it replays on the conversation's row (CursorPlans). One read per transcript at a time. An event
    /// that arrives during one is remembered and read once the current read finishes. A plan file whose tasks match
    /// the transcript overlays the statuses Cursor's plan UI is showing.
    func followCursorPlan(_ message: Hook.Message) {
        guard message.agentID == nil, let sessionID = message.sessionID, let path = message.transcriptPath,
              let url = CursorPlans.transcript(path, home: cursorHome) else { return }
        if cursorPlanReads.contains(path) {
            cursorPlanAgain[path] = (sessionID, message.host)
            return
        }
        cursorPlanReads.insert(path)
        // A transcript whose conversation the panel no longer follows (dismissed, aged out) is let go.
        cursorPlans = cursorPlans.filter { sessions.sessions[$0.value.key] != nil }
        let follower = cursorPlans[path]?.follower ?? CursorPlanFollower()
        let home = cursorHome
        let named = message.planFile.flatMap { CursorPlanFiles.allowed($0, home: home) }
        let heardFirst = sessions.sessions[SessionTracker.key(tool: .cursor, session: sessionID, host: message.host)]?.started
        let lead = Self.planFileLead
        Task { [weak self] in
            let (read, changed, grew, modified) = await Task.detached(priority: .utility) { () -> (CursorPlanFollower, Bool, Bool, Date?) in
                var follower = follower
                let start = follower.offset
                var changed = follower.read(url)
                // A plan file last written before the conversation began is another conversation's, whatever it is
                // called. The conversation began no later than its first hook event or its transcript's creation,
                // whichever is earlier, less `planFileLead`: Cursor writes a first turn's plan file a moment before
                // it creates the transcript (0.2 to 0.9 s on three plans, 3.23.12).
                let created = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.creationDate] as? Date
                let began = [created, heardFirst].compactMap { $0 }.min()?.addingTimeInterval(-lead)
                var stamp: Date?
                if let plan = named ?? follower.planFile.flatMap({ CursorPlanFiles.allowed($0, home: home) })
                    ?? CursorPlanFiles.match(name: follower.planName, ids: Set(follower.items.map(\.id)), since: began, home: home) {
                    // The date is taken before the read, so a write that lands between the two is seen as a change.
                    stamp = Self.modified(plan.path)
                    changed = follower.readPlanFile(plan) || changed
                }
                let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.uint64Value ?? 0
                return (follower, changed, follower.offset > start && size > follower.offset, stamp)
            }.value
            self?.cursorPlanRead(read, changed: changed, grew: grew, planFileModified: modified, path: path, sessionID: sessionID, host: message.host)
        }
    }

    /// One transcript being followed: its session, the list replayed so far, and when its plan file was last seen
    /// changed, so a change no hook announced is seen too (refreshChangedCursorPlans).
    private struct FollowedCursorPlan {
        var key: String
        var sessionID: String
        var host: String?
        var follower: CursorPlanFollower
        var planFileModified: Date?
        /// When a plan with no file yet was last looked for, so the look is every `planFileSearchEvery`, not every tick.
        var planFileSearched: Date?
    }

    static let planFileSearch: TimeInterval = 30
    /// How long before a conversation's first trace its plan file may have been written and still be its own.
    static let planFileLead: TimeInterval = 120
    static let planFileSearchEvery: TimeInterval = 5

    private nonisolated static func modified(_ path: String) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date
    }

    /// A plan file that changed with no hook to say so (a to-do ticked in Cursor's plan editor between turns) has
    /// its chat's list read again. One `stat` per followed plan, on the once-a-second loop the card watch runs on.
    /// A plan the transcript named whose file was not there yet is looked for again for `planFileSearch` after
    /// the chat was last heard from, should Cursor write the file after the event that announced the plan.
    func refreshChangedCursorPlans(now: Date = Date()) {
        guard prefs.readsSessions(of: .cursor) else { return }
        for (path, entry) in cursorPlans where !cursorPlanReads.contains(path) {
            if entry.follower.planFile == nil {
                // Each look lists ~/.cursor/plans and reads its plans, so it is taken every few seconds, not every tick.
                guard entry.follower.planName != nil, let heard = sessions.sessions[entry.key]?.lastEvent,
                      now.timeIntervalSince(heard) < Self.planFileSearch,
                      now.timeIntervalSince(entry.planFileSearched ?? .distantPast) >= Self.planFileSearchEvery else { continue }
                cursorPlans[path]?.planFileSearched = now
            } else {
                guard let file = entry.follower.planFile, let modified = Self.modified(file), modified != entry.planFileModified else { continue }
            }
            var message = Hook.Message(event: "afterAgentResponse", needsInput: false, sessionID: entry.sessionID, host: entry.host, tool: .cursor)
            message.transcriptPath = path
            followCursorPlan(message)
        }
    }

    private func cursorPlanRead(_ follower: CursorPlanFollower, changed: Bool, grew: Bool, planFileModified: Date?, path: String, sessionID: String, host: String?) {
        cursorPlanReads.remove(path)
        let key = SessionTracker.key(tool: .cursor, session: sessionID, host: host)
        // Dismissed while the read was on: the plan must not bring the row back.
        guard sessions.sessions[key] != nil else {
            cursorPlans[path] = nil
            cursorPlanAgain[path] = nil
            return
        }
        // A plan made after the one this transcript was known by: its file and its built mark are not the row's.
        let replaced = cursorPlans[path].map { follower.plansCreated > $0.follower.plansCreated } ?? false
        cursorPlans[path] = FollowedCursorPlan(key: key, sessionID: sessionID, host: host, follower: follower, planFileModified: planFileModified,
                                               planFileSearched: cursorPlans[path]?.planFileSearched)
        if changed || replaced, prefs.readsSessions(of: .cursor) {
            Oracle.shared.emit("session", ["action": "plan", "tool": "cursor", "session": sessionID, "source": follower.planFile == nil ? "transcript" : "plan",
                                           "todos": ["done": follower.plan.done, "total": follower.plan.total]])
            // Set on the session, not sent to it as an event: a file read is no sign of life from the chat, so its
            // clock, its state and a compaction under way stay as they were.
            var tracker = sessions
            tracker.cursorPlan(key, todos: prefs.sessionTitles ? follower.plan : follower.plan.withoutContent(), planFile: follower.planFile, replaced: replaced)
            sessions = tracker
            pruneOpenSessionLists()
        }
        followPlanPreview(key, file: follower.planFile)
        // One follow-up, whether a hook arrived during the read or the transcript grew after this read started.
        guard grew || cursorPlanAgain[path] != nil else { return }
        let again = cursorPlanAgain.removeValue(forKey: path) ?? (sessionID, host)
        var message = Hook.Message(event: "afterAgentResponse", needsInput: false, sessionID: again.sessionID, host: again.host, tool: .cursor)
        message.transcriptPath = path
        followCursorPlan(message)
    }

    /// A Cursor event on the row it belongs to (CursorSubagents): as it came for a chat of its own, as its
    /// subagent's for a subagent's chat, and nil for a conversation not placed yet. That one's events wait, in
    /// the order they came, until Cursor's database has said whose it is, and then come back through
    /// `hookReceived` at the time each arrived. A held call (*Require notch approval*) waits with them, its hook
    /// still on the socket. Without a database to ask (a store with no Cursor provider) every chat is its own,
    /// as before 0.9.21.
    private func placedCursorEvent(_ message: Hook.Message, now: Date, reply: HookSocket.Reply?) -> Hook.Message? {
        guard message.host == nil, message.source == .hook, let id = message.sessionID, CursorChatNames.isConversationID(id) else { return message }
        // A subagent's end names the chat it ran as, the one word of it Cursor's hooks give. It is Cursor's own
        // word, so it stands over a database that named the chat no parent, which may only have been read early.
        if message.event == "SubagentStop", let child = message.childSessionID { placeCursorSubagent(child, under: id, from: "its end", now: now) }
        // Behind the events already waiting, whatever has been learned of the chat since: they are older.
        if cursorUnplaced[id] != nil {
            cursorUnplaced[id]?.append((message, now, reply))
            return nil
        }
        switch cursorChats[id] {
        case .child(let parent):
            let top = cursorChats.top(of: parent)
            let key = SessionTracker.key(tool: .cursor, session: top, host: nil)
            // A conversation that has just ended is not brought back by its subagent's last words, which a hook
            // process of its own may deliver after the end.
            if let ended = sessions.ended[key], now.timeIntervalSince(ended) < SessionTracker.endedGrace {
                reply?.answer(nil)
                return nil
            }
            describeCursorSubagentAgain(id, on: key, now: now)
            return CursorSubagents.folded(message, from: id, into: top, naming: sessions.sessions[key] == nil)
        case .own: return message
        case nil: break
        }
        // A chat already on the panel is one that was placed, and let go of since (CursorSubagents.Places).
        guard sessions.sessions[SessionTracker.key(tool: .cursor, session: id, host: nil)] == nil, let read = cursorParentRead else {
            cursorChats.settle(id, as: .own)
            return message
        }
        cursorUnplaced[id] = [(message, now, reply)]
        askCursorParent(of: id, read: read, attempt: 0)
        return nil
    }

    /// The read of Cursor's database that says whose chat a conversation is; nil where there is none to read.
    private var cursorParentRead: (@Sendable (Set<String>, Bool) -> [String: CursorSubagents.Record]?)? {
        if let reader = cursorParentReader { return reader }
        guard let database = (providers[.cursor] as? CursorProvider)?.stateDatabase else { return nil }
        return { CursorSubagents.read(ids: $0, names: $1, database: database) }
    }

    private func askCursorParent(of id: String, read: @escaping @Sendable (Set<String>, Bool) -> [String: CursorSubagents.Record]?, attempt: Int) {
        Task { [weak self] in
            if attempt > 0, let self { try? await Task.sleep(for: self.cursorParentRetries[attempt - 1]) }
            // A subagent's chat's name is read only while a title may be: decided as the read begins, and again
            // before the name is kept.
            let names = self.map { CursorChatNames.allowed(titles: $0.prefs.sessionTitles, hidesFigures: $0.hidesFigures) } ?? false
            let found = await Task.detached(priority: .userInitiated) { read([id], names) }.value
            self?.cursorParentAnswered(found, of: id, read: read, attempt: attempt)
        }
    }

    /// What the database said of one conversation, and its waiting events let through. A database that holds
    /// nothing of the conversation is asked again (CursorSubagents.retries) while a Cursor chat has a subagent
    /// running, since this may be that subagent's chat, not saved yet. A read that failed, or one that still
    /// finds nothing, leaves the conversation a chat of its own, which is what it was before any of this was
    /// asked; if it is a subagent's after all, its end says so (placedCursorEvent).
    private func cursorParentAnswered(_ found: [String: CursorSubagents.Record]?, of id: String,
                                      read: @escaping @Sendable (Set<String>, Bool) -> [String: CursorSubagents.Record]?, attempt: Int) {
        let running = sessions.all.contains { $0.tool == .cursor && $0.host == nil && !$0.agents.isEmpty }
        if let found, found[id] == nil, cursorChats[id] == nil, running, attempt < cursorParentRetries.count, cursorUnplaced[id] != nil {
            askCursorParent(of: id, read: read, attempt: attempt + 1)
            return
        }
        if let record = found?[id], case .child(let parent) = record.place {
            placeCursorSubagent(id, under: parent, from: "Cursor's database", now: Date())
            nameCursorSubagent(id, record)
            // Just read: what this read could not say of its line, the same read a moment later will not.
            cursorDescribed[id] = cursorUnplaced[id]?.first?.at ?? Date()
        }
        // Placed one way or the other before its events come back, or they would only be asked about again.
        if cursorChats[id] == nil {
            cursorChats.settle(id, as: .own)
            // Worth a line when it may have been one: the row that follows is the one this read was to prevent.
            if running { log.notice("cursor chat not placed as a subagent's: \(found == nil ? "the database was not read" : "the database names no parent for it", privacy: .public)") }
        }
        for event in cursorUnplaced.removeValue(forKey: id) ?? [] {
            // A held call whose hook went away while it waited is over: it is not put on the notch to be taken
            // straight off again.
            if event.message.request != nil, event.reply?.isPeerClosed == true { continue }
            hookReceived(event.message, now: event.at, reply: event.reply)
        }
    }

    /// A subagent's chat whose line on the row is not all there is read again as it speaks, at most every
    /// `CursorChatNames.retryAfter`, and nothing waits for the read. That is a chat no line is matched to while
    /// a line stands unmatched (a subagent started again under a new tool call, which Cursor runs as the chat it
    /// had; or one whose start was applied after its chat was first read), and a line with no name while a name
    /// may be shown (Cursor named the chat after it made it, or titles were off or the screen shared when it was
    /// read).
    private func describeCursorSubagentAgain(_ child: String, on key: String, now: Date) {
        guard let session = sessions.sessions[key], !session.agents.isEmpty else { return }
        let names = CursorChatNames.allowed(titles: prefs.sessionTitles, hidesFigures: hidesFigures)
        let wanted: Bool
        if let matched = session.agentDetails.values.first(where: { $0.chat == child }) {
            wanted = names && matched.name == nil
        } else {
            wanted = session.agents.keys.contains { session.agentDetails[$0]?.chat == nil }
        }
        guard wanted, let read = cursorParentRead else { return }
        if let last = cursorDescribed[child], abs(now.timeIntervalSince(last)) < CursorChatNames.retryAfter { return }
        cursorDescribed = cursorDescribed.filter { abs(now.timeIntervalSince($0.value)) < CursorChatNames.retryAfter }
        cursorDescribed[child] = now
        Task { [weak self] in
            let found = await Task.detached(priority: .utility) { read([child], names) }.value
            guard let self, let record = found?[child], case .child = record.place else { return }
            self.nameCursorSubagent(child, record)
        }
    }

    /// What Cursor's record of a subagent's chat says of the subagent, put on its line of its conversation's row
    /// (SessionTracker.describeAgent): the chat it runs as, so the model that chat's events name is the line's,
    /// and Cursor's name for the chat, kept only while a title may be.
    private func nameCursorSubagent(_ child: String, _ record: CursorSubagents.Record) {
        guard let call = record.call, case .child(let parent)? = cursorChats[child] else { return }
        let name = CursorChatNames.allowed(titles: prefs.sessionTitles, hidesFigures: hidesFigures) ? record.name : nil
        var tracker = sessions
        tracker.describeAgent(on: SessionTracker.key(tool: .cursor, session: cursorChats.top(of: parent), host: nil), call: call, chat: child, name: name)
        if tracker != sessions { sessions = tracker }
    }

    /// `child` is the chat a subagent of `parent` runs as: its events are that chat's row's from here on, and a
    /// row it was given before this was known goes, with its wait, its notices and a request it held (whose
    /// hook is answered nothing, so Cursor asks). `from` is where it was learned, for the log, which carries no
    /// id and no word of either chat.
    private func placeCursorSubagent(_ child: String, under parent: String, from: String, now: Date) {
        let top = cursorChats.top(of: parent)
        guard child != top, cursorChats[child] != .child(of: top) else { return }
        cursorChats.settle(child, as: .child(of: top))
        log.notice("cursor chat placed as a subagent's, from \(from, privacy: .public)")
        let key = SessionTracker.key(tool: .cursor, session: child, host: nil)
        Oracle.shared.emit("session", ["action": "subagentChat", "tool": ToolID.cursor.rawValue, "session": key,
                                       "parent": SessionTracker.key(tool: .cursor, session: top, host: nil)])
        var tracker = sessions
        let dropped = tracker.drop(key)
        guard tracker != sessions else { return }
        // Read before the tracker is replaced: the notices to take down are the ones the row stood in.
        withdrawTrouble(of: [key], now: now)
        sessions = tracker
        for ended in dropped.requests { endRequest(ended.requestID) }
        withdrawWaiting(dropped.waiting)
        if attentionNotice?.session.id == key { attentionNotice = nil }
        pruneOpenSessionLists()
        applyAwake()
        updateClosedNotch(now: now)
    }

    func lookUpCursorNames(now: Date = Date()) {
        guard cursorNameRead == nil, let database = (providers[.cursor] as? CursorProvider)?.stateDatabase else { return }
        cursorNamesTried = cursorNamesTried.filter { now.timeIntervalSince($0.value) < CursorChatNames.followUpWindow }
        let due = CursorChatNames.due(sessions.all, tried: cursorNamesTried, titles: prefs.sessionTitles, hidesFigures: hidesFigures, now: now)
        guard !due.isEmpty else {
            armCursorNameFollowUp(now: now)
            return
        }
        for id in due.values { cursorNamesTried[id] = now }
        let ids = Set(due.values)
        cursorNameRead = Task { [weak self] in
            let names = await Task.detached(priority: .utility) { CursorChatNames.read(ids: ids, database: database) }.value
            self?.cursorNamesRead(names, due: due)
        }
    }

    private func cursorNamesRead(_ names: [String: String], due: [String: String]) {
        cursorNameRead = nil
        guard CursorChatNames.allowed(titles: prefs.sessionTitles, hidesFigures: hidesFigures) else { return }
        for (key, id) in due {
            guard let name = names[id] else { continue }
            sessions.name(key, name)
        }
        armCursorNameFollowUp(now: Date())
    }

    /// One read again in `CursorChatNames.retryAfter`, while a Cursor chat heard from lately still has no name:
    /// Cursor names a chat after its first reply, which may be after the last hook event of the turn.
    private func armCursorNameFollowUp(now: Date) {
        guard cursorNameFollowUp == nil,
              CursorChatNames.wantsFollowUp(sessions.all, titles: prefs.sessionTitles, hidesFigures: hidesFigures, now: now) else { return }
        cursorNameFollowUp = Task { [weak self] in
            try? await Task.sleep(for: .seconds(CursorChatNames.retryAfter))
            guard !Task.isCancelled else { return }
            self?.cursorNameFollowUp = nil
            self?.lookUpCursorNames()
        }
    }

    /// What the oracle records for a hook event: the event's name and shape, never the title, the summary, the
    /// detail, a question or the terminal. Static and pure so a test can pin the key set.
    /// `wait` is the kind the store settled before it dropped a request it will not show, so the oracle names a
    /// plan as a plan whether or not answering from the notch is on; nil reads it off the message. Only the kind:
    /// the tool's name, which is what tells a plan apart, stays out like the rest of the request.
    nonisolated static func hookFacts(_ message: Hook.Message, wait: Hook.WaitKind? = nil) -> [String: Any] {
        var facts: [String: Any] = ["name": message.event, "needsInput": message.needsInput, "session": message.sessionID as Any, "project": message.project as Any,
                                    "host": message.host as Any, "branch": message.branch as Any, "agent": message.agentID as Any, "failure": message.failure as Any]
        if message.tool != .claude { facts["tool"] = message.tool.rawValue }
        // An event the app read from an assistant's own database rather than one its hook sent.
        if message.source == .localStorage { facts["source"] = "storage" }
        if let request = message.request { facts["request"] = request.kind.name }
        // A task list is reported by its counts, never its words.
        if let todos = message.todos { facts["todos"] = ["done": todos.done, "total": todos.total] }
        // Since 0.9.13: the model another assistant names (an id, never words of the session's), and a turn nobody typed.
        if let model = message.reportedModel { facts["reportedModel"] = model }
        if message.harnessTurn { facts["harnessTurn"] = true }
        // Since 0.9.15, Cursor's: the chat's mode (one of Cursor's own ids) and a turn that is a plan's Build.
        if let mode = message.composerMode { facts["composerMode"] = mode }
        if message.planBuild { facts["planBuild"] = true }
        if let task = message.task { facts["task"] = ["kind": task.kind.rawValue, "status": task.deleted ? "deleted" : task.status?.rawValue as Any] }
        if message.needsInput || message.request != nil { facts["wait"] = (wait ?? message.waitKind).rawValue }
        // The 0.11 events: a trigger, a model id and its source, the MCP server's name, a tool's name, the kind of
        // a denial, a batch's size. A teammate is reported as there being one, never by name.
        if let compaction = message.compaction { facts["compaction"] = compaction.rawValue }
        if let change = message.modelSwitch {
            facts["model"] = change.to
            facts["modelSource"] = change.source?.rawValue as Any
        }
        if let server = message.mcpServer { facts["mcpServer"] = server }
        if message.teammate != nil { facts["teammate"] = true }
        if let failure = message.toolFailure {
            facts["failedTool"] = failure.tool
            facts["interrupt"] = failure.interrupt
        }
        if let denial = message.denial {
            facts["deniedTool"] = denial.tool
            facts["denial"] = denial.kind.rawValue
        }
        if message.event == Hook.batchEvent { facts["batch"] = message.batchSize as Any }
        if message.worktree { facts["worktree"] = true }
        if message.truncated { facts["truncated"] = true }
        return facts
    }

    /// News for the collapsed notch (NotchNews): while the setting is on, the peek names it for four seconds when a
    /// collapsed strip can show it, and VoiceOver is told whether or not one can, since the listener has no other
    /// way to catch two words that come and go.
    /// The oracle records the peek going up and coming down with the reason and the session, never the project.
    func announce(_ news: NotchNews, now: Date = Date()) {
        guard prefs.notchNews, NotchNews.isDue(news, showing: peek, last: latestNews, now: now) else { return }
        latestNews = news
        // A request that opened the panel on its card, or a card the attention setting is opening it on (a glance,
        // or Open the panel), is already in front of the reader; words beside a notch the panel is growing out of
        // would only flash on the way. The announcement still goes: it is not drawn by the strip.
        if !panelOpenedForPrompt, attentionNotice == nil, canPeek() {
            if let showing = peek { Oracle.shared.emit("peek", Self.peekFacts(showing, action: "hidden")) }
            peek = news
            peekFading = false
            Oracle.shared.emit("peek", Self.peekFacts(news, action: "shown"))
            peekEnd?.cancel()
            peekEnd = Task { [weak self] in
                try? await Task.sleep(for: .seconds(self?.peekDuration(news) ?? NotchNews.shownFor))
                guard !Task.isCancelled else { return }
                self?.fadePeek()
            }
        }
        announceNews(news.words(hidesFigures: hidesFigures, title: peekTitle(news)))
    }

    /// Settings' Test in the notch: a sample finished turn put through `announce`, the path a hook's news takes, so
    /// the peek and the VoiceOver announcement are the real ones under the real settings. The session id
    /// is new each second, or a second press inside `NotchNews.repeatAfter` would be dropped as a repeat; it names
    /// no session, so a click on the peek opens the whole panel. Returns the line Settings shows under the button.
    func testNotchNews(now: Date = Date()) -> String {
        guard prefs.notchNews else { return L("Show news in the notch is off.") }
        let news = NotchNews(reason: .finished, sessionID: "notchmeter-test-\(Int(now.timeIntervalSince1970))", tool: .claude,
                             project: L("%@ test", AppInfo.name), at: now)
        announce(news, now: now)
        if peek == news { return L("Shown beside the notch.") }
        return L("The notch can't show it right now: it is open, hidden by a full-screen app, or busy with a waiting session.")
    }

    /// The title the peek may name `news`'s session by: its display title (the prompt's first line, Claude Code's
    /// session name or Cursor's chat name), only while titles are on and the screen is not shared; nil otherwise,
    /// and the peek falls back to the project.
    /// How long `news` stays across the notch: five seconds (a second more under Reduce Motion), or long enough to
    /// scroll a long name through (Marquee), up to seven. Timed for the narrowest strip on any screen, so a name
    /// that fits the window on one screen and not another is still read through where it scrolls.
    func peekDuration(_ news: NotchNews) -> TimeInterval {
        let base = NotchNews.shownFor(motionReduced: AccessibilityDisplay.shared.motionReduced)
        guard prefs.scrollsLongNames, let name = news.words(hidesFigures: hidesFigures, title: peekTitle(news)).name else { return base }
        let room = NSScreen.screens.map { NotchPeek.windowRoom(screen: $0.frame, notch: NotchController.notchRect(on: $0)).trailing }.min()
            ?? NotchPeek.builtIn.trailing
        return Marquee.shown(overflow: NotchPeekHalf.textWidth(name) - (room - 2 * NotchPeekHalf.padding), base: base, scrolls: true)
    }

    func peekTitle(_ news: NotchNews) -> String? {
        guard prefs.sessionTitles, !hidesFigures else { return nil }
        return sessions.sessions[news.sessionID]?.displayTitle ?? news.title
    }

    /// The peek's time ran out: its words fade where they stand (NotchCompactView.peekFadeOut) and only then leave
    /// the strip. Taken down at once, the halves went back to the readouts' widths under words still fading, and
    /// the words on the left were drawn for a fifth of a second from the notch's left edge across the camera
    /// housing, a long headline running out past its right edge into the name (2026-10-03).
    func fadePeek() {
        guard peek != nil, !peekFading else { return }
        peekFading = true
        peekEnd?.cancel()
        peekEnd = Task { [weak self] in
            try? await Task.sleep(for: .seconds(NotchCompactView.peekFadeOut))
            guard !Task.isCancelled else { return }
            self?.endPeek()
        }
    }

    /// Takes the peek down now: its fade ended, or it was clicked and the panel is opening on its session.
    func endPeek() {
        peekEnd?.cancel()
        peekEnd = nil
        peekFading = false
        guard let showing = peek else { return }
        peek = nil
        Oracle.shared.emit("peek", Self.peekFacts(showing, action: "hidden"))
    }

    /// What the oracle records for a peek: the reason, the session and the assistant, never the project; and
    /// `source` on news no hook sent (a Claude Cowork task's finish).
    nonisolated static func peekFacts(_ news: NotchNews, action: String) -> [String: Any] {
        var facts: [String: Any] = ["action": action, "reason": news.reason.rawValue, "session": news.sessionID, "tool": news.tool.rawValue]
        if news.source != .hook { facts["source"] = news.source.rawValue }
        return facts
    }

    /// The user's answer to the request `requestID`, from the panel (or the hold running out, as a pass): the
    /// reply line goes to the hook's socket (`Hook.Answer.line`), the request leaves the session, the wait notice
    /// comes down, and the oracle records what was decided and never what about. Nothing happens for an id the
    /// app is not showing: that is the whole of the security model, since the id is a nonce the hook generated
    /// and a decision reaches the socket from here alone.
    func decide(_ requestID: String, _ decision: Decision, now: Date = Date()) {
        let kind = sessions.pending(now: now).first { $0.request.id == requestID }?.request.kindName
        let reply = pendingReplies.removeValue(forKey: requestID)
        promptHolds.removeValue(forKey: requestID)?.cancel()
        guard reply != nil || kind != nil else { return }
        // A line the socket could not take whole (the hook process went away between the worker's last look at
        // it and now) is a decision the assistant will never see: it is recorded as lost, and the session is left
        // waiting as for a pass, because the terminal is asking or has moved on, not acting on this.
        let delivered = reply.map { $0.answer(Hook.Answer.line(for: decision)) } ?? true
        let behavior = delivered ? decision.behavior : "lost"
        if delivered, decision != .pass, prefs.firstAnswerAt == nil { prefs.firstAnswerAt = now }
        let session = sessions.resolve(requestID: requestID, resumes: delivered && decision != .pass, now: now)
        log.info("decision \(behavior, privacy: .public) for a \(kind ?? "gone", privacy: .public) request")
        Oracle.shared.emit("decision", Self.decisionFields(request: requestID, kind: kind, behavior: behavior, session: session?.id,
                                                           asksRule: delivered && decision.addsRule))
        if let session { withdrawWaiting([session.id]) }
        unfoldedSuggestions.remove(requestID)
        applyAwake()
        armSignalRelease(now: now)
        promptEnded(requestID)
    }

    /// The oracle's `decision` fields. An allow also says whether the app asked for one of the assistant's
    /// suggested rules (*Allow always*), as `ruleRequested`, and never which rule: the rule is a command's text,
    /// which the oracle does not carry. Asked, not added: the hook can still settle for a plain allow (an index
    /// out of range, an entry it will not echo, a payload it cannot read), and the app never sees what it printed.
    nonisolated static func decisionFields(request: String, kind: String?, behavior: String, session: String?, asksRule: Bool) -> [String: Any] {
        var fields: [String: Any] = ["request": request, "kind": kind as Any, "behavior": behavior, "session": session as Any]
        if behavior == "allow" { fields["ruleRequested"] = asksRule }
        return fields
    }

    /// The hook process behind `requestID` went away before the app answered (the socket's worker saw its
    /// connection go: the vendor cancelled the command, the turn was interrupted, an out-of-date entry's five
    /// seconds ran out): the card comes down, the hold is dropped and the session is left waiting, as after a
    /// pass, because the terminal is asking or has already gone on. Nothing for an id no longer parked.
    private func requestPeerGone(_ requestID: String, now: Date = Date()) {
        guard pendingReplies.removeValue(forKey: requestID) != nil else { return }
        let kind = sessions.pending(now: now).first { $0.request.id == requestID }?.request.kindName
        promptHolds.removeValue(forKey: requestID)?.cancel()
        let session = sessions.resolve(requestID: requestID, resumes: false, now: now)
        log.info("decision gone for a \(kind ?? "gone", privacy: .public) request: its hook went away unanswered")
        Oracle.shared.emit("decision", ["request": requestID, "kind": kind as Any, "behavior": "gone", "session": session?.id as Any])
        unfoldedSuggestions.remove(requestID)
        armSignalRelease(now: now)
        promptEnded(requestID)
    }

    /// A request that ended without the app deciding it: its parked reply is released with nothing, so the
    /// terminal asks, and the panel is told.
    private func endRequest(_ requestID: String) {
        pendingReplies.removeValue(forKey: requestID)?.answer(nil)
        promptHolds.removeValue(forKey: requestID)?.cancel()
        unfoldedSuggestions.remove(requestID)
        promptEnded(requestID)
    }

    /// Starts the app-side hold on a request: after `promptHoldSeconds` it is passed back to the terminal, well
    /// inside the socket's cap and the entries' timeouts.
    private func holdPrompt(_ requestID: String) {
        promptHolds[requestID]?.cancel()
        let seconds = TimeInterval(prefs.promptHoldSeconds)
        promptHolds[requestID] = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled else { return }
            self?.decide(requestID, .pass)
        }
    }

    /// The status line's windows replace the endpoint's for as long as they keep arriving; the context fill and the
    /// session cost go to the Claude card.
    func statuslineReceived(_ message: Statusline.Message, now: Date = Date()) {
        // The figures, never the session's name: it is a title the user typed or Claude Code wrote.
        Oracle.shared.emit("statusline", ["context": message.contextUsed.map(Oracle.fraction) as Any, "windows": message.windows.map(\.id),
                                          "session": message.sessionID as Any, "model": message.model as Any, "branch": message.branch as Any,
                                          "cacheMisses": message.promptCache?.misses as Any])
        // A line from another login's session is about that login: its windows, its context and its cost all stay off
        // the tool's own card, whether the login is on or off.
        let account = noteAccount(message.account, of: .claude, now: now)
        if account == nil { statusline = message }
        lastHook[.claude] = now
        lastActivity[.claude] = now
        // The session's name is shown under the same setting as the prompt title (hookReceived drops that one), and
        // the session itself only while Claude Code's sessions are read: a status line would otherwise put back
        // the row that switch took away. The windows below are the meter's, and are taken either way.
        if prefs.readsSessions(of: .claude) {
            sessions.statusline(sessionID: message.sessionID, project: message.project, branch: message.branch, prURL: message.prURL,
                                model: message.model, sessionName: prefs.sessionTitles ? message.sessionName : nil,
                                linesAdded: message.linesAdded, linesRemoved: message.linesRemoved,
                                promptCache: message.promptCache, contextUsed: message.contextUsed, now: now)
        }
        guard isShown(.claude) else { return }
        if let account {
            statuslineReceived(message, for: account, now: now)
            return
        }
        if let reading = statuslineReading(now: now) {
            adopt(reading, now: now)
        }
        reschedule()
    }

    private func initialStatus(for tool: ToolID, cached: UsageReading?) -> ToolStatus {
        guard isInstalled(tool) else { return .notInstalled }
        guard prefs.enabledTools.contains(tool) else { return .off }
        if let cached { return .ready(cached) }
        return .waiting
    }
}

// MARK: The other logins (ToolAccounts)

/// What the store keeps of one account's reads beside its status: the provider, when it was last read, and the wait
/// a failure earned it. One each, so that a vendor's Retry-After for one login never holds back another's.
struct AccountRead {
    /// Told apart from the one an account had before it was taken away and added again.
    let slot = UUID()
    var provider: any UsageProvider
    var last: Date?
    var backoff: TimeInterval = 0
    var inflight: Task<Void, Never>?
    /// When this login's own files last changed, or its hook or status line last spoke.
    var activity: Date?
    var hook: Date?
    var sampled: Date?
    /// The newest status line of this login's sessions.
    var statusline: Statusline.Message?
}

extension UsageStore {
    /// The accounts whose tool is on and which are on themselves.
    var meteredAccounts: [ToolAccount] {
        accounts.filter(isMetered)
    }

    func meteredAccounts(of tool: ToolID) -> [ToolAccount] {
        meteredAccounts.filter { $0.tool == tool }
    }

    func isMetered(_ account: ToolAccount) -> Bool {
        accounts.contains(account) && prefs.enabledTools.contains(account.tool) && !prefs.accounts.off.contains(account.id)
    }

    /// What the account is called on screen. While figures are kept off a shared screen so is the name, which may be
    /// an employer's or a client's.
    func name(of account: ToolAccount) -> String {
        hidesFigures ? L("Other login") : prefs.accounts.name(of: account)
    }

    func status(of account: ToolAccount) -> ToolStatus {
        accountStatuses[account.id] ?? .waiting
    }

    /// The account's reading under its tool, each window marked and named as the account's.
    func tagged(_ reading: UsageReading, of account: ToolAccount) -> UsageReading {
        AccountWindows.tagged(reading, account: account.id, name: name(of: account))
    }

    /// Every metered account's reading, tagged, whatever state it is in.
    private var accountReadings: [UsageReading] {
        meteredAccounts.compactMap { account in accountStatuses[account.id]?.reading.map { tagged($0, of: account) } }
    }

    /// The accounts the Advisor and the notices may steer by, under the rule `readyReadings` keeps for the tools.
    private var readyAccounts: [Advisor.Account] {
        meteredAccounts.compactMap { account in
            guard isShown(account.tool), let reading = Self.steering(status(of: account)) else { return nil }
            return Advisor.Account(id: account.id, name: name(of: account), reading: reading, tagged: tagged(reading, of: account))
        }
    }

    private static func steering(_ status: ToolStatus) -> UsageReading? {
        switch status {
        case .ready(let reading): reading
        case .rateLimited(_, let cached): cached
        default: nil
        }
    }

    /// The tool's reading as the rings may draw it: its own windows, then every other login's. The readout has one
    /// state, the tool's own, so an account that has stopped answering is offered with no figure; its card section
    /// keeps the last one and says how old it is. With no other login this is the tool's own reading, untouched.
    func ringReading(_ tool: ToolID) -> UsageReading? {
        let own = status(tool).reading
        let others = meteredAccounts(of: tool).flatMap { account -> [LimitWindow] in
            guard let reading = accountStatuses[account.id]?.reading else { return [] }
            let windows = tagged(reading, of: account).windows
            return Self.steering(status(of: account)) == nil ? windows.map { $0.withoutFigure() } : windows
        }
        guard !others.isEmpty else { return own }
        guard let own else { return UsageReading(tool: tool, windows: others, plan: nil, fetchedAt: Date(), observedAt: nil) }
        return own.with(windows: own.windows + others)
    }

    /// A window the Hide boxes list, and the reading of the login it was found in, whose last window stays shown.
    struct HideChoice: Identifiable {
        let window: LimitWindow
        let reading: UsageReading
        var id: String { window.id }
    }

    /// What the Hide boxes list: the tool's own windows, then any that only another login has. A window hidden for
    /// the tool is hidden for each of its logins, so it is listed once, under the vendor's name for it.
    func hideChoices(_ tool: ToolID) -> [HideChoice] {
        var seen: Set<String> = []
        let readings = [status(tool).reading].compactMap { $0 } + meteredAccounts(of: tool).compactMap { status(of: $0).reading }
        return readings.flatMap { reading in reading.windows.filter { seen.insert($0.id).inserted }.map { HideChoice(window: $0, reading: reading) } }
    }

    /// The state a readout is drawn in. The tool's own, with the other logins' windows in its reading; and where the
    /// tool's own login has nothing to draw and nothing wrong with it, that of the logins that do.
    func ringStatus(_ tool: ToolID) -> ToolStatus {
        let own = status(tool)
        guard !meteredAccounts(of: tool).isEmpty, let reading = ringReading(tool) else { return own }
        switch own {
        case .ready, .notInstalled, .waiting, .idle: return .ready(reading)
        case .off: return own
        case .needsAttention(let message, _): return .needsAttention(message, cached: reading)
        case .failed(let message, _): return .failed(message, cached: reading)
        case .offline: return .offline(cached: reading)
        case .rateLimited(let message, _): return .rateLimited(message, cached: reading)
        case .loginIdle(let message, _): return .loginIdle(message, cached: reading)
        }
    }

    var accountReports: [UsageReport.Account] {
        meteredAccounts.map { UsageReport.Account(tool: $0.tool, id: $0.id, name: name(of: $0), status: status(of: $0)) }
    }

    /// Looks for the other logins again: at launch, on a Refresh, and when their list is on screen in Settings. Off
    /// the main thread, since it lists the home folder and asks the Keychain whether items exist.
    func findAccounts() async {
        guard let accountFinder else { return }
        let settings = prefs.accounts
        accountScan += 1
        let scan = accountScan
        let found = await Task.detached(priority: .utility) { accountFinder.find(settings) }.value
        // One that began before a folder was taken away would bring it back.
        guard scan == accountScan else { return }
        setAccounts(found)
    }

    func setAccounts(_ found: [ToolAccount]) {
        guard found != accounts else { return }
        let gone = accounts.filter { old in !found.contains { $0.id == old.id } }
        let new = found.filter { account in !accounts.contains { $0.id == account.id } }
        for account in gone { forgetReading(of: account) }
        accounts = found
        let cached = accountCache.load()
        for account in new {
            guard let provider = accountProvider(account) else { continue }
            accountReads[account.id] = AccountRead(provider: provider)
            guard isMetered(account) else { continue }
            accountStatuses[account.id] = cached[account.id].map { .ready($0) } ?? .waiting
            // A tool with only other logins was not on this Mac as far as `start` could tell.
            if started, loops[account.tool] == nil, isShown(account.tool) { startLoop(account.tool) }
            if started { Task { await refresh(account, force: true) } }
        }
    }

    func setEnabled(_ account: ToolAccount, _ enabled: Bool) {
        if enabled {
            prefs.accounts.off.remove(account.id)
            guard isMetered(account) else { return }
            accountStatuses[account.id] = .waiting
            Task { await refresh(account, force: true, interactive: true) }
        } else {
            prefs.accounts.off.insert(account.id)
            forgetReading(of: account)
        }
    }

    /// The name as it is being typed, spaces and all (AccountSettings.name trims it); emptied, the folder's own.
    func rename(_ account: ToolAccount, to name: String) {
        prefs.accounts.names[account.id] = name.isEmpty ? nil : String(name.prefix(40))
    }

    func addAccount(_ tool: ToolID, folder: String) async {
        let account = ToolAccount(tool: tool, folder: folder, added: true)
        guard accountFinder?.isOwn(account) != true, !(prefs.accounts.folders[tool.rawValue] ?? []).contains(account.folder) else { return }
        prefs.accounts.folders[tool.rawValue, default: []].append(account.folder)
        await findAccounts()
    }

    /// Takes back a folder the user added. One that is also found by its name stays in the list, as found.
    func removeAccount(_ account: ToolAccount) async {
        let left = (prefs.accounts.folders[account.tool.rawValue] ?? []).filter { $0 != account.folder }
        prefs.accounts.folders[account.tool.rawValue] = left.isEmpty ? nil : left
        await findAccounts()
    }

    /// Everything held of an account's meter, for one switched off, taken away or of a tool switched off: the status,
    /// the cached reading, and its watched resets with the notices they would have withdrawn (`dropWatches`). The
    /// drain log's rows stay, as a tool's do.
    private func forgetReading(of account: ToolAccount) {
        accountStatuses[account.id] = nil
        accountCache.store(nil, for: account.id)
        accountReads[account.id]?.statusline = nil
        accountReads[account.id]?.backoff = 0
        let prefix = AccountWindows.id("", account: account.id)
        dropWatches { $0.tool == account.tool && $0.window.id.hasPrefix(prefix) }
    }

    /// The account a hook's or a status line's tag names, its activity noted; nil for a session of the tool's own
    /// login and for a tag nothing on this Mac answers to, which is read as it was before there were tags.
    private func noteAccount(_ tag: String?, of tool: ToolID, now: Date) -> ToolAccount? {
        guard let tag, let account = accounts.first(where: { $0.id == tag && $0.tool == tool }) else { return nil }
        accountReads[tag]?.activity = now
        accountReads[tag]?.hook = now
        return account
    }

    /// The status line's windows stand in for the endpoint's here as they do for the tool's own login.
    private func statuslineReceived(_ message: Statusline.Message, for account: ToolAccount, now: Date) {
        accountReads[account.id]?.statusline = message
        guard isMetered(account), message.standsIn(at: now) else { return }
        let base = accountStatuses[account.id]?.reading ?? UsageReading(tool: account.tool, windows: [], plan: nil, fetchedAt: now, observedAt: nil)
        adopt(base.replacing(windows: message.windows, fetchedAt: message.receivedAt), of: account, now: now)
    }

    /// Reads every account that is due. The clock is the thirty-second reset timer rather than a loop each: the
    /// cadence is the tool's own (PollingPolicy, five minutes and slower when idle, on battery or used up), and half
    /// a minute's grain on it costs nothing. The reads are started and not waited for: a vendor slow to answer for one
    /// login must hold up neither the next login's read nor the timer's resets and reminders. One at a time per
    /// login is `inflight`'s to keep.
    func pollAccounts(now: Date = Date()) async {
        for account in meteredAccounts {
            await sampleActivity(of: account, now: now)
            if accountDue(account, now: now) { Task { await refresh(account, force: true) } }
        }
    }

    private func sampleActivity(of account: ToolAccount, now: Date) async {
        guard let read = accountReads[account.id], read.sampled.map({ now.timeIntervalSince($0) >= 60 }) ?? true else { return }
        accountReads[account.id]?.sampled = now
        let folder = URL(fileURLWithPath: account.folder)
        let seen = await Task.detached(priority: .utility) { () -> Date? in
            account.tool == .claude ? AgentActivity.newestClaude(projects: folder.appendingPathComponent("projects"))
                : AgentActivity.newestCodex(sessions: folder.appendingPathComponent("sessions"), now: now)
        }.value
        if let seen, seen > accountReads[account.id]?.activity ?? .distantPast { accountReads[account.id]?.activity = seen }
    }

    /// Whether the account's next read is due, by the tool's own rules asked with this login's activity and figures.
    func accountDue(_ account: ToolAccount, now: Date = Date()) -> Bool {
        guard isMetered(account), let read = accountReads[account.id], read.inflight == nil else { return false }
        if account.tool == .claude, !prefs.pollClaudeEndpoint { return false }
        let reading = accountStatuses[account.id]?.reading
        var inputs = pollingInputs(for: account.tool, base: read.provider.refreshInterval, now: now)
        inputs.minutesSinceLastAgentActivity = read.activity.map { now.timeIntervalSince($0) / 60 }
        inputs.hookNudge = read.hook.map { now.timeIntervalSince($0) < PollingPolicy.idleAfter } ?? false
        let main = reading.flatMap(Advisor.mainWindow)
        inputs.exhaustedUntil = main.flatMap { ($0.usedFraction ?? 0) >= 1 ? $0.resetsAt : nil }
        guard case .after(let interval) = PollingPolicy.decide(inputs) else { return false }
        if read.statusline?.standsIn(at: now) == true { return !statuslineSuffices(for: account, now: now) }
        guard let last = read.last else { return true }
        // A window that has reset since the last read is read at once, as a tool's own reset timer does.
        let passed = reading?.windows.contains { window in
            guard window.usedFraction != nil, let resetsAt = window.resetsAt?.addingTimeInterval(Self.resetRefreshDelay) else { return false }
            return resetsAt > last && resetsAt <= now
        } ?? false
        return now >= last.addingTimeInterval((passed ? 60 : interval) + read.backoff)
    }

    /// A fresh status line has this login's windows and the endpoint nothing due to add to them
    /// (PollingPolicy.endpointDue): the endpoint is left alone, as it is for the tool's own login.
    private func statuslineSuffices(for account: ToolAccount, now: Date) -> Bool {
        guard let read = accountReads[account.id], let line = read.statusline, line.standsIn(at: now) else { return false }
        return !(PollingPolicy.endpointDue(besideStatusline: line.windows, reading: accountStatuses[account.id]?.reading, lastEndpointRead: read.last,
                                           lastReadFailed: read.backoff > 0, now: now).map { $0 <= now } ?? false)
    }

    /// The card's Refresh: the tool's own login, then the others.
    func refreshLogins(of tool: ToolID) async {
        await refresh(tool, force: true, interactive: true)
        await findAccounts()
        for account in meteredAccounts(of: tool) { await refresh(account, force: true, interactive: true) }
    }

    /// One read of one account, under the rules `refresh(_:force:interactive:)` keeps for a tool: an unforced read at
    /// most once a minute, one read at a time, a read the user asked for waits its turn rather than being lost, and any
    /// other leaves the endpoint alone while the status line reports, whether a timer or a hook asked for it.
    func refresh(_ account: ToolAccount, force: Bool = false, interactive: Bool = false) async {
        guard isMetered(account), var read = accountReads[account.id] else { return }
        if !force, let last = read.last, Date().timeIntervalSince(last) < 60 { return }
        if let running = read.inflight {
            guard interactive else { return }
            await running.value
            guard let current = accountReads[account.id], current.inflight == nil, isMetered(account) else { return }
            read = current
        }
        if !interactive, statuslineSuffices(for: account, now: Date()) { return }
        guard account.tool != .claude || prefs.pollClaudeEndpoint else {
            if accountStatuses[account.id]?.reading == nil {
                accountStatuses[account.id] = .idle(L("Claude's usage endpoint is not polled; install the status line and run a turn for a reading"))
            }
            return
        }
        let (provider, slot) = (read.provider, read.slot)
        let task = Task { await self.read(account, from: provider, slot: slot, interactive: interactive) }
        accountReads[account.id]?.inflight = task
        await task.value
    }

    /// `slot` is the account's as it was when the read began. One taken away and added again since has another, and
    /// the old read then has no say in it: not its answer, nor whether a read is under way.
    private func read(_ account: ToolAccount, from provider: any UsageProvider, slot: UUID, interactive: Bool) async {
        guard accountReads[account.id]?.slot == slot else { return }
        defer { if accountReads[account.id]?.slot == slot { accountReads[account.id]?.inflight = nil } }
        accountReads[account.id]?.last = Date()
        let outcome: Result<UsageReading, any Error>
        do { outcome = .success(try await provider.fetch(interactive: interactive)) } catch { outcome = .failure(error) }
        // Switched off, or its folder gone, while the read was out: the answer is dropped (see `read(_:from:interactive:)`).
        guard isMetered(account), accountReads[account.id]?.slot == slot else { return }
        let cached = accountStatuses[account.id]?.reading
        let line = accountReads[account.id]?.statusline.flatMap { $0.standsIn(at: Date()) ? $0 : nil }
        // The id and never the name or the folder: the log is what a bug report carries.
        let label = "\(account.tool.rawValue) account \(account.id)"
        switch outcome {
        case .success(let reading):
            log.info("\(label, privacy: .public) usage -> \(Probe.describe(reading), privacy: .public)")
            accountReads[account.id]?.backoff = 0
            adopt(line.map { reading.replacing(windows: $0.windows, fetchedAt: $0.receivedAt) } ?? reading, of: account)
        case .failure(let error):
            let known = (error as? ProviderError) ?? ProviderError.offline(from: error)
            log.error("\(label, privacy: .public) failed: \(known?.message ?? error.localizedDescription, privacy: .public)")
            let previous = accountReads[account.id]?.backoff
            accountReads[account.id]?.backoff = Self.backoff(after: known ?? .unavailable(error.localizedDescription), previous: previous.flatMap { $0 > 0 ? $0 : nil })
            // A fresh status line's windows are still good beside a read that failed.
            guard line == nil else { return }
            accountStatuses[account.id] = known.map { ToolStatus($0, cached: cached) } ?? .failed(error.localizedDescription, cached: cached)
        }
    }

    /// An account's good reading: on screen, cached, logged for the drain, paced, watched and checked for notices the
    /// way `adopt` treats a tool's own, through the same code and under the account's own window ids. What it leaves
    /// out is what is the tool's alone: the extra-usage notice, which keeps one memory, and the settling of ring
    /// picks made before there were accounts.
    private func adopt(_ reading: UsageReading, of account: ToolAccount, now: Date = Date()) {
        accountStatuses[account.id] = .ready(reading)
        accountCache.store(reading, for: account.id)
        lastUpdated = now
        let named = tagged(reading, of: account)
        recordDrain(named, now: now)
        let paced = RecentPace.apply(named, samples: drainSamples, now: now)
        if paced != named {
            let windows = zip(reading.windows, paced.windows).map { $0.pacing(at: $1.recentRate) }
            accountStatuses[account.id] = .ready(reading.with(windows: windows))
        }
        watch(paced, now: now)
        evaluateAlerts(now: now)
        writeReportIfDue(now: now)
    }
}

// MARK: Cursor's own cards (CursorAccessibility)

extension UsageStore {
    /// Whether the app reads Cursor's windows: *Mirror Cursor's cards* on, Cursor's sessions read, the permission
    /// granted, someone at the screen, and a Cursor chat on this Mac in a turn. A card that holds a turn can only
    /// be on screen during one, and a read is a few thousand messages to Cursor's main thread (0.4 s for the two
    /// windows of a small chat on Cursor 3.23.12), so an idle chat's row costs nothing however long it stays.
    var cursorWatchWanted: Bool {
        prefs.cursorControl && prefs.readsSessions(of: .cursor) && !sessionInactive && !screenLocked && cursorUI.trusted
            && sessions.all.contains { $0.tool == .cursor && $0.host == nil && ($0.isWorking || $0.isWaiting) }
    }

    /// One read of Cursor's windows a second while wanted, off the main actor; nothing at all otherwise. A spell
    /// of reads hands Cursor's accessibility tree back when it ends (releaseCursorTreeIfIdle), not after each
    /// read: that once-a-second toggle is Screen Reader Optimized coming and going. The same loop looks at each
    /// followed plan file's date, whatever the setting (refreshChangedCursorPlans).
    func startCursorWatch() {
        cursorWatch?.cancel()
        cursorWatch = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.advanceCursorWatch()
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    /// One pass of the Cursor watch, so a test can run it without the sleep. While a chat is in a turn the tree
    /// stays up. When none is, and nothing is mid-press or mid-scan, it is handed back.
    func advanceCursorWatch(now: Date = Date()) async {
        refreshChangedCursorPlans()
        await readCursorQuestions()
        if cursorWatchWanted {
            guard cursorReadDue(now: now) else { return }
            lastCursorRead = now
            await readCursorCards()
        } else {
            lastCursorRead = nil
            if !cursorCards.isEmpty { cursorCardsSeen([]) }
            releaseCursorTreeIfIdle()
        }
    }

    /// How often the watch reads Cursor's windows, from the chats in a turn. A read is a few thousand messages to
    /// Cursor's main thread, so it is spent where a card can be. Every pass while a card is on a row (so one that
    /// goes is taken down) or a chat is waiting. None while every chat in a turn is still hearing from Cursor: a
    /// card holds the turn, so the chat it holds goes quiet first (cursorRefreshQuiet). Once one has, every pass
    /// at first, then less often the longer it stays quiet: a long tool run or a chat whose stop never came is not
    /// a card, and a card that comes later follows an event of its own, which puts the reads back to every pass.
    nonisolated static let cursorReadBackoff: [(quiet: TimeInterval, every: TimeInterval)] = [(30, 1), (120, 3)]
    nonisolated static let cursorReadSlowest: TimeInterval = 10

    func cursorReadInterval(now: Date = Date()) -> TimeInterval? {
        let inTurn = sessions.all.filter { $0.tool == .cursor && $0.host == nil && ($0.isWorking || $0.isWaiting) }
        if !cursorCards.isEmpty || inTurn.contains(where: \.isWaiting) { return 0 }
        // The chat that went quiet last sets the pace: one left behind long ago must not slow the read for another's new card.
        let quiets = inTurn.map { now.timeIntervalSince($0.lastEvent) }.filter { $0 >= Self.cursorRefreshQuiet }
        guard let quiet = quiets.min() else { return nil }
        return Self.cursorReadBackoff.first { quiet < $0.quiet }?.every ?? Self.cursorReadSlowest
    }

    /// Whether this pass of the watch reads Cursor's windows (cursorReadInterval). The loop sleeps a second after
    /// each pass, so a little under the interval counts as due.
    func cursorReadDue(now: Date = Date()) -> Bool {
        guard let every = cursorReadInterval(now: now) else { return false }
        guard let last = lastCursorRead else { return true }
        return now.timeIntervalSince(last) >= every - 0.25
    }

    /// One read of Cursor's windows, off the main actor, put on the rows. Not while a button is being pressed: the
    /// press reads the window itself and settles its card, a read beside it competes for Cursor's main thread, and
    /// one that was out while a press began or ended saw the window as it was before, so it is dropped rather than
    /// putting back a card the press has just seen go.
    func readCursorCards() async {
        guard cursorPressing.isEmpty else { return }
        let count = cursorPressCount
        let ui = cursorUI
        cursorTreeAsked = true
        let refresh = cursorRefreshWanted()
        let read = await Task.detached(priority: .utility) { ui.read(refresh: refresh) }.value
        guard count == cursorPressCount else { return }
        if read.whole {
            cursorShortReads = 0
        } else {
            cursorShortReads += 1
            guard cursorShortReads >= Self.cursorShortReadLimit else { return }
        }
        cursorCardsSeen(read.cards)
    }

    /// Whether a read of Cursor's windows asks Cursor to bring their trees up to date (LiveCursorUI.refresh says
    /// what is known of when that is needed: not for a window behind another, perhaps for one that is minimised
    /// or a hidden Cursor's). A chat in a turn that is hearing from Cursor is working, and its card is not what is
    /// wanted; one that has gone quiet, or is already waiting on a card, may be held by a card its window has not
    /// said, and then Cursor is asked, once a read, for as long as it stays quiet.
    func cursorRefreshWanted(now: Date = Date()) -> Bool {
        sessions.all.contains { session in
            session.tool == .cursor && session.host == nil && (session.isWorking || session.isWaiting)
                && now.timeIntervalSince(session.lastEvent) >= Self.cursorRefreshQuiet
        }
    }

    /// Hands Cursor's tree back once a spell of reading is over: no chat in a turn, no press still using the
    /// elements its read saw, and no plan scan still walking the windows. A press comes first (`press`, `pick`,
    /// `answer`), then this. Also on quit, through `releaseCursorTree`, which does not wait for the spell to end.
    func releaseCursorTreeIfIdle() {
        guard !cursorWatchWanted, cursorPressing.isEmpty, !cursorPlanScanning else { return }
        releaseCursorTree()
    }

    /// Tells Cursor the app has stopped reading its windows, once per spell of reading; also on quit.
    func releaseCursorTree() {
        guard cursorTreeAsked else { return }
        cursorTreeAsked = false
        let ui = cursorUI
        Task.detached(priority: .utility) { ui.release() }
    }

    /// The cards a read found that hold a turn, put on their sessions' rows: the session's wait lights at once
    /// (SessionTracker.cursorCardShown) and the card's going ends it. A plan card waits for nobody and its buttons
    /// are the row's own View Plan and Build, which read the plan from its file, so it is not put on a row; Build
    /// finds it with a read of its own (cursorPlanAction).
    func cursorCardsSeen(_ cards: [CursorCard], now: Date = Date()) {
        cursorWindowCards = cards
        var bySession: [String: [CursorCard]] = [:]
        var owners: [String: String] = [:]
        // Forgotten once the card has gone, not on a read that came back with nothing at all: a read Cursor did not
        // answer in time is empty too, and the card it missed must not be looked up again.
        if !cards.isEmpty {
            cursorCardNamesTried.formIntersection(cards.map(\.id))
            cursorCardsShownOnly.formIntersection(cards.map(\.id) + cursorAsked.values.map(\.id))
        }
        // By the clock, as the answers were: a read's own time is a test's to choose. An answered question stays
        // remembered for as long as a window goes on drawing it, and a while after.
        for index in cursorAnswered.indices where cards.contains(where: { CursorQuestions.same(window: $0, database: cursorAnswered[index].card) }) {
            cursorAnswered[index].drawn = Date()
        }
        cursorAnswered.removeAll { Date().timeIntervalSince($0.drawn) > cursorAnsweredLife }
        for card in cards where card.blocksTurn {
            // A question the database also holds is shown as the database has it, on the chat the database names:
            // that is certain where the window's title and the chats' last events are a guess (two chats in a
            // turn in one workspace), and it is the card that can be answered wherever the window is. One that
            // is being answered from the notch, or was, is not shown again from a window that still draws it.
            if card.kind == .question,
               cursorAsked.contains(where: { sessions.sessions[$0.key] != nil && CursorQuestions.same(window: card, database: $0.value) })
                || cursorAnswering.values.contains(where: { CursorQuestions.same(window: card, database: $0) })
                || cursorAnswered.contains(where: { CursorQuestions.same(window: card, database: $0.card) }) {
                continue
            }
            let card = cursorCardsShownOnly.contains(card.id) ? card.shownOnly : card
            let kept = cursorCardOwners[card.id].flatMap { sessions.sessions[$0] == nil ? nil : $0 }
            // A card whose window names its chat waits a moment for Cursor's own chat names when several chats
            // could own it: a card stays on the row it is first put on, so the first row has to be the right one.
            if kept == nil, awaitsChatNames(card) { continue }
            guard let id = kept ?? CursorCards.session(for: card, among: sessions.all) else { continue }
            owners[card.id] = id
            bySession[id, default: []].append(card)
        }
        cursorCardOwners = owners
        let before = cursorCards
        // A question read from Cursor's database goes on its chat's row, wherever the window is: a card in one
        // that is minimised, or in a hidden Cursor, is not there to read.
        // It is the chat's question, so a question card the window's title put on the same row is not shown
        // beside it (the same one read less surely, or another chat's). Until the database has a question, the
        // window's card is what there is; when that card leaves the window, the database is read again at once
        // to learn whether the question was answered or its window put away, and the wait is one wait either
        // way. One sent from the notch is known to be answered: a database read begun before it was sent, which
        // may still say it is waiting, does not put it back.
        for (id, list) in before where list.contains(where: { $0.kind == .question && !$0.fromDatabase }) {
            if !(bySession[id]?.contains { $0.kind == .question } ?? false) { cursorAskedRead = .distantPast }
        }
        for (id, card) in cursorAsked where sessions.sessions[id] != nil {
            // The question that was sent waits out the grace; another the chat has asked since does not.
            if let sent = cursorQuestionSent[id], cursorQuestionSentCards[id] ?? card.id == card.id,
               cursorAskedAt <= sent.addingTimeInterval(Self.cursorSentGrace) { continue }
            bySession[id]?.removeAll { $0.kind == .question }
            bySession[id, default: []].append(cursorCardsShownOnly.contains(card.id) ? card.shownOnly : card)
        }
        guard bySession != before else { return }
        cursorCards = bySession
        var tracker = sessions
        var started: [(AgentSession, CursorCard)] = []
        var ended: [String] = []
        for (id, list) in bySession {
            guard let card = list.first, before[id] == nil else { continue }
            if let session = tracker.cursorCardShown(id, now: now) { started.append((session, card)) }
        }
        for id in before.keys where bySession[id] == nil {
            if tracker.cursorCardGone(id, now: now) { ended.append(id) }
        }
        if tracker != sessions {
            sessions = tracker
            applyAwake()
        }
        withdrawWaiting(ended)
        // A card that left a moment ago and is back is the same card (cursorCardFlicker): the wait is a wait again,
        // and the panel is not opened on it a second time, least of all after it was closed by hand.
        cursorCardLeft = cursorCardLeft.filter { now.timeIntervalSince($0.value) < Self.cursorCardFlicker }
        let fresh = started.filter { cursorCardLeft[$0.1.id] == nil }.map(\.0)
        for (id, list) in before where bySession[id] == nil { for card in list { cursorCardLeft[card.id] = now } }
        let gone = before.keys.filter { bySession[$0] == nil }
        // Before the notices below, so a panel this opens on the card is already open when the attention setting
        // is asked what to do about the wait, as a request's is.
        if !fresh.isEmpty || !gone.isEmpty {
            cursorCardsLeaving = before.filter { gone.contains($0.key) }
            cursorCardsChanged(fresh, gone)
            cursorCardsLeaving = [:]
        }
        for (session, card) in started {
            log.notice("cursor card \(card.kind.rawValue, privacy: .public) from Cursor's \(card.fromDatabase ? "database" : "window", privacy: .public)")
            Oracle.shared.emit("session", ["action": "cursorCard", "session": session.id, "kind": card.kind.rawValue, "options": card.options.count,
                                           "read": card.fromDatabase ? "database" : "window"])
            if prefs.notifyWaiting, prefs.notifiesSessions(of: .cursor) {
                deliverSessionEvent(.waiting(blocking: true, kind: card.kind == .run ? .permission : .question), session)
            }
        }
    }

    /// Whether a waiting question is looked for in Cursor's database at all: *Mirror Cursor's cards* on and
    /// Cursor's sessions read. Not the Accessibility permission: this reads a file, and a question it finds is
    /// shown where the window cannot be read at all.
    var cursorQuestionsWanted: Bool {
        prefs.cursorControl && prefs.readsSessions(of: .cursor)
    }

    /// One look in Cursor's database for the question each live Cursor chat on this Mac is waiting on, off the
    /// main actor, put on the rows (CursorQuestions says what is read, for which chats and how often). Nothing is
    /// read while the screen is locked or another user is at the Mac, as nothing of Cursor's windows is; what
    /// was on the rows stays, since a question asked before the lock is still asked after it, and the first read
    /// afterwards is for every Cursor chat, so one asked meanwhile is found.
    @discardableResult
    func readCursorQuestions(now: Date = Date()) async -> Bool {
        guard cursorQuestionsWanted else {
            cursorAskedCatchUp = true
            cursorQuestionsSeen([:], readAt: now)
            return false
        }
        guard !sessionInactive, !screenLocked else {
            cursorAskedCatchUp = true
            return false
        }
        // A chat that has left the panel takes its question with it.
        if cursorAsked.keys.contains(where: { sessions.sessions[$0] == nil }) {
            cursorAsked = cursorAsked.filter { sessions.sessions[$0.key] != nil }
        }
        let read: (@Sendable (Set<String>) -> [String: CursorAsked]?)
        if let reader = cursorQuestionReader {
            read = reader
        } else if let database = (providers[.cursor] as? CursorProvider)?.stateDatabase {
            read = { CursorQuestions.read(ids: $0, database: database) }
        } else {
            return false
        }
        let ids = CursorQuestions.reads(sessions.all, shown: Set(cursorAsked.keys), catchUp: cursorAskedCatchUp, last: cursorAskedRead, now: now)
        guard !ids.isEmpty else { return false }
        cursorAskedRead = now
        let wanted = Set(ids.values)
        // A read that failed says nothing of any chat: what is on the rows stays until one succeeds.
        guard let found = await Task.detached(priority: .utility, operation: { read(wanted) }).value else { return false }
        cursorAskedCatchUp = false
        var asked: [String: CursorAsked] = [:]
        for (key, id) in ids {
            if let question = found[id] { asked[key] = question }
        }
        cursorQuestionsSeen(asked, readAt: now)
        return true
    }

    /// The questions a read of Cursor's database found, by session, put beside what its windows last showed.
    /// `readAt` is when the read began: what it found is no newer than that.
    func cursorQuestionsSeen(_ asked: [String: CursorAsked], readAt: Date) {
        var cards: [String: CursorCard] = [:]
        // Answered from the notch where there is the permission to press Cursor's card with, and shown otherwise.
        let answerable = cursorUI.trusted
        for (key, question) in asked {
            guard let session = sessions.sessions[key] else { continue }
            let card = CursorQuestions.card(question, window: session.project ?? "", session: key, answerable: answerable)
            // The same question read again keeps what has been picked on it here.
            if let held = cursorAsked[key], held.id == card.id, held.answerable == card.answerable {
                cards[key] = held
            } else {
                cards[key] = card
            }
        }
        cursorQuestionSent = cursorQuestionSent.filter { sessions.sessions[$0.key] != nil }
        cursorQuestionSentCards = cursorQuestionSentCards.filter { sessions.sessions[$0.key] != nil }
        guard cards != cursorAsked || !cards.isEmpty else { return }
        // A question that has left the database is no longer one the notch has stopped answering.
        cursorCardsShownOnly.subtract(Set(cursorAsked.values.map(\.id)).subtracting(cards.values.map(\.id)))
        cursorAsked = cards
        cursorAskedAt = readAt
        cursorCardsSeen(cursorWindowCards, now: readAt)
    }

    /// Whether a card has to wait for Cursor's own chat names before it is put on a row. In the Agents window,
    /// whose title names no workspace, several chats in a turn at once can only be told apart by the chat's name in
    /// the window's header, and a row carries Cursor's name for its chat only if it was read. So the names of the
    /// chats that could own the card are read, once per card, and the card is placed on the next read of Cursor's
    /// window. Only while titles may be read at all (CursorChatNames.allowed); otherwise, or when Cursor has no name
    /// for the chat yet, the chat heard from last takes the card, as before.
    private func awaitsChatNames(_ card: CursorCard) -> Bool {
        if cursorCardNameReads.contains(card.id) { return true }
        guard !cursorCardNamesTried.contains(card.id), CursorChatNames.allowed(titles: prefs.sessionTitles, hidesFigures: hidesFigures) else { return false }
        let ids = Dictionary(CursorCards.unnamedCandidates(for: card, among: sessions.all).compactMap { session in
            CursorChatNames.conversationID(of: session).map { (session.id, $0) }
        }, uniquingKeysWith: { first, _ in first })
        guard !ids.isEmpty else { return false }
        let read: @Sendable (Set<String>) -> [String: String]
        if let reader = cursorChatNameReader {
            read = reader
        } else if let database = (providers[.cursor] as? CursorProvider)?.stateDatabase {
            read = { CursorChatNames.read(ids: $0, database: database) }
        } else {
            return false
        }
        cursorCardNamesTried.insert(card.id)
        cursorCardNameReads.insert(card.id)
        Task { [weak self] in
            let names = await Task.detached(priority: .userInitiated) { read(Set(ids.values)) }.value
            guard let self else { return }
            self.cursorCardNameReads.remove(card.id)
            guard CursorChatNames.allowed(titles: self.prefs.sessionTitles, hidesFigures: self.hidesFigures) else { return }
            var tracker = self.sessions
            for (key, id) in ids {
                if let name = names[id] { tracker.name(key, name) }
            }
            self.sessions = tracker
        }
        return true
    }

    /// Presses one of a card's buttons in Cursor, after re-reading the same card; the row says what came of it.
    func pressCursorCard(_ card: CursorCard, option: String, sessionID: String) {
        // A question read from the database has nothing of Cursor's window in it: its card is found when it is sent.
        if card.fromDatabase {
            answerCursorQuestion(card, option: option, sessionID: sessionID)
            return
        }
        guard prefs.cursorControl, !cursorPressing.contains(card.id), !cursorCardsShownOnly.contains(card.id) else { return }
        cursorPressing.insert(card.id)
        cursorPressCount += 1
        let ui = cursorUI
        Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) { ui.press(card, option: option) }.value
            guard let self else { return }
            self.cursorPressing.remove(card.id)
            self.cursorPressCount += 1
            // A question sent from the notch is answered, whatever the database said a moment before.
            if result == .pressed, card.kind == .question {
                self.cursorQuestionSent[sessionID] = Date()
                self.cursorQuestionSentCards[sessionID] = nil
            }
            // The press saw the card go, so it leaves the row now, with the note that says what was pressed: one
            // change. Left to the next read of the window, the row carried the card and the note together for up to
            // a second, a line taller, and then dropped the card (0.9.16: it blinked).
            if result == .pressed {
                self.cursorCardsSeen(self.cursorWindowCards.filter { $0.id != card.id })
            } else if result == .refused, card.kind == .question {
                self.cursorCardsShownOnly.insert(card.id)
                self.cursorCardsSeen(self.cursorWindowCards)
            }
            self.noteCursorAction(Self.note(for: result, option: option), for: sessionID)
            Oracle.shared.emit("decision", ["source": "cursorCard", "kind": card.kind.rawValue, "behavior": result.rawValue, "session": sessionID])
            if result == .unavailable { CursorPlanOpener.activateCursor() }
        }
    }

    /// Sends what has been picked on a question read from Cursor's database, with Continue, or skips it. Cursor's
    /// own card for the question is found in its windows by the choices' words and pressed where it is, off the
    /// main actor (CursorUIControlling.answer); Cursor is not brought forward, whatever comes of it. The card
    /// leaves the row when Cursor's has gone. A window that is put away may not show that, so a card that still
    /// shows after Continue went in is looked up in the database, where the answer lands either way. An answer
    /// that could not be put on Cursor's card says so on the row, and the question is from then on shown with
    /// Answer in Cursor.
    ///
    /// An answer must not reach another chat's card. So the database is read first for every Cursor chat there
    /// is, since a question asked a moment ago is not yet known here, and then: where another chat is asking a
    /// question that could be taken for this one (CursorQuestions.alike), the card is taken only from a window
    /// titled for this chat's workspace when the two are in workspaces of different names, and where they are
    /// not, nothing tells the two cards apart, nothing is pressed, and the row says so. That one can be sent
    /// again once the other chat's question has been answered. A read that could not be made is no word that
    /// there is no such chat, and the card is then taken only from a window so titled too.
    private func answerCursorQuestion(_ card: CursorCard, option: String, sessionID: String) {
        let word = option.lowercased()
        let skip = word == "skip"
        guard prefs.cursorControl, card.answerable, let held = cursorAsked[sessionID], held.id == card.id,
              skip || (word == CursorCards.questionSend && held.complete),
              !cursorPressing.contains(card.id), !cursorCardsShownOnly.contains(card.id) else { return }
        cursorPressing.insert(card.id)
        cursorPressCount += 1
        cursorAnswering[sessionID] = held
        let ui = cursorUI
        Task { [weak self] in
            guard let self else { return }
            self.cursorAskedCatchUp = true
            self.cursorAskedRead = .distantPast
            let known = await self.readCursorQuestions()
            // Answered in Cursor while this was on its way: there is nothing left to send.
            guard self.cursorAsked[sessionID]?.id == card.id else {
                self.cursorPressing.remove(card.id)
                self.cursorPressCount += 1
                self.cursorAnswering[sessionID] = nil
                self.cursorCardsSeen(self.cursorWindowCards)
                return
            }
            let twins = self.cursorAsked.filter { $0.key != sessionID && self.sessions.sessions[$0.key] != nil && CursorQuestions.alike($0.value, held) }
            guard !twins.values.contains(where: { $0.window == held.window }) else {
                self.cursorAnswerEnded(held, skip: skip, sessionID: sessionID, result: .gone, found: Self.cursorTwin,
                                       note: L("Another chat is asking the same question; answer it in Cursor"))
                return
            }
            // Where that read could not be made, a chat that has just asked a question like this one is not
            // known of, and the card is taken only from a window titled for this chat's workspace, as it is
            // when one is.
            let named = !twins.isEmpty || !known
            // The workspaces of the other Cursor chats on this Mac: the only window that holds the card is not
            // this chat's when it is titled for one of them and not for this chat's own.
            let elsewhere = Set(self.sessions.all.filter { $0.tool == .cursor && $0.host == nil && $0.id != sessionID }.compactMap(\.project))
                .subtracting([held.window])
            let answered = await Task.detached(priority: .userInitiated) { ui.answer(held, skip: skip, named: named, elsewhere: elsewhere) }.value
            var result = answered.result
            if result == .stillShown, await self.cursorQuestionSettled(held, sessionID: sessionID) { result = .pressed }
            self.cursorAnswerEnded(held, skip: skip, sessionID: sessionID, result: result, found: answered.found,
                                   note: Self.note(forAnswer: result, option: option))
        }
    }

    /// What every way out of sending a question's answers does: its buttons are let go, the row says what came
    /// of it, and the card leaves, stays, or is from then on shown with Answer in Cursor.
    private func cursorAnswerEnded(_ card: CursorCard, skip: Bool, sessionID: String, result: CursorPressResult, found: String, note: String) {
        cursorPressing.remove(card.id)
        cursorPressCount += 1
        cursorAnswering[sessionID] = nil
        switch result {
        case .pressed:
            cursorQuestionSent[sessionID] = Date()
            cursorQuestionSentCards[sessionID] = card.id
            cursorAnswered.append((card, Date()))
            if cursorAsked[sessionID]?.id == card.id { cursorAsked[sessionID] = nil }
        case .gone, .refused, .unavailable:
            // A question held back for another chat's can be sent once that one has been answered.
            if found != Self.cursorTwin { cursorCardsShownOnly.insert(card.id) }
        case .stillShown:
            break
        }
        cursorCardsSeen(cursorWindowCards)
        noteCursorAction(note, for: sessionID)
        // What came of it and how Cursor's card was come by, and nothing of the question: whether a card in a
        // window that is put away can be reached is the thing a report of this has to say.
        log.notice("cursor question \(skip ? "skipped" : "answered", privacy: .public): \(result.rawValue, privacy: .public), card \(found, privacy: .public)")
        Oracle.shared.emit("decision", ["source": "cursorAnswer", "kind": card.kind.rawValue, "behavior": result.rawValue, "session": sessionID, "found": found])
    }

    /// What the log and the oracle say of a question that was not sent because another chat was asking one like it.
    nonisolated static let cursorTwin = "twin"

    /// Whether Cursor's database no longer holds a question as waiting, read now: after a moment, since Cursor
    /// writes an answer as it takes it and not before.
    private func cursorQuestionSettled(_ card: CursorCard, sessionID: String) async -> Bool {
        try? await Task.sleep(for: .milliseconds(400))
        cursorAskedRead = .distantPast
        await readCursorQuestions()
        return cursorAsked[sessionID]?.id != card.id
    }

    /// Picks one choice of a question card. On a card read from Cursor's database the pick is made on the notch's
    /// own card, as Cursor's takes a press, and nothing of Cursor is touched until the answers are sent
    /// (answerCursorQuestion). On one read from Cursor's window it is a press on Cursor's card, after re-reading
    /// the same card: the card stays, as Cursor's does until Continue, and shows what Cursor now shows, the
    /// press's own read of the window coming back with it, so the row does not wait for the next one. A pick that
    /// took needs no note, the card says it.
    func pickCursorChoice(_ card: CursorCard, question: Int, choice: Int, sessionID: String) {
        guard prefs.cursorControl, card.answerable, !cursorPressing.contains(card.id), !cursorCardsShownOnly.contains(card.id),
              card.questions.indices.contains(question), card.questions[question].choices.indices.contains(choice) else { return }
        if card.fromDatabase {
            guard let held = cursorAsked[sessionID], held.id == card.id else { return }
            cursorAsked[sessionID] = CursorQuestions.picking(held, question: question, choice: choice)
            // What an earlier press on this row came to is no longer the news.
            clearCursorNote(for: sessionID)
            cursorCardsSeen(cursorWindowCards)
            return
        }
        let wanted = card.questions[question].choices[choice]
        cursorPressing.insert(card.id)
        cursorPressCount += 1
        let ui = cursorUI
        Task { [weak self] in
            let picked = await Task.detached(priority: .userInitiated) { ui.pick(card, question: question, choice: choice) }.value
            guard let self else { return }
            self.cursorPressing.remove(card.id)
            self.cursorPressCount += 1
            // A press that could not be read back, or that Cursor would not take, is the last on this card: the
            // next would be made without knowing what the first did.
            if picked.result == .refused || (picked.result == .stillShown && !wanted.picked) { self.cursorCardsShownOnly.insert(card.id) }
            let shown = self.cursorWindowCards
            if picked.result == .pressed, picked.card == nil {
                // The card went with the pick: Cursor took it as the answer.
                self.cursorQuestionSent[sessionID] = Date()
                self.cursorQuestionSentCards[sessionID] = nil
                self.cursorCardsSeen(shown.filter { $0.id != card.id })
            } else {
                self.cursorCardsSeen(shown.map { $0.id == picked.card?.id ? picked.card ?? $0 : $0 })
            }
            if let note = Self.note(forPick: picked.result, choice: wanted) {
                self.noteCursorAction(note, for: sessionID)
            } else if picked.result == .pressed {
                // What an earlier press on this row came to is no longer the news.
                self.clearCursorNote(for: sessionID)
            }
            Oracle.shared.emit("decision", ["source": "cursorChoice", "kind": card.kind.rawValue, "behavior": picked.result.rawValue, "session": sessionID])
            if picked.result == .unavailable { CursorPlanOpener.activateCursor() }
        }
    }

    /// View Plan opens the plan in Cursor. Build presses the plan card's Build when *Mirror Cursor's cards* can
    /// find exactly that card; otherwise the plan opens in Cursor, where its own Build button is, and the row says so.
    func cursorPlanAction(_ file: String, _ action: CursorPlanAction, sessionID: String) {
        switch action {
        case .view:
            // View Plan shows the plan here first, with Open in Cursor under it: what the plan is can be read
            // without leaving the notch, and going to it is one more press (asked 2026-10-05). A second press folds
            // it away. Where a plan's words may not be drawn (titles off, the screen shared), or the file says
            // nothing to show, View Plan goes to Cursor as Open in Cursor does.
            let wordsShown = prefs.sessionTitles && !hidesFigures
            // Folded only when it is this plan that is shown: one left open from a plan the chat has since replaced
            // is not drawn (SessionsCard), so folding it was a press that did nothing, and it is replaced instead.
            if wordsShown, planPreviews[sessionID]?.file == file {
                closePlanPreview(sessionID)
            } else if wordsShown, let preview = readPlan(file) {
                // The words before the key: the key is what re-sizes the panel, and the measure has to find them.
                planPreviews[sessionID] = ShownPlan(file: file, preview: preview)
                openSessionLists.insert(SessionsCard.listKey(sessionID, .plan))
                Oracle.shared.emit("sessionRow", ["session": sessionID, "list": SessionsCard.Disclosure.plan.rawValue, "expanded": true])
            } else {
                openPlanInCursor(file, sessionID: sessionID)
            }
        case .open:
            openPlanInCursor(file, sessionID: sessionID)
        case .build:
            guard prefs.cursorControl, cursorUI.trusted else {
                _ = openPlan(file)
                // With the switch on, what is missing is the permission, and the note says which.
                noteCursorAction(prefs.cursorControl
                    ? L("Needs Accessibility: System Settings › Privacy & Security › Accessibility › Notchmeter.")
                    : L("Opened in Cursor: turn on Mirror Cursor's cards to build from the notch"), for: sessionID)
                return
            }
            let name = CursorPlanFiles.allowed(file).flatMap(CursorPlanFiles.call(in:))?.name
            let ui = cursorUI
            cursorTreeAsked = true
            // Held until the scan returns, so the watch does not hand the tree back while this read is still walking it.
            cursorPlanScanning = true
            Task { [weak self] in
                let cards = await Task.detached(priority: .userInitiated) { ui.scanForPlan() }.value
                guard let self else { return }
                self.cursorPlanScanning = false
                if let card = CursorCards.planCard(named: name, in: cards), let build = CursorCards.buildOption(of: card) {
                    self.pressCursorCard(card, option: build.label, sessionID: sessionID)
                } else {
                    _ = openPlan(file)
                    self.noteCursorAction(L("Opened in Cursor: its Build card is not on screen, so press Build there"), for: sessionID)
                    self.releaseCursorTreeIfIdle()
                }
            }
        }
    }

    /// The plan itself, in Cursor. It is Cursor's to show, so the panel gets out of its way (`handedOff`): left open
    /// it stood over the plan it had just opened, under Open on click until a click somewhere else, and read as a
    /// button that had done nothing (2026-10-05). The preview on the row is folded away with it.
    private func openPlanInCursor(_ file: String, sessionID: String) {
        guard openPlan(file) else {
            noteCursorAction(L("The plan file is gone"), for: sessionID)
            return
        }
        closePlanPreview(sessionID)
        handedOff()
    }

    /// Folds a row's plan away and lets go of its words.
    private func closePlanPreview(_ sessionID: String) {
        guard planPreviews.removeValue(forKey: sessionID) != nil else { return }
        openSessionLists.remove(SessionsCard.listKey(sessionID, .plan))
        Oracle.shared.emit("sessionRow", ["session": sessionID, "list": SessionsCard.Disclosure.plan.rawValue, "expanded": false])
    }

    /// Every plan shown on a row folded away, and its words let go: *Show what a session is working on* was turned
    /// off, and with it off nothing a plan says is held (`dropTitles`); or the last open panel has closed
    /// (`panelClosed`).
    func closePlanPreviews() {
        for id in Array(planPreviews.keys) { closePlanPreview(id) }
    }

    /// A panel has closed and gone from the screen (NotchController.compact, EdgePanelController.act). A plan shown
    /// on a row is a reading of its file from when it was opened, so once no panel is left open to show it, it is
    /// let go, and the next View Plan reads the file as it is then. One open on another display keeps it.
    func panelClosed(_ panel: UUID) {
        endStarAsk(on: panel)
        guard !panelIsOpen() else { return }
        closePlanPreviews()
    }

    /// `panel` is being drawn open, and what it opens on is settled. The ask for a star goes on it if it is due, and
    /// is spent by that: a panel closed before it was read is not a reason to ask twice. It is this opening's alone,
    /// so one left on the panel by an opening whose close was overtaken goes first.
    func panelOpens(_ panel: UUID, cause: PanelCause, now: Date = Date()) {
        endStarAsk(on: panel)
        guard StarAsk.mayAsk(on: cause) else { return }
        let busy = panelOpenedForPrompt || attentionNotice != nil || somethingWaits(now: now)
        guard StarAsk.due(answered: prefs.firstAnswerAt, asked: prefs.starAsked, busy: busy, hidden: screenCaptured || screenIsShared(), now: now)
        else { return }
        prefs.starAsked = true
        starAskPanel = panel
        Oracle.shared.emit("starAsk", ["action": "shown"])
    }

    /// `panel` has closed, or was taken off the screen without closing (a full-screen app, another display chosen).
    func endStarAsk(on panel: UUID) {
        if starAskPanel == panel { starAskPanel = nil }
    }

    /// Whether `panel` draws the ask: never under a request that arrived while it was up, nor on a shared screen.
    func showsStarAsk(on panel: UUID?) -> Bool {
        guard let panel, starAskPanel == panel else { return false }
        return !screenCaptured && !somethingWaits(now: Date())
    }

    /// Runs for as long as `panel` draws the ask, and ends it for good when that stops, whatever stopped it: the screen
    /// begins to be shared, a request takes its place, or the line leaves the panel, which cancels this. A line that
    /// has gone never returns, so it cannot return to a screen that was shared meanwhile.
    func watchStarAsk(on panel: UUID?, every interval: Duration = .seconds(2)) async {
        while showsStarAsk(on: panel), !Task.isCancelled, !screenIsShared() {
            try? await Task.sleep(for: interval)
        }
        if let panel { endStarAsk(on: panel) }
    }

    private func somethingWaits(now: Date) -> Bool {
        !sessions.pending(now: now).isEmpty || cursorCards.contains { !$0.value.isEmpty }
    }

    /// The panel's link and Settings › About's, which answers the ask before it is made.
    func openRepository() {
        starAskPanel = nil
        prefs.starAsked = true
        openURL(AppInfo.repositoryURL)
    }

    func dismissStarAsk() {
        starAskPanel = nil
        Oracle.shared.emit("starAsk", ["action": "dismissed"])
    }

    /// A plan shown on a row whose chat has since made another, or has none now, is let go: the row no longer
    /// draws it (SessionsCard), and it is not held unseen.
    private func dropStalePlanPreviews() {
        for (id, shown) in planPreviews where sessions.sessions[id]?.planFile != shown.file { closePlanPreview(id) }
    }

    /// A read of a chat's plan has landed (`cursorPlanRead`), which it does when the plan's file has changed: a plan
    /// shown on that row is read again, so its summary is not an older one beside a Build that acts on the file as
    /// it is now, and one shown for a plan the chat no longer has is let go.
    private func followPlanPreview(_ sessionID: String, file: String?) {
        guard !planPreviews.isEmpty else { return }
        dropStalePlanPreviews()
        guard let file, let shown = planPreviews[sessionID], shown.file == file, prefs.sessionTitles,
              let fresh = readPlan(file), fresh != shown.preview else { return }
        planPreviews[sessionID] = ShownPlan(file: file, preview: fresh)
    }

    /// Puts what a press or plan action came to under the session's row, and takes it down again after a while:
    /// "Pressed Run in Cursor" is news for the moment after the press, not a standing fact about the session.
    func noteCursorAction(_ note: String, for sessionID: String) {
        cursorActionNotes[sessionID] = note
        cursorNoteClears[sessionID]?.cancel()
        cursorNoteClears[sessionID] = Task { [weak self] in
            try? await Task.sleep(for: Self.cursorNoteLife)
            guard !Task.isCancelled, let self else { return }
            self.cursorActionNotes[sessionID] = nil
            self.cursorNoteClears[sessionID] = nil
        }
    }

    private func clearCursorNote(for sessionID: String) {
        cursorNoteClears[sessionID]?.cancel()
        cursorNoteClears[sessionID] = nil
        cursorActionNotes[sessionID] = nil
    }

    nonisolated static func note(for result: CursorPressResult, option: String) -> String {
        switch result {
        case .pressed: L("Pressed %@ in Cursor", option)
        case .stillShown: L("Pressed %@, but Cursor's card is still showing", option)
        case .gone: L("Cursor's card changed before the press; nothing was pressed")
        case .refused: L("Cursor would not take the press; answer it in Cursor")
        case .unavailable: L("Cursor or the Accessibility permission is unavailable; nothing was pressed")
        }
    }

    /// What the row says of answers sent from a question read from Cursor's database. A card that could not be
    /// found in Cursor's windows has not changed, as the press of a button says of one that has gone: it is out
    /// of reach, and the row says where it is answered.
    nonisolated static func note(forAnswer result: CursorPressResult, option: String) -> String {
        result == .gone ? L("Could not reach this question in Cursor's window; answer it in Cursor") : note(for: result, option: option)
    }

    /// What the row says of a pick. Nothing when it took, and nothing when a choice that was already picked stays
    /// picked, which is what a question with one answer does. The choice is named by its letter, as Cursor's
    /// card names it: its words are on the card, and can run to a paragraph.
    nonisolated static func note(forPick result: CursorPressResult, choice: CursorCard.Choice) -> String? {
        let letter = String(choice.label.prefix(1))
        switch result {
        case .pressed: return nil
        case .stillShown: return choice.picked ? nil : L("Pressed %@, but Cursor does not show it picked", letter)
        case .gone, .refused, .unavailable: return note(for: result, option: letter)
        }
    }
}

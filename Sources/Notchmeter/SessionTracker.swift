import Foundation

/// Where a session's terminal is, as the hook process saw it from its own environment and process ancestry
/// (TerminalIdentity.swift): the terminal app, its tab or pane, the controlling tty, and the multiplexer in
/// between, each only when the hook could read it. Nothing here is inspected from the app's side; it is what the
/// session volunteered, and it is what a jump back to the terminal is resolved from. Never reported, logged or
/// exported: it is the app's alone.
struct TerminalRef: Equatable, Sendable, Codable {
    /// `TERM_PROGRAM`: iTerm.app, Apple_Terminal, WarpTerminal, ghostty, WezTerm, vscode…
    var program: String?
    /// `__CFBundleIdentifier`, else the bundle id of the nearest ancestor process the system knows as an app.
    var bundleID: String?
    /// `/dev/ttys003`: the controlling tty of the nearest ancestor that has one (the hook itself has none).
    var tty: String?
    /// The terminal's own id for the tab or pane: `ITERM_SESSION_ID`, else `TERM_SESSION_ID`, else `WEZTERM_PANE`,
    /// else `KITTY_WINDOW_ID`, else `ZELLIJ_PANE_ID`.
    var sessionID: String?
    /// Warp's `WARP_FOCUS_URL`, kept only when it is shaped like one.
    var focusURL: String?
    /// `TMUX` (the socket path, the server's pid and the session index) and `TMUX_PANE`.
    var tmux: String?
    var tmuxPane: String?
    /// `KITTY_LISTEN_ON`, the socket `kitten @` reaches the running kitty over.
    var kittySocket: String?
    /// Whether `GHOSTTY_RESOURCES_DIR` was set.
    var ghostty = false
    /// The folder the session runs in, kept only when the terminal is an editor that brings forward the window
    /// already showing a folder it is asked to open (`TerminalJump.opensFolders`): the one way to tell two of its
    /// windows apart without reading a title.
    var workspace: String?

    init(program: String? = nil, bundleID: String? = nil, tty: String? = nil, sessionID: String? = nil, focusURL: String? = nil,
         tmux: String? = nil, tmuxPane: String? = nil, kittySocket: String? = nil, ghostty: Bool = false, workspace: String? = nil) {
        self.program = program
        self.bundleID = bundleID
        self.tty = tty
        self.sessionID = sessionID
        self.focusURL = focusURL
        self.tmux = tmux
        self.tmuxPane = tmuxPane
        self.kittySocket = kittySocket
        self.ghostty = ghostty
        self.workspace = workspace
    }

    /// True when nothing at all was read.
    var isEmpty: Bool {
        program == nil && bundleID == nil && tty == nil && sessionID == nil && focusURL == nil && tmux == nil && tmuxPane == nil
            && kittySocket == nil && !ghostty && workspace == nil
    }

    /// This reference with every field the newer one carries taken from it; a field the newer one lacks is kept,
    /// so a later event that could read less does not erase what an earlier one knew. A newer reference naming a
    /// different app replaces this one whole: the tty, the tab id or the folder of one app says nothing about
    /// another's, and kept beside it they sent a jump for a Cursor chat to the terminal an older capture named.
    func merging(_ newer: TerminalRef) -> TerminalRef {
        if let old = bundleID, let new = newer.bundleID, old != new { return newer }
        return TerminalRef(program: newer.program ?? program, bundleID: newer.bundleID ?? bundleID, tty: newer.tty ?? tty,
                           sessionID: newer.sessionID ?? sessionID, focusURL: newer.focusURL ?? focusURL, tmux: newer.tmux ?? tmux,
                           tmuxPane: newer.tmuxPane ?? tmuxPane, kittySocket: newer.kittySocket ?? kittySocket, ghostty: newer.ghostty || ghostty,
                           workspace: newer.workspace ?? workspace)
    }
}

/// A decision the assistant is holding a session for, as the hook described it: a permission to grant or refuse,
/// or a question to answer. Carries a display summary only, never the tool's raw input (Hook+Decision.swift);
/// `id` is the nonce the hook generated for this one request, and the only thing a decision can be addressed to.
struct PendingRequest: Equatable, Sendable, Identifiable {
    struct Option: Equatable, Sendable {
        var label: String
        var description: String?

        init(label: String, description: String? = nil) {
            self.label = label
            self.description = description
        }
    }

    struct Question: Equatable, Sendable {
        var text: String
        var header: String
        var options: [Option]
        var multiSelect: Bool

        init(text: String, header: String = "", options: [Option], multiSelect: Bool = false) {
            self.text = text
            self.header = header
            self.options = options
            self.multiSelect = multiSelect
        }
    }

    /// One of the permission updates Claude Code proposed with a request (`permission_suggestions`), reduced to
    /// what the card needs to say it in plain words: what it would allow from now on, and where the change would
    /// be written. Only updates that widen what is allowed are kept (`Hook.suggestions(from:)`), since the card
    /// offers them as *Allow always*. `index` is the entry's position in the payload's array and is all the app
    /// sends back, so the hook echoes Claude Code's own entry and the app never has to build one.
    struct Suggestion: Equatable, Sendable {
        enum Grant: Equatable, Sendable {
            /// Allow rules as Claude Code writes them in settings: `Bash(npm test:*)`, or a tool's name alone.
            case rules([String])
            /// Working directories to add, each shortened as the summary's paths are.
            case directories([String])
            /// Accept every file edit without asking (`setMode` to `acceptEdits`), the one mode the card offers.
            case acceptEdits
        }

        /// Claude Code's `destination`: where the update is written. Nil for a destination this build does not
        /// know, which the card then does not guess at.
        enum Place: String, Equatable, Sendable {
            case session, localSettings, projectSettings, userSettings
        }

        let index: Int
        let grant: Grant
        let place: Place?

        init(index: Int, grant: Grant, place: Place?) {
            self.index = index
            self.grant = grant
            self.place = place
        }
    }

    enum Kind: Equatable, Sendable {
        /// `tool` is the tool's name (Bash, Edit, an MCP tool's), `summary` one line of what it wants to do,
        /// `detail` a bounded excerpt of it, `suggestions` the permission updates the assistant proposed.
        case permission(tool: String, summary: String, detail: String?, suggestions: [Suggestion])
        case question([Question])
        /// An MCP server's form that a click can answer (Hook+Elicitation.swift).
        case elicitation(Elicitation)

        /// "permission", "question" or "elicitation": the word the oracle and the log use, never the content.
        var name: String {
            switch self {
            case .permission: "permission"
            case .question: "question"
            case .elicitation: "elicitation"
            }
        }
    }

    let id: String
    let kind: Kind
    let since: Date

    init(id: String, kind: Kind, since: Date) {
        self.id = id
        self.kind = kind
        self.since = since
    }

    var kindName: String { kind.name }
}

/// What the user chose for a pending request. `pass` hands the request back to the terminal, which then asks as
/// it always has; it is also what a request that timed out, or that the app could not answer, amounts to.
enum Decision: Equatable, Sendable {
    case allow
    /// Allow, and apply the permission update at `suggestion` (`PendingRequest.Suggestion.index`), so the
    /// assistant stops asking for calls of this kind.
    case allowAlways(suggestion: Int)
    case deny(message: String?)
    /// Question text → the chosen option's label (labels of a multi-select joined with ", ").
    case answers([String: String])
    /// An MCP server's form accepted with the values chosen, or declined.
    case elicitation(ElicitationAnswer)
    case pass

    /// The word the oracle records: allow, deny, answers, accept, decline or pass. *Allow always* is an allow,
    /// since this call goes ahead either way; `addsRule` says the rest.
    var behavior: String {
        switch self {
        case .allow, .allowAlways: "allow"
        case .deny: "deny"
        case .answers: "answers"
        case .elicitation(.accept): "accept"
        case .elicitation(.decline): "decline"
        case .pass: "pass"
        }
    }

    /// Whether the answer also changes the assistant's permissions from now on.
    var addsRule: Bool {
        if case .allowAlways = self { return true }
        return false
    }
}
/// Where a Cursor plan stands, told from its tasks and from whether Build was pressed (AgentSession.planState).
enum CursorPlanState: String, Equatable, Sendable {
    /// Created and not built: View Plan and Build apply.
    case ready
    case building
    case completed
    /// Every task was cancelled.
    case cancelled

    static func of(_ todos: TodoPlan?, built: Bool) -> CursorPlanState {
        guard let todos, !todos.items.isEmpty else { return built ? .building : .ready }
        if todos.items.allSatisfy({ $0.status == .cancelled }) { return .cancelled }
        if todos.total > 0, todos.done == todos.total { return .completed }
        let started = todos.items.contains { $0.status == .inProgress || $0.status == .completed }
        return built || started ? .building : .ready
    }
}

/// The task list Claude Code keeps for a session, as the hook forwarded it: each item's status, and its text while
/// *Show what a session is working on* is on. Two tools feed it. Current Claude Code keeps its plan with the Task
/// tools, one call per change (`TaskCreate`, `TaskUpdate`; `TaskChange`, applied by `applying(_:)`), and each item
/// carries the task's id. Older builds wrote the whole list at once with `TodoWrite` (Hook.todos(from:)), which
/// replaces the plan and has no ids. The text is the user's plan in the assistant's words, so it is held under the
/// same setting as a prompt's first line and dropped the same way (`withoutContent`); the statuses alone are
/// counts, and are what the row's "2/3" is made of.
struct TodoPlan: Equatable, Sendable {
    enum Status: String, Equatable, Sendable {
        case pending
        case inProgress = "in_progress"
        case completed
        /// Since 0.9.13, for the assistants that have them (the owner's picks): a step waiting on something (Gemini
        /// CLI's `blocked`), drawn with a mark of its own and still counted as to do; and a step dropped from the plan
        /// (Cursor's, Gemini CLI's and OpenCode's `cancelled`), kept on the list crossed out in grey, with a mark of its
        /// own, and left out of the count.
        case blocked
        case cancelled
    }

    struct Item: Equatable, Sendable {
        /// The task's id for an item the Task tools made; nil for one from `TodoWrite`, which has none.
        var id: String?
        /// One line, at most `Hook.titleLimit` characters; nil when the setting is off or the hook sent none.
        var content: String?
        var status: Status

        init(id: String? = nil, content: String?, status: Status) {
            self.id = id
            self.content = content
            self.status = status
        }
    }

    var items: [Item]
    /// Every task was done when a new prompt came in: the plan stays on the row, and the next task created starts
    /// a new one rather than adding to it (`sealedIfDone`).
    var sealed = false

    init(items: [Item]) {
        self.items = items
    }

    var done: Int { items.count { $0.status == .completed } }
    /// A cancelled step is on the list but not in the count: "2/3" is what is still planned.
    var total: Int { items.count { $0.status != .cancelled } }

    /// The same plan with every item's text gone and its status (and id) kept.
    func withoutContent() -> TodoPlan {
        var plan = TodoPlan(items: items.map { Item(id: $0.id, content: nil, status: $0.status) })
        plan.sealed = sealed
        return plan
    }

    /// The plan at a new prompt: sealed when every task in it is done, so the next plan does not pile onto it. Only
    /// at a prompt, because within a turn Claude Code may create a task, finish it and create the next.
    func sealedIfDone() -> TodoPlan {
        var plan = self
        if !items.isEmpty, items.allSatisfy({ $0.status == .completed || $0.status == .cancelled }) { plan.sealed = true }
        return plan
    }

    /// The plan after one Task tool call. A created task is appended, pending unless the call said otherwise. A
    /// sealed plan (`sealedIfDone`), or one that already holds the new task's id (the ids started over), is
    /// finished: the new task starts the next one rather than piling onto it. An update changes the item with its id, a `deleted`
    /// one removes it, and an update for a task this plan never saw created (the app started mid-session) adds it,
    /// with no text unless the update carried a subject, so the counts are right from then on.
    func applying(_ change: TaskChange) -> TodoPlan {
        var items = items
        // An update or a delete leaves the seal where it was, so the next create still starts a new plan; only a
        // create starts one, and a new plan is never sealed.
        func plan(_ items: [Item]) -> TodoPlan {
            var plan = TodoPlan(items: items)
            plan.sealed = sealed && change.kind == .updated
            return plan
        }
        guard let index = items.firstIndex(where: { $0.id == change.id }), change.kind == .updated else {
            if change.kind == .created, sealed || items.contains(where: { $0.id == change.id }) {
                items = []
            }
            if change.deleted || items.count >= Hook.todoLimit { return plan(items) }
            items.append(Item(id: change.id, content: change.subject, status: change.status ?? .pending))
            return plan(items)
        }
        if change.deleted {
            items.remove(at: index)
        } else {
            if let status = change.status { items[index].status = status }
            if let subject = change.subject { items[index].content = subject }
        }
        return plan(items)
    }
}

/// One call of Claude Code's Task tools, as the hook reduced it (Hook.taskChange): which task, and what the call
/// said of it. A `TaskCreate` names the subject and gets its id back in the tool's response; a `TaskUpdate` names
/// the id and whichever of the status and the subject it changed, and may delete the task.
struct TaskChange: Equatable, Sendable {
    enum Kind: String, Equatable, Sendable {
        case created, updated
    }

    var kind: Kind
    var id: String
    /// One line of the task's subject, like a title; nil when the call did not set it or the setting is off.
    var subject: String?
    /// nil when the call left the status as it was.
    var status: TodoPlan.Status?
    var deleted = false
}

/// Where a session's state comes from. `.hook` once any hook event has been applied to it: its turns start, end and
/// wait on the assistant's own word. `.localStorage` for OpenCode without its plugin: the app's own reading of
/// OpenCode's database (OpenCodeSessions), which learns of a turn's end a few seconds late, never learns of a wait,
/// and knows nothing of the terminal; the row says so (SessionsCard), and the oracle too. `.detected` while only the
/// scan has seen it (SessionDetection): working or idle is a guess from the process and its files, it never waits,
/// and a turn's end is not an event (docs/accuracy.md, *Sessions found without the hook*). `.statusline` while only
/// Claude Code's status line has reported it: its figures (the model, the name, the context fill, the line counts)
/// are Claude Code's own and stand, but the status line says nothing of a turn's start or end, so its working or
/// idle is the scan's guess as for a detected row. The Welcome flow installs the status line even when the hook is
/// declined, so this is the common half-set-up session, and until 0.9.0 it sat idle with no mark and no offer of
/// the hook. The card marks those two as found without the hook (`AgentSession.isDetected`), and the hook's first
/// event for the session makes it `.hook` for good. `.coworkLog` for a Claude Cowork task read from its log in the
/// Claude app (CoworkSessions): a turn's end is the log's own line, a turn running is inferred from the log being
/// written, and never a wait.
enum SessionSource: String, Equatable, Sendable {
    case hook
    case localStorage = "storage"
    case detected
    case statusline
    case coworkLog
}

/// What is known of one running subagent beyond its id and when it started (AgentSession.agentDetails). Cursor's
/// alone so far: its hook names the tool call that started the subagent and sometimes its model, and its own
/// record of the chat the subagent runs as gives that chat's name (CursorSubagents).
struct AgentDetail: Equatable, Sendable {
    /// The tool call that started it, which the chat it runs as is recorded under.
    var call: String?
    /// The conversation it runs as, once Cursor's database has said.
    var chat: String?
    /// Cursor's own name for that conversation: the few words the subagent was started with. Held only while
    /// titles are (Preferences.sessionTitles), and dropped with them (AgentSession.withoutTitles).
    var name: String?
    /// The model it runs on, as its own chat's events name it, tidied for the row as a session's is.
    var model: String?
    /// When its own chat was last heard from: a subagent at work is not one whose stop never came
    /// (SessionTracker.agentTimeout).
    var heard: Date?
}

/// One assistant session a hook has reported, or one found running without it (SessionDetection, OpenCodeSessions):
/// which project it runs in and whether it is mid-turn, idle between turns, or waiting for the user; plus what the
/// hook, the status line or the scan know about where it runs.
struct AgentSession: Equatable, Sendable, Identifiable {
    enum State: Equatable, Sendable {
        case idle
        case working(since: Date)
        case waiting(since: Date)
    }

    let id: String
    /// Where the session's state comes from (SessionSource), carried the way a window carries its WindowSource: on
    /// the row's chip and its help, in the oracle's snapshot and in the report, so a reader can tell a state an
    /// assistant sent from one the app worked out (docs/accuracy.md).
    var source: SessionSource = .hook

    /// Found without the hook and without any record of its turns: the scan's rows and the status line's, whose
    /// working is a guess, never waits, never lights a finish and never holds the Mac awake; the card marks it so
    /// and offers the hook. Not a row read from OpenCode's database or a Cowork task's log, whose turns are the
    /// tool's own record, late.
    var isDetected: Bool { source == .detected || source == .statusline }
    /// Which assistant this session belongs to. Claude Code's and Cursor's hooks both report, and each one's
    /// sessions light its own ring; the field is the typed home of that fact, so no view has to ask "is this
    /// Claude?" in order to know what a session means, and a third hook lights the same lamps without a change
    /// anywhere above this file.
    let tool: ToolID
    var project: String?
    var state: State
    let started: Date
    var lastEvent: Date
    /// When the current turn began, for the finished-after-N-minutes notification.
    var turnStarted: Date?
    var branch: String?
    var prURL: String?
    var permissionMode: String?
    /// Cursor's composer mode as the chat's last `sessionStart` or prompt named it (agent, ask, plan…).
    var composerMode: String?
    /// A Cursor background agent rather than a chat in the editor.
    var background = false
    /// The login its last event ran under, when it is one kept in a folder of its own (`Hook.accountKey`).
    var account: String?
    /// The Cursor plan file the session's task list is read from, for View Plan (CursorPlanFiles).
    var planFile: String?
    /// Cursor submitted its Build prompt for `planFile`.
    var planBuilt = false
    var planState: CursorPlanState { .of(todos, built: planBuilt) }
    /// The machine a remote hook posted from; nil for this Mac.
    var host: String?
    /// Subagents running under this session, by agent id, with when each started.
    var agents: [String: Date] = [:]
    /// What more is known of each of them, by the same id (AgentDetail); an entry goes with its subagent.
    var agentDetails: [String: AgentDetail] = [:]
    /// Claude Code is holding the session for a quota reset it will not resume from on its own.
    var quotaWait = false
    /// The session last stopped because the limit was hit.
    var limitHitAt: Date?
    /// The turn that last ended, for the ninety seconds the rings say so. Set on every `Stop` whose start was seen,
    /// cleared when the next turn begins and again by `expire`. It lives on the session rather than in a table on
    /// the store because that is the only place it cannot outlive its evidence: a session dropped for staleness or
    /// ended by `SessionEnd` takes its finish with it, and two sessions of one tool cannot borrow each other's.
    var finished: ToolSignal.Finish?
    /// The first line of the prompt that started the current turn, when the hook was allowed to send it
    /// (Preferences.sessionTitles); nil otherwise, and nil again for every session at launch.
    var title: String?
    /// Where the session's terminal is, merged from every event that carried one.
    var terminal: TerminalRef?
    /// The decision the assistant is holding this session for, while its hook waits on the socket for it.
    var pending: PendingRequest?
    // From Claude Code's status line (0.7.0), so every one is nil for a session only the hook reports.
    /// The model's display name as the status line carries it ("Opus"), or for a detected session the short name
    /// of its transcript's newest model ("Opus 5.5", SessionDetection.modelName).
    var model: String?
    /// The status line has named the model: its word is Claude Code's own, so the scan no longer writes over it
    /// (`detected`), and the row does not flick between two spellings of one model at every turn.
    var modelFromStatusline = false
    /// `session_name`: the name set with `--name` or `/rename`, else Claude Code's own title for the session;
    /// never the default `my-app-3f` display name. For a Cursor chat, Cursor's own name for it (CursorChatNames). Shown only under the same setting as the prompt title
    /// (UsageStore.statuslineReceived drops it when Preferences.sessionTitles is off, as hookReceived drops `title`).
    var sessionName: String?
    var linesAdded: Int?
    var linesRemoved: Int?
    /// Claude Code's account of this session's prompt cache, priced (PromptCache.swift).
    var promptCache: PromptCacheStats?
    /// How full the session's context window is, 0…1, as its own status line last said
    /// (`context_window.used_percentage`). Never estimated: a session the status line has not reported has none.
    var contextUsed: Double?
    /// The task list from Claude Code's Task tools or its older `TodoWrite` (their PostToolUse): changed a task at a
    /// time by the one, replaced by the other. Claude Code keeps the list across turns, so a new prompt does not
    /// clear it; an empty `TodoWrite`, or deleting the last task, does.
    var todos: TodoPlan?
    // The quiet-turn nudge (0.7.6), for an assistant that never says it is waiting: Cursor asks for a command's
    // approval in its own window and sends no hook for it (`SessionTracker.quietNudges`).
    /// Shell and MCP calls begun and not yet ended: a turn with one running is busy, not waiting.
    var commandsInFlight = 0
    /// Whether this session has sent any in-turn activity (`SessionTracker.heartbeatEvents`). Without it a long
    /// silence says nothing: an install from before 0.7.6 sends only the prompt and the stop.
    var heartbeats = false
    /// This turn went quiet with nothing running and is shown as a possible wait. Set once per turn, cleared by the
    /// next prompt; the wait itself ends with the next activity.
    var quietNudge = false
    /// Nudges this session's turns went on from without an approval: the next sign of life was not a command
    /// starting, so the quiet was a slow step rather than a wait. Each one doubles the quiet spell for this session
    /// (`SessionTracker.quietSpell`), so a session that thinks slowly stops crying wolf; a nudge that was right (a
    /// command started next) takes one back.
    var quietFalseAlarms = 0
    /// The standing wait is one of Cursor's own cards, seen through Accessibility (CursorAccessibility): proof, not a guess.
    var cardWait = false
    /// That wait began on a chat whose turn had ended: a question can outlive the turn that asked it
    /// (CursorQuestions). When the card goes with no event to say what came next, the chat is back where it was,
    /// not in a turn nobody started.
    var cardWaitFromIdle = false
    /// A wait that may not be one (a turn gone quiet), as the banner, its sound and the notice word it. A wait
    /// Cursor's own card proved ends like a nudge but is said as the wait it is.
    var mayBeWaiting: Bool { quietNudge && !cardWait }
    // What Claude Code's 0.11 events report (Hook+Events.swift). Each is a fact a hook stated, kept only as long
    // as it stays true, and none of it is ever inferred from a file.
    /// A compaction begun (`PreCompact`) and not yet done (`PostCompact`), with its trigger when the hook named one.
    var compacting: Stamped<Compaction.Trigger?>?
    /// How many compactions finished while the app watched, and the last of them.
    var compactions = 0
    var lastCompaction: Stamped<Compaction.Trigger?>?
    /// The switches `PostModelSwitch` reported, oldest first, at most `SessionTracker.switchLimit`; the newest
    /// one's target is also what `model` says until the status line next names it.
    var modelSwitches: [Stamped<ModelSwitch>] = []
    /// Teammates of an agent team that went idle (`TeammateIdle`), oldest first, one entry per teammate.
    var idleTeammates: [Stamped<Teammate>] = []
    /// Tool calls that failed in a row (`PostToolUseFailure`), per agent: the main loop's under "", each subagent's
    /// under its `agent_id`. A batch in which not every call failed puts an agent's count back to nothing.
    var failureStreaks: [String: Int] = [:]
    /// The failures heard since each agent's last batch boundary, which the next `PostToolBatch` is weighed against.
    var failuresSinceBatch: [String: Int] = [:]
    /// The tool that failed last, and when.
    var lastFailure: Stamped<String>?
    /// Whether this session reports batch boundaries (`PostToolBatch`). Without them a run of failures cannot be
    /// told from failures with successes between them, so a session that has sent none is never called stuck.
    var batches = false
    /// Cursor's way of saying the same, since it has no batch boundary: whether this chat reports each command's
    /// end (`afterShellExecution`), and whether one has just ended with what is heard next still to say if it
    /// failed (SessionTracker.apply).
    var commandEnds = false
    var commandEnded = false
    /// Whether the run of failures standing has been said (`SessionTracker.Outcome.trouble`): a run is news once,
    /// and a wait in the middle of it, a prompt, a nudge or one of Cursor's own cards, does not make it news again.
    var stuckSaid = false
    /// Tool calls auto mode denied in this turn (`PermissionDenied`), oldest first, at most `SessionTracker.denialLimit`.
    var denials: [Stamped<Denial>] = []
    /// Whether the wait standing is an MCP server's request for input (`Elicitation`), and which server's.
    var waitsOnMCP = false
    var mcpServer: String?
    /// Whether the wait standing is a background session's: the `agent_needs_input` notification, which the hooks
    /// reference (2026-09-24) defines as "a background session starts waiting on your input while agent view is
    /// open". It lands on the foreground session's id, whose own loop keeps running batches and starting agents
    /// while that session is blocked, so neither is proof the wait is over; `agent_completed` is, and so is the
    /// turn ending. Cleared with every end of the wait, like `waitsOnMCP`.
    var waitsOnAgent = false
    /// Whether the session's working directory is a git worktree, as its last event with a directory said.
    var worktree = false

    init(id: String, tool: ToolID = .claude, project: String?, state: State, started: Date, lastEvent: Date, turnStarted: Date?, branch: String? = nil,
         prURL: String? = nil, permissionMode: String? = nil, host: String? = nil) {
        self.id = id
        self.tool = tool
        self.project = project
        self.state = state
        self.started = started
        self.lastEvent = lastEvent
        self.turnStarted = turnStarted
        self.branch = branch
        self.prURL = prURL
        self.permissionMode = permissionMode
        self.host = host
    }

    var isWaiting: Bool {
        if case .waiting = state { return true }
        return false
    }

    var isWorking: Bool {
        if case .working = state { return true }
        return false
    }

    /// The assistant's short name on the row's chip: the tool's, or "Cowork" for a Claude Cowork task, which is a
    /// Claude session (it spends the Claude plan and lights the Claude ring) that Claude Code did not run.
    var assistantName: String { source == .coworkLog ? CoworkSessions.shortName : tool.displayName }

    /// The product's name in a sentence, a banner or an announcement: "Claude Code", or "Claude Cowork".
    var productName: String { source == .coworkLog ? CoworkSessions.productName : tool.productName }
    /// The longest run of failed tool calls among the session's agents.
    var failureStreak: Int { failureStreaks.values.max() ?? 0 }

    /// Whether the session may be stuck: it is mid-turn, it reports batch boundaries (or, for Cursor, each
    /// command's end), `SessionTracker.stuckAfter` tool calls or more have failed in a row with none succeeding
    /// between them, and the last of them failed inside `SessionTracker.stuckFor`. "May", because an agent working
    /// through a stubborn failure looks the same from here as one going round in a circle; the row and the notice
    /// both say so.
    func mayBeStuck(now: Date) -> Bool { isWorking && failing(now: now) }

    /// The run of failures behind `mayBeStuck`, whatever the session is doing: a run goes on through a wait, and
    /// only the row stops saying so while the session is not working.
    func failing(now: Date) -> Bool {
        guard batches || commandEnds, failureStreak >= SessionTracker.stuckAfter, let lastFailure else { return false }
        return now.timeIntervalSince(lastFailure.at) < SessionTracker.stuckFor
    }

    /// The newest model switch, when Claude Code made it by itself (a fallback), which is the one a reader did not
    /// ask for.
    var fellBack: Bool { modelSwitches.last?.value.isFallback == true }

    /// The finish this session is still entitled to claim, or nil. Guarding on `.idle` is what stops a mark left by
    /// an earlier turn being read as the present one; reading it against the clock rather than latching it is what
    /// means a Mac that slept through the hold wakes with the state already over rather than with a colour to
    /// clean up.
    func finish(now: Date) -> ToolSignal.Finish? {
        guard case .idle = state, let finished, now.timeIntervalSince(finished.at) < SessionTracker.finishedHold else { return nil }
        return finished
    }

    /// What a row calls the session: the prompt's first line when the hook sent one, else the name Claude Code's
    /// status line carries (`--name`, `/rename` or its own title). Both are held only while Preferences.sessionTitles
    /// is on, so a nil here is either "nothing said yet" or "the user asked not to show it".
    /// The session with nothing of a prompt left in it: no title, no session name, its task list's statuses
    /// without their words, its idle teammates by opaque key. What SessionTracker.clearTitles makes of every session,
    /// and UsageStore.dropTitles of the copy an open notice holds (AttentionNotice), which the tracker never sees.
    func withoutTitles() -> AgentSession {
        var session = self
        session.title = nil
        session.sessionName = nil
        session.todos = session.todos?.withoutContent()
        session.idleTeammates = session.idleTeammates.map { entry in
            guard let name = entry.value.name else { return entry }
            return Stamped(value: Teammate(key: Teammate.opaqueKey(for: name), name: nil), at: entry.at)
        }
        // What a subagent was asked to do is the session's work in other words.
        session.agentDetails = session.agentDetails.mapValues { detail in
            var detail = detail
            detail.name = nil
            return detail
        }
        return session
    }

    var displayTitle: String? {
        if let title, !title.isEmpty { return title }
        if let sessionName, !sessionName.isEmpty { return sessionName }
        return nil
    }

    /// "notchmeter", or "notchmeter@devbox" for a remote session.
    var displayName: String? {
        guard let project else { return host.map { "@\($0)" } }
        return host.map { "\(project)@\($0)" } ?? project
    }

    /// The pull request's page, accepted only as an ordinary web link. `prURL` is `pr.url` from Claude Code's
    /// status-line JSON, forwarded by `--statusline` over the hook socket (HookSocket.swift; a distributed
    /// notification any local process could post until 0.6.0). The socket vouches for the sender being a copy of
    /// this app's binary, not for the string: Claude Code, a rewritten hook or settings file, or any same-user
    /// process that runs `Notchmeter --statusline` itself still chooses what the payload says, and the panel hands
    /// it straight to NSWorkspace when the arrow button is clicked; without this gate a `file:///Volumes/X/Setup.app`
    /// or a third-party app's custom scheme drew the familiar PR button and launched whatever it named. Every
    /// reader of the link, the panel button, `prNumber` and the report's `pr` field, goes through here so the check
    /// lives in one place rather than at each button; the report used to export the raw string, so an address the
    /// panel refused still reached the local API, the command-line tool and the MCP server (0.5.0).
    var prLink: URL? {
        guard let prURL, let url = URL(string: prURL),
              let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http",
              let host = url.host, !host.isEmpty else { return nil }
        return url
    }

    /// "#12" from a pull request URL's last path component.
    var prNumber: String? {
        guard let last = prLink?.lastPathComponent, Int(last) != nil else { return nil }
        return "#\(last)"
    }

    /// How long the session has been in its current state.
    func stateDuration(now: Date) -> TimeInterval? {
        switch state {
        case .idle: nil
        case .working(let since), .waiting(let since): now.timeIntervalSince(since)
        }
    }
}

/// The per-session state machine fed by the hooks: SessionStart adds a session, UserPromptSubmit starts a turn,
/// a permission prompt or a question makes it wait, agent_completed or an answered elicitation resumes it, Stop
/// (or a StopFailure) ends the turn, SessionEnd removes it; SubagentStart and SubagentStop count the agents under
/// it. The names are Claude Code's; Cursor's parser puts its events onto them before they arrive here, so there is
/// one grammar. A wait expires after ten minutes, as does an agent nothing has been heard from; a session nothing
/// has been heard from for four hours is dropped. Claude Cowork's tasks, which have no hook, come in beside them
/// through `observeCowork`, read from the Claude app's own files. Pure, so it is pinned by tests.
struct SessionTracker: Equatable, Sendable {
    struct Outcome: Equatable, Sendable {
        /// A turn ended: the session and how long the turn ran.
        var finished: (session: AgentSession, turn: TimeInterval)?
        /// A session began waiting on the user.
        var startedWaiting: AgentSession?
        /// Sessions that stopped waiting (resumed, stopped or ended), so their notices can be withdrawn.
        var stoppedWaiting: [String] = []
        /// The session stopped because the limit was hit.
        var limitHit: AgentSession?
        /// Claude Code resumed from its own quota wait, so the meter is worth a fresh read.
        var quotaResumed = false
        /// A session began holding for a decision its hook is waiting on: the store keeps the reply and the
        /// panel shows the request.
        var requested: (session: AgentSession, request: PendingRequest)?
        /// Requests that ended without a decision from the app (the session moved on or ended), by session and
        /// request id, so their parked replies can be released and the panel told.
        var requestsEnded: [EndedRequest] = []
        /// Something the session ran into that is worth a notice without being a wait (SessionTrouble): a
        /// compaction Claude Code began by itself, a run of failures reaching `stuckAfter`, or the turn's first
        /// auto-mode denial.
        var trouble: (session: AgentSession, trouble: SessionTrouble)?

        static func == (lhs: Outcome, rhs: Outcome) -> Bool {
            lhs.finished?.session == rhs.finished?.session && lhs.finished?.turn == rhs.finished?.turn && lhs.startedWaiting == rhs.startedWaiting
                && lhs.stoppedWaiting == rhs.stoppedWaiting && lhs.limitHit == rhs.limitHit && lhs.quotaResumed == rhs.quotaResumed
                && lhs.requested?.session == rhs.requested?.session && lhs.requested?.request == rhs.requested?.request
                && lhs.requestsEnded == rhs.requestsEnded
                && lhs.trouble?.session == rhs.trouble?.session && lhs.trouble?.trouble == rhs.trouble?.trouble
        }
    }

    struct EndedRequest: Equatable, Sendable {
        let sessionID: String
        let requestID: String
    }

    static let waitingTimeout: TimeInterval = 600
    /// How long a pending request may stand before `expire` drops it: the socket's own hold cap
    /// (`HookSocket.Listener.holdCap`), since a request the app has stopped holding a reply for is one the
    /// terminal has already taken back. The app's own, shorter hold (Preferences.promptHoldSeconds) is what ends
    /// a request in practice; this is the backstop for one the store never got to answer.
    static let pendingTimeout: TimeInterval = 600
    /// `ToolSignal.heldFor`, named here so `expire` and the tests read one constant rather than reaching across
    /// files for it.
    static let finishedHold = ToolSignal.heldFor
    static let agentTimeout: TimeInterval = 600
    static let staleAfter: TimeInterval = 4 * 3600
    /// How long an idle session stays on the list with nothing heard from it before `expire` sets it aside as a
    /// removal would (`dismissed`): a terminal left open and a Cursor conversation closed without a word both look
    /// like this, and four hours of rows for them was clutter. It comes back whole with its next event.
    static let idleAfter: TimeInterval = 30 * 60
    /// How long after a hook's `SessionEnd` the scan leaves that session id alone (`ended`). Claude Code runs the
    /// hook on its way out, while its process is still there and before its `sessions/<pid>.json` goes ("removed
    /// when its session exits", the Claude directory page, read 2026-09-24), so a scan inside that window still
    /// finds the session and put a fresh detected row where the ended one had been, for the one scan until the
    /// next took it off again: a flicker on the card and an added/removed pair in the oracle. Fifteen seconds is
    /// several scans at the running pace (3 s) and far past any teardown; a session file started after the end is
    /// a new session under a reused id (`claude --resume`) and is taken whatever the clock says.
    static let endedGrace: TimeInterval = 15
    static let unknownSession = "unknown"
    /// How many tool calls must fail in a row, none succeeding between them, before a session is called one that
    /// may be stuck. One failure is a test the agent is fixing; two or three are an agent trying variations; five
    /// with nothing working between them is a loop worth a look. Measured as calls rather than batches, so five
    /// parallel calls that all fail in one step count the same as five steps that each fail once.
    static let stuckAfter = 5
    /// How long after its last failure a streak still says "may be stuck": a turn that has gone quiet since is
    /// doing something else, or waiting, and the flag would be stale.
    static let stuckFor: TimeInterval = 600
    /// The most model switches, idle teammates and denials a session keeps: a row lists them, and a list longer
    /// than a notch can show says nothing the first few do not.
    static let switchLimit = 8
    static let teammateLimit = 16
    static let denialLimit = 20

    private(set) var sessions: [String: AgentSession] = [:]
    /// Sessions the user removed from the list (`dismiss`, 0.7.7): out of every count, ring and row, but kept whole
    /// so the next event from one puts it back exactly as it was, turn and all. A conversation closed in Cursor
    /// sends no end, so without this it sat on the card for the four hours `staleAfter` allows.
    private(set) var dismissed: [String: AgentSession] = [:]
    /// The detected sessions the last scan kept, on the list or set aside (`detected`): the ones the next scan
    /// takes off again when their process is gone. A hook's event takes its session out of here for good.
    private(set) var scanned: Set<String> = []
    /// When a hook's `SessionEnd` last ended each session, for `endedGrace`; pruned by `expire`.
    private(set) var ended: [String: Date] = [:]
    /// The tools whose hook has ever reported. Kept per tool because a hook is proof about its own tool only: a
    /// Cursor event says nothing about how many Claude Code sessions there are, and a Claude ring told "zero
    /// sessions" on Cursor's word would go quiet on a window that is being spent.
    private(set) var hooksSeen: Set<ToolID> = []
    /// True once any hook event has arrived: the count is then a fact, not an absence of the hook.
    var hookSeen: Bool { !hooksSeen.isEmpty }

    var all: [AgentSession] { sessions.values.sorted { $0.lastEvent > $1.lastEvent } }
    var waiting: [AgentSession] { all.filter(\.isWaiting) }
    var working: [AgentSession] { all.filter(\.isWorking) }
    /// The sessions working on the hook's word, which is what the awake assertion holds the Mac for: a detected
    /// session's working, and a status line's row's, is a guess that can outlast its turn, and a guess does not
    /// keep a Mac out of sleep.
    var hookWorking: [AgentSession] { working.filter { !$0.isDetected } }
    var quotaWaiting: [AgentSession] { all.filter(\.quotaWait) }
    var count: Int { sessions.count }
    /// Subagents running under every session.
    var agentCount: Int { sessions.values.reduce(0) { $0 + $1.agents.count } }
    /// nil until any hook has reported anything.
    var knownCount: Int? { hookSeen ? sessions.count : nil }

    /// One tool's session count, and nil until that tool's own hook has reported: the input to the calm rule
    /// (Presence.level), which must not read another tool's silence as this tool's idleness.
    func knownCount(of tool: ToolID) -> Int? {
        hooksSeen.contains(tool) ? sessions.values.filter { $0.tool == tool }.count : nil
    }

    /// A session hit its limit within the last hour, or is held for a quota reset.
    func limitHit(now: Date) -> Bool {
        sessions.values.contains { $0.quotaWait || $0.limitHitAt.map { now.timeIntervalSince($0) < 3600 } ?? false }
    }

    /// A session hit its limit within the last hour, or is held for a quota reset, per tool: the same rule as
    /// `limitHit(now:)`, answered as the set of tools it is true of, so the advice line names the assistant whose
    /// session actually stopped rather than the one that happens to come first.
    ///
    /// `accounts` are the other logins the app meters by themselves: a session of one of those stopped on that
    /// login's limit, and naming the tool's own windows for it would be naming the wrong account's.
    func limitHitTools(now: Date, besides accounts: Set<String> = []) -> Set<ToolID> {
        Set(sessions.values.filter { !($0.account.map(accounts.contains) ?? false) }.filter { $0.quotaWait || $0.limitHitAt.map { now.timeIntervalSince($0) < 3600 } ?? false }.map(\.tool))
    }

    /// One tool's sessions waiting on the user, in no order, for the mark beside its ring. The dictionary is keyed
    /// by `key(tool:session:host:)`: the bare session id for Claude Code, as it always was, because the
    /// notification identifiers are built from that id; the tool's name in front of it for every other hook.
    /// These three read `sessions.values` rather than `all` because the drawing side asks them once per tool per
    /// pass, and sorting every session five times over to answer a count is work this file's own history says not
    /// to do. So this one does not sort either: its caller asks it for `.count`, and a sort it would throw away is
    /// the same work under another name.
    func waiting(of tool: ToolID) -> [AgentSession] {
        sessions.values.filter { $0.tool == tool && $0.isWaiting }
    }

    /// A copy holding only one tool's sessions, for the sessions line on that tool's card, which must not count a
    /// Cursor conversation on the Claude Code card or the other way round. `hooksSeen` is kept as it is: whether a
    /// hook has ever reported is a fact about the app, not about the tool asked for; `knownCount(of:)` is the
    /// per-tool question.
    func only(_ tool: ToolID) -> SessionTracker {
        var copy = self
        copy.sessions = sessions.filter { $0.value.tool == tool }
        return copy
    }

    /// The dictionary key. Claude Code's sessions keep the bare id (and `id@host`) they have always had, so nothing
    /// that logs, notifies or reports them changes; any other tool's id carries the tool's name in front
    /// ("cursor:conv-1", "codex:<uuid>", "gemini:<uuid>", "copilot:<id>", "kimi:<id>", "cursor:conv-1@devbox", "cursor:unknown"),
    /// so another assistant's session and a Claude session can never share an entry. The tool's typed home is still AgentSession.tool; the prefix is only a collision guard.
    /// The separator is a colon rather than a slash because `Notifier.identifier` is `session/<id>/<kind>`, and a
    /// slash inside the id would muddy it.
    static func key(tool: ToolID, session: String?, host: String?) -> String {
        let id = session.map { session in host.map { host in "\(session)@\(host)" } ?? session } ?? unknownSession
        return tool == .claude ? id : "\(tool.rawValue):\(id)"
    }

    /// Whether any of one tool's sessions is mid-turn, which is what releases a finished ring early: something is
    /// still running, so the user is not the bottleneck and the ring has nothing to ask of them.
    func isWorking(_ tool: ToolID) -> Bool { sessions.values.contains { $0.tool == tool && $0.isWorking } }

    /// The most recent turn one tool finished inside the hold, since a tool has one ring and may have several
    /// sessions.
    func finish(of tool: ToolID, now: Date) -> ToolSignal.Finish? {
        sessions.values.filter { $0.tool == tool }.compactMap { $0.finish(now: now) }.max { $0.at < $1.at }
    }

    /// When the earliest state still running stops being true, so one timer can retire it at the moment it expires
    /// rather than leaving it to the thirty-second reset sweep, which would clear it up to thirty seconds late — and
    /// a ring that said "just finished" thirty seconds after it stopped being true is exactly the small lie that
    /// makes a reader stop trusting the whole strip. Waits are included on the same footing even though the sweep
    /// would reach them in time: both are claims with an end, and one release path that retires every claim is
    /// easier to trust than two that between them cover the cases.
    func nextRelease(now: Date) -> Date? {
        var soonest: Date?
        for session in sessions.values {
            var due: Date?
            if let quiet = quietDue(session) {
                due = quiet
            } else if case .waiting(let since) = session.state {
                due = since.addingTimeInterval(Self.waitingTimeout)
            } else if let finished = session.finished {
                due = finished.at.addingTimeInterval(Self.finishedHold)
            }
            guard let due, due > now else { continue }
            soonest = soonest.map { Swift.min($0, due) } ?? due
        }
        return soonest
    }

    /// Cursor's in-turn events Notchmeter registers since 0.7.6 (HookVendor), read only as signs of life. Cursor
    /// runs `beforeShellExecution` as it executes a command, after any approval, so a command between its before
    /// and after is running rather than waiting.
    static let heartbeatEvents: Set<String> = ["beforeShellExecution", "afterShellExecution", "beforeMCPExecution", "afterMCPExecution",
                                               "afterFileEdit", "afterAgentThought", "afterAgentResponse"]

    /// How long a turn may go without a sign of life, with nothing running, before it is shown as a possible wait,
    /// by default. Long enough for a slow model step, short enough to be worth it for a command waiting on a click.
    static let quietAfterDefault: TimeInterval = 45
    /// The same, as set in Settings (Preferences.quietNudgeSeconds); the store keeps it in step.
    var quietAfter: TimeInterval = SessionTracker.quietAfterDefault
    /// Whether Cursor's own cards are being read from its window (*Mirror Cursor's cards* with the Accessibility
    /// permission; the store keeps it in step). Then a Cursor wait is seen as the card itself (cursorCardShown), as
    /// Claude Code's is heard from its hook, and a quiet turn is no longer guessed at: the guess only ever stood in
    /// for a card nobody could see, and seen it was a reminder that a turn might be quiet (2026-10-24). Only for a
    /// chat on this Mac: the mirror reads no window of a Cursor on another host, so a remote chat keeps the guess.
    var cursorCardsWatched = false

    /// The longest a learned quiet spell grows to: the top of the setting's range.
    static let quietSpellCap: TimeInterval = 600

    /// How long `session` may go quiet before it is a possible wait: the set spell, doubled for each false alarm
    /// it has given (three at most), never past `quietSpellCap` nor under the set spell.
    func quietSpell(_ session: AgentSession) -> TimeInterval {
        let doubled = quietAfter * Double(1 << Swift.min(session.quietFalseAlarms, 3))
        return Swift.max(quietAfter, Swift.min(doubled, Self.quietSpellCap))
    }

    /// When `session` becomes a possible wait, if it can: a working turn of an assistant that sends heartbeats and
    /// no waits of its own, with nothing running and not already nudged this turn.
    func quietDue(_ session: AgentSession) -> Date? {
        guard session.tool == .cursor, !(cursorCardsWatched && session.host == nil), session.heartbeats, session.commandsInFlight == 0, !session.quietNudge,
              session.turnStarted != nil, case .working = session.state else { return nil }
        return session.lastEvent.addingTimeInterval(quietSpell(session))
    }

    /// A Cursor card asking for the user (Run, a mode switch) is on screen for `id`: the turn is waiting, now, as a
    /// nudge the card itself proves, so the next sign of life ends it like any nudge. Returns the session when this
    /// started the wait, for its notification.
    mutating func cursorCardShown(_ id: String, now: Date) -> AgentSession? {
        guard var session = sessions[id], session.tool == .cursor, session.pending == nil else { return nil }
        let started = !session.isWaiting
        session.quietNudge = true
        session.cardWait = true
        if started {
            session.cardWaitFromIdle = session.state == .idle
            session.state = .waiting(since: now)
        }
        sessions[id] = session
        return started ? session : nil
    }

    /// The card is gone (answered in Cursor or from the notch) and nothing else has ended the wait yet.
    mutating func cursorCardGone(_ id: String, now: Date) -> Bool {
        guard var session = sessions[id], session.cardWait else { return false }
        session.cardWait = false
        let ended = session.isWaiting && session.pending == nil
        if ended { session.state = session.cardWaitFromIdle ? .idle : .working(since: now) }
        session.cardWaitFromIdle = false
        sessions[id] = session
        return ended
    }

    /// The turns that have gone quiet (`quietDue`) by `now`, each moved to a wait marked as a nudge, so the
    /// ring, the card and the notification can say it may be waiting. Returns the sessions just nudged.
    mutating func quietNudges(now: Date) -> [AgentSession] {
        var nudged: [AgentSession] = []
        for (id, var session) in sessions {
            guard let due = quietDue(session), due <= now else { continue }
            session.quietNudge = true
            session.state = .waiting(since: now)
            sessions[id] = session
            nudged.append(session)
        }
        return nudged
    }

    /// Takes a session off the list until it next sends an event. A session holding a request is not removed: the
    /// request is on the panel and has an answer of its own. Returns whether it was waiting, so its notice can go.
    @discardableResult
    mutating func dismiss(_ id: String) -> (removed: Bool, wasWaiting: Bool) {
        guard let session = sessions[id], session.pending == nil else { return (false, false) }
        sessions[id] = nil
        dismissed[id] = session
        return (true, session.isWaiting)
    }

    /// What `forget` took away: every session id, the ones that were waiting (their notices come down) and the
    /// requests they held (their parked replies are released, so the terminal asks).
    struct Forgotten: Equatable, Sendable {
        var sessions: [String] = []
        var waiting: [String] = []
        var requests: [EndedRequest] = []
    }

    /// One assistant's sessions gone at once, set-aside ones included, and its hook no longer counted as heard:
    /// its session reading was switched off (Preferences.sessionReadingOff), and with it off nothing of its
    /// sessions is held. Unlike `dismiss` nothing is kept to come back, and a session holding a request goes
    /// too, with the request handed back. `hooksSeen` loses the tool so the calm rule (Presence.level) reads its
    /// session count as unknown rather than as a proven zero, which would quieten a ring on a silence the app
    /// chose not to hear.
    @discardableResult
    mutating func forget(_ tool: ToolID) -> Forgotten {
        var forgotten = Forgotten()
        for (id, session) in sessions where session.tool == tool {
            forgotten.sessions.append(id)
            if session.isWaiting { forgotten.waiting.append(id) }
            if let pending = session.pending { forgotten.requests.append(EndedRequest(sessionID: id, requestID: pending.id)) }
            sessions[id] = nil
        }
        dismissed = dismissed.filter { $0.value.tool != tool }
        hooksSeen.remove(tool)
        forgotten.sessions.sort()
        forgotten.waiting.sort()
        forgotten.requests.sort { $0.requestID < $1.requestID }
        return forgotten
    }

    /// One session gone for good, on the list or set aside, with nothing kept to come back: a row that turned
    /// out to be a Cursor subagent's own chat (CursorSubagents), whose events are its parent's from then on. What
    /// it took with it is returned as `forget` returns it; nothing for a session the tracker does not hold.
    @discardableResult
    mutating func drop(_ id: String) -> Forgotten {
        var forgotten = Forgotten()
        dismissed[id] = nil
        guard let session = sessions.removeValue(forKey: id) else { return forgotten }
        forgotten.sessions = [id]
        if session.isWaiting { forgotten.waiting = [id] }
        if let pending = session.pending { forgotten.requests = [EndedRequest(sessionID: id, requestID: pending.id)] }
        return forgotten
    }

    /// Every idle session off the list at once: the ones not working, not waiting and not holding a request.
    @discardableResult
    mutating func dismissIdle() -> [String] {
        let idle = sessions.values.filter { !$0.isWorking && !$0.isWaiting && $0.pending == nil }.map(\.id)
        for id in idle { dismiss(id) }
        return idle
    }

    @discardableResult
    mutating func apply(_ message: Hook.Message, now: Date) -> Outcome {
        hooksSeen.insert(message.tool)
        var outcome = Outcome()
        outcome.stoppedWaiting = expire(now: now)
        let id = Self.key(tool: message.tool, session: message.sessionID, host: message.host)
        // A removed session that speaks again comes back as it was, and this event applies to it as usual.
        if let returning = dismissed.removeValue(forKey: id) { sessions[id] = returning }
        // The hook's word is the session's from here on: a row the scan found under the same id is taken over whole,
        // its start and any turn it saw running kept, and the scan never touches it again (`detected`).
        scanned.remove(id)
        if message.event == "SessionEnd" {
            if sessions[id]?.isWaiting == true { outcome.stoppedWaiting.append(id) }
            if let pending = sessions[id]?.pending { outcome.requestsEnded.append(EndedRequest(sessionID: id, requestID: pending.id)) }
            sessions[id] = nil
            // The process is still going as this arrives; the scan leaves the id alone for `endedGrace`.
            ended[id] = now
            return outcome
        }
        ended[id] = nil
        if sessions[id] == nil, message.host == nil { absorbDetected(tool: message.tool, project: message.project) }
        var session = sessions[id] ?? AgentSession(id: id, tool: message.tool, project: message.project, state: .idle, started: now, lastEvent: now,
                                                   turnStarted: nil, host: message.host)
        session.source = message.source
        if let project = message.project { session.project = project }
        if let project = message.project {
            session.project = project
            // Read from the same directory as the project, so a message that names the one says the other.
            session.worktree = message.worktree
        }
        if let branch = message.branch { session.branch = branch }
        if let mode = message.permissionMode { session.permissionMode = mode }
        if let mode = message.composerMode { session.composerMode = mode }
        if message.background { session.background = true }
        session.account = message.account
        if let planFile = message.planFile {
            // Another plan has not been built; the chat's first plan file changes nothing a Build already said.
            if let old = session.planFile, planFile != old { session.planBuilt = false }
            session.planFile = planFile
        }
        if message.planBuild { session.planBuilt = true }
        if let model = message.reportedModel, !session.modelFromStatusline { session.model = Hook.tidyModelName(model) }
        // An assistant that reports only a compaction's start (ToolID.reportsCompactionEnd) has finished it by the time
        // it sends anything else.
        if session.compacting != nil, message.event != "PreCompact", !message.tool.reportsCompactionEnd { session.compacting = nil }
        if let terminal = message.terminal, !terminal.isEmpty { session.terminal = session.terminal?.merging(terminal) ?? terminal }
        // A subagent's task calls reach the same hook under the parent's session id, carrying its `agent_id`: they
        // are its own plan, not the session's, so they never replace or change the list on the parent's row.
        if message.agentID == nil {
            if message.event == "UserPromptSubmit" { session.todos = session.todos?.sealedIfDone() }
            if let todos = message.todos { session.todos = todos.total > 0 ? todos : nil }
            if let change = message.task {
                let plan = (session.todos ?? TodoPlan(items: [])).applying(change)
                session.todos = plan.total > 0 ? plan : nil
            }
        }
        session.lastEvent = now
        let wasWaiting = session.isWaiting
        let hadPending = session.pending
        // Cursor sends no batch boundary. A command that ends sends afterShellExecution whether it worked or not,
        // and one that failed sends its PostToolUseFailure straight after (Cursor 3.23.12, 2026-10-04: within 25 ms,
        // six failed commands of six, and none after the one that worked). So a command failed when the very next
        // thing heard from the chat is that, and worked when it is anything else, which puts a run of failures
        // back to nothing as a batch in which something worked does. Anything heard between the two reads as a
        // success, and a failure heard at any other moment (a second copy of one, a call denied before it ran, a
        // Cursor that never says when a command ended) is no part of a run, so what cannot be told apart only
        // ever lowers the count.
        let commandFailed = session.commandEnded && message.event == "PostToolUseFailure" && message.toolFailure?.tool == Hook.Cursor.shellTool
        if session.commandEnded {
            session.commandEnded = false
            if !commandFailed {
                session.failureStreaks = [:]
                session.failuresSinceBatch = [:]
            }
        }
        switch message.event {
        case "SessionStart":
            session.pending = nil
            session.failureStreaks = [:]
            session.failuresSinceBatch = [:]
        case "UserPromptSubmit":
            session.state = .working(since: now)
            session.turnStarted = now
            session.commandsInFlight = 0
            session.quietNudge = false
            session.quotaWait = false
            session.limitHitAt = nil
            session.finished = nil
            session.pending = nil
            if !message.harnessTurn { session.title = message.title }
            // A new turn: the last one's denials and failures are the last one's, and a new instruction to the
            // lead of a team is the lead's cue to set its idle teammates going again.
            session.denials = []
            session.failureStreaks = [:]
            session.failuresSinceBatch = [:]
            session.waitsOnMCP = false
            session.waitsOnAgent = false
            if message.agentID == nil { session.idleTeammates = [] }
        case "Stop", "StopFailure":
            // The mark is set inside the state machine and above the notification's gate, so `notifyFinished` and
            // its minutes cannot silently decide what the rings show. A StopFailure is deliberately not a finish:
            // a turn that fell over on a rate limit has `limitHitAt` and an advice line of its own, and a ring
            // that congratulated it would be the kind of lie this whole state exists to avoid.
            if let turnStarted = session.turnStarted, message.event == "Stop" {
                outcome.finished = (session, now.timeIntervalSince(turnStarted))
                session.finished = ToolSignal.Finish(turn: now.timeIntervalSince(turnStarted), at: now)
            }
            session.state = .idle
            session.turnStarted = nil
            session.agents = [:]
            session.commandsInFlight = 0
            session.pending = nil
            // A Build that ended (stopped, or failed) before a task was started built nothing: the plan is as ready
            // as it was, and the row offers Build again.
            if session.planBuilt, !(session.todos?.items.contains { $0.status == .inProgress || $0.status == .completed } ?? false) {
                session.planBuilt = false
            }
            // A compaction that never reported its end did not outlive the turn it ran in.
            session.compacting = nil
            session.failureStreaks = [:]
            session.failuresSinceBatch = [:]
            session.waitsOnMCP = false
            session.waitsOnAgent = false
            if message.hitRateLimit {
                session.limitHitAt = now
                outcome.limitHit = session
            }
        case "SubagentStart":
            let agent = message.agentID ?? "agent-\(session.agents.count + 1)"
            session.agents[agent] = now
            // Whatever was known of an earlier subagent under this id is not this one's.
            session.agentDetails[agent] = message.agentCall.map { AgentDetail(call: $0) }
            // A session that has just started an agent is running its own loop, so it is not waiting on the user.
            // This is the only proof of an answered permission prompt the hook ever sends: Claude Code reports
            // the prompt and never the answer, so without it an approved prompt — or one auto mode settled by
            // itself — kept the hand up for the ten-minute timeout, through a turn that was plainly working.
            // A SubagentStop is deliberately not the same proof: a background agent can finish while the main
            // loop is genuinely held at a prompt. Nor is a start proof about a background session's wait
            // (`waitsOnAgent`): the foreground loop that started the agent is not the one that is blocked.
            // A call of Cursor's held for the notch is not answered this way: its hook is still waiting for the
            // answer, so none has been given, whatever starts beside it. A subagent's held call stands on its
            // conversation's row (CursorSubagents), where another subagent starting would otherwise take it down.
            if session.tool == .cursor, session.pending != nil { break }
            if session.isWaiting, !session.waitsOnAgent { session.state = .working(since: now) }
            session.pending = nil
        case "SubagentStop":
            if let agentID = message.agentID {
                // A stop that names its subagent ends that one or none. Until 0.9.22 one no longer listed (timed
                // out, or started before the app was listening) took the oldest of the others with it, which was
                // still running.
                session.agents[agentID] = nil
            } else if let oldest = session.agents.min(by: { $0.value < $1.value }) {
                session.agents[oldest.key] = nil
            }
        case "PostToolUse":
            // Registered for the task tools alone (HookVendor.matcher(for:)), and read for the task list only (above).
            // It is not taken as proof that a wait is over: Claude Code runs a batch of tool calls together, and a
            // task call, which never asks permission, can finish while another call in the same batch is held at a
            // prompt, so ending the wait here would drop the hand from a session that is still waiting. The batch
            // boundary below is that proof.
            break
        case "PreCompact":
            session.compacting = Stamped(value: message.compaction, at: now)
            // Only a compaction Claude Code began by itself is news: `/compact` is the user's own doing. The fill
            // the status line last reported goes with it, since that is the gauge the compaction is about to empty.
            if message.compaction == .auto { outcome.trouble = (session, .compacting(context: message.context ?? session.contextUsed)) }
        case "PostCompact":
            session.compacting = nil
            session.compactions += 1
            session.lastCompaction = Stamped(value: message.compaction, at: now)
            // The fill the status line last reported describes the conversation before it was summarised, so it is
            // no longer this session's figure; the next status line says what is left. Never estimated meanwhile.
            session.contextUsed = nil
        case "PostModelSwitch":
            if let change = message.modelSwitch {
                session.model = Hook.modelDisplayName(change.to)
                // A resume restoring the model it had, or a switch to the model already running, changes nothing
                // worth a line in the record.
                if change.from != change.to {
                    session.modelSwitches.append(Stamped(value: change, at: now))
                    if session.modelSwitches.count > Self.switchLimit { session.modelSwitches.removeFirst(session.modelSwitches.count - Self.switchLimit) }
                }
            }
        case "TeammateIdle":
            let teammate = message.teammate ?? Teammate(key: "", name: nil)
            session.idleTeammates.removeAll { $0.value.key == teammate.key }
            session.idleTeammates.append(Stamped(value: teammate, at: now))
            if session.idleTeammates.count > Self.teammateLimit { session.idleTeammates.removeFirst(session.idleTeammates.count - Self.teammateLimit) }
        case "PostToolUseFailure":
            // An abort is something that happened to the agent rather than something it tried, so it is not
            // counted towards a run of failures. Nor is a failure whose payload the command read only to its head
            // (`Hook.Message.truncated`): `is_interrupt` sits past the cut, so an aborted large call would count as
            // a try, and its `agent_id` may be past it too, so a subagent's failure would count on the main loop;
            // an unknown is never what makes a session look stuck.
            // And of Cursor's failures, only a command's, heard straight after that command ended (above): its other
            // tools report no success to weigh a failure against, a read that worked least of all, and it reads a
            // file before creating it, which fails every time.
            if let failure = message.toolFailure, !failure.interrupt, !message.truncated, session.tool != .cursor || commandFailed {
                let agent = message.agentID ?? ""
                session.failureStreaks[agent, default: 0] += 1
                session.failuresSinceBatch[agent, default: 0] += 1
                session.lastFailure = Stamped(value: failure.tool, at: now)
            }
        case Hook.batchEvent:
            // Every call in the batch has resolved. For the agent it belongs to, a batch in which not every call
            // failed is progress, and its run of failures starts again; a batch whose size is unknown (a payload
            // too large to read whole, which a batch of failures rarely is) counts as progress too, so an unknown
            // is never what makes a session look stuck.
            session.batches = true
            let agent = message.agentID ?? ""
            let failed = session.failuresSinceBatch.removeValue(forKey: agent) ?? 0
            if !(message.batchSize.map { $0 > 0 && failed >= $0 } ?? false) { session.failureStreaks[agent] = nil }
            // And a permission prompt raised by a call in the main loop's batch has been answered, since the batch
            // could not resolve without it: the one proof of an answered prompt besides a subagent starting (above).
            // A request the notch is holding cannot be answered this way (its batch waits on it), a subagent's
            // batch says nothing about the main loop's prompt, and a background session's wait (`waitsOnAgent`) is
            // not the main loop's at all: the foreground keeps running batches while that session is blocked.
            if message.agentID == nil, session.isWaiting, session.pending == nil, !session.waitsOnMCP, !session.waitsOnAgent, !session.quietNudge {
                session.state = .working(since: now)
            }
        case "PermissionDenied":
            if let denial = message.denial {
                if session.denials.isEmpty { outcome.trouble = (session, .blocked(tool: denial.tool)) }
                session.denials.append(Stamped(value: denial, at: now))
                if session.denials.count > Self.denialLimit { session.denials.removeFirst(session.denials.count - Self.denialLimit) }
            }
        case "ElicitationResult":
            // The user answered an MCP server: the wait its request began is over. A request of another kind
            // standing on the session is a wait of its own and stays.
            if session.pending == nil || session.pending?.kind.isElicitation == true {
                if session.isWaiting { session.state = .working(since: now) }
                session.pending = nil
            }
            session.waitsOnMCP = false
        case "CwdChanged":
            // The project, branch and worktree the new directory gives were taken above.
            break
        // A call held for the notch (*Require notch approval*) is a request, not a sign of life: it takes the
        // request path below and waits until it is answered.
        case _ where Self.heartbeatEvents.contains(message.event) && message.request == nil:
            // In-turn activity: a turn shown as a possible wait was not waiting after all, or has been answered.
            session.heartbeats = true
            // What ends a run of failures in a Cursor chat: an edit that landed or an MCP call that returned, now;
            // a command that ended, once what follows shows it did not fail (above).
            switch message.event {
            case "afterShellExecution":
                session.commandEnds = true
                session.commandEnded = true
            case "afterFileEdit", "afterMCPExecution":
                session.failureStreaks = [:]
                session.failuresSinceBatch = [:]
            default:
                break
            }
            if message.event == "beforeShellExecution" || message.event == "beforeMCPExecution" {
                session.commandsInFlight += 1
            } else if message.event == "afterShellExecution" || message.event == "afterMCPExecution" {
                session.commandsInFlight = Swift.max(0, session.commandsInFlight - 1)
            }
            if session.pending != nil {
                // A request the notch still holds is answered by its own answer, not by another sign of life (a
                // thought, or a second call running beside the held one).
            } else if session.quietNudge, session.isWaiting, session.cardWait {
                // A wait Cursor's own card proved (CursorAccessibility) was no false alarm, whatever ended it. A
                // subagent's sign of life ends nothing here (CursorSubagents): the card may be the chat's own, a
                // question asked while a subagent works on behind it, and a card that has been answered ends the
                // wait by going (cursorCardGone).
                if message.agentID == nil { session.state = .working(since: now) }
            } else if !session.quietNudge, session.isWaiting, message.tool == .cursor {
                // A call handed back to Cursor's own prompt left the chat waiting with nothing held; Cursor going
                // on is the answer having been given there.
                session.state = .working(since: now)
            } else if session.quietNudge, session.isWaiting {
                // A command starting is the approval the nudge was for, and takes one false alarm back, so a
                // session that was slow once does not keep its longest spell for the rest of the conversation;
                // anything else means the turn was only slow, and the next quiet spell for this session is longer.
                if message.event == "beforeShellExecution" || message.event == "beforeMCPExecution" {
                    session.quietFalseAlarms = Swift.max(0, session.quietFalseAlarms - 1)
                } else {
                    session.quietFalseAlarms += 1
                }
                session.state = .working(since: now)
            }
        default:
            if message.needsInput {
                if !session.isWaiting { outcome.startedWaiting = session }
                session.state = .waiting(since: now)
                // An MCP server asking for input is named on the row for as long as its wait stands. The dialog's
                // own notification follows the event a few seconds later and is the same wait (and, from an install
                // without the event, the only word of it, naming no server); any other wait is not this one.
                if message.event == "Elicitation" {
                    session.waitsOnMCP = true
                    session.mcpServer = message.mcpServer
                } else if message.notificationType.map(Hook.elicitationNotificationTypes.contains) ?? false {
                    if !session.waitsOnMCP { session.mcpServer = nil }
                    session.waitsOnMCP = true
                } else {
                    session.waitsOnMCP = false
                }
                // A background session's wait is remembered for as long as any wait stands: a prompt of the main
                // loop's own raised beside it is ended by its batch, and this one is not.
                if message.notificationType == Hook.agentInputNotificationType { session.waitsOnAgent = true }
            } else if message.clearsWaiting, session.isWaiting {
                session.state = .working(since: now)
            }
            if message.clearsWaiting { session.pending = nil }
            if message.waitsOnQuota { session.quotaWait = true }
            if message.resumesFromQuota {
                session.quotaWait = false
                session.limitHitAt = nil
                outcome.quotaResumed = true
            }
            // A request the hook is holding the session for. It replaces whatever request stood before it (the
            // hook process behind that one is gone, or is about to be answered nothing), and it is a wait
            // whatever the vendor's `needsInput` said, because the assistant cannot go on until it is answered.
            // A request whose id is already standing, on this session or another, is a replayed line (ids are
            // UUIDs the hook generated): the first keeps its place and its `since`, and this one is reported as
            // nothing, so the store releases its connection at once and it lands as the display-only wait.
            // A fresh request on a session already waiting with none standing starts a wait of its own: the
            // assistant has moved on to a new tool call, so the wait before it was answered in the terminal (no
            // hook reports that), and this one is announced under its own kind rather than folded into the old.
            // Cursor can hold two calls at once for one chat (calls made side by side, a subagent's under its
            // parent's conversation). The one on the card keeps it: were the newcomer to take its place, an Allow
            // aimed at the first would land on the second. The newcomer is reported as nothing, so its hook hands
            // it to Cursor's own prompt.
            let displaced = message.tool == .cursor && hadPending != nil && message.request.map { $0.id != hadPending?.id } == true
            if let request = message.request, !displaced {
                let standing = session.pending?.id == request.id || sessions.values.contains { $0.pending?.id == request.id }
                if !session.isWaiting || (!standing && hadPending == nil) { outcome.startedWaiting = session }
                session.state = .waiting(since: now)
                // A request is a wait the assistant stated, whatever a quiet spell had guessed before it.
                session.quietNudge = false
                session.cardWait = false
                // A held Cursor call is in flight from the hold on, so the quiet-turn guess does not fire on the
                // command it allowed running long.
                if !standing, Hook.Cursor.decisionEvents.contains(message.event) { session.commandsInFlight += 1 }
                if !standing {
                    let pending = PendingRequest(id: request.id, kind: request.kind, since: now)
                    session.pending = pending
                    outcome.requested = (session, pending)
                }
            }
        }
        if let hadPending, session.pending?.id != hadPending.id {
            outcome.requestsEnded.append(EndedRequest(sessionID: id, requestID: hadPending.id))
        }
        if wasWaiting, !session.isWaiting { outcome.stoppedWaiting.append(id) }
        if !session.isWaiting {
            session.cardWait = false
            session.waitsOnMCP = false
            session.waitsOnAgent = false
        }
        // A run of failures reaching the threshold is news once, the moment it does; the flag then stays on the row
        // until a call succeeds, the turn ends or the last failure is `stuckFor` old. Once for the run, not once
        // each time the session is working again: a wait in the middle of a run is routine (a permission prompt,
        // and for Cursor a nudge or its own Run card before every command), and the run is the same run after it.
        if !session.failing(now: now) {
            session.stuckSaid = false
        } else if !session.stuckSaid, session.mayBeStuck(now: now), outcome.trouble == nil {
            session.stuckSaid = true
            outcome.trouble = (session, .stuck(failures: session.failureStreak))
        }
        if !session.agentDetails.isEmpty {
            // An event of a subagent's own chat: the subagent is at work, and the model the chat names is its own.
            if message.event != "SubagentStart", let chat = message.agentID,
               let agent = session.agentDetails.first(where: { $0.value.chat == chat })?.key {
                session.agentDetails[agent]?.heard = now
                if let model = message.agentModel { session.agentDetails[agent]?.model = Hook.tidyModelName(model) }
            }
            // A subagent that has gone (stopped, timed out, or its turn ended) takes what was known of it.
            if session.agentDetails.keys.contains(where: { session.agents[$0] == nil }) {
                session.agentDetails = session.agentDetails.filter { session.agents[$0.key] != nil }
            }
        }
        sessions[id] = session
        return outcome
    }

    /// Whether this tracker says anything `other` does not, once each session's `lastEvent` moving by less than
    /// `slack` is set aside: what the store asks before it publishes a batch boundary, which arrives once per model
    /// step and usually changes nothing but that clock (UsageStore.hookReceived). Every other field counts, so a
    /// boundary that ends a wait, clears a run of failures or first says the session reports batches is published
    /// at once.
    func differs(from other: SessionTracker, slack: TimeInterval) -> Bool {
        guard hooksSeen == other.hooksSeen, dismissed == other.dismissed, Set(sessions.keys) == Set(other.sessions.keys) else { return true }
        for (id, session) in sessions {
            guard var old = other.sessions[id] else { return true }
            if abs(session.lastEvent.timeIntervalSince(old.lastEvent)) < slack { old.lastEvent = session.lastEvent }
            if old != session { return true }
        }
        return false
    }

    /// The sessions that may be stuck at `now` (`AgentSession.mayBeStuck`), by id: what the store compares before
    /// and after a change, so a "may be stuck" notice comes down the moment its streak ends, however it ends.
    /// Whether the session `message` is about has a row the hook owns: not absent, and not one only the process
    /// scan found (`scanned`).
    func holdsRow(for message: Hook.Message) -> Bool {
        let id = Self.key(tool: message.tool, session: message.sessionID, host: message.host)
        return sessions[id] != nil && !scanned.contains(id)
    }

    func stuck(now: Date) -> Set<String> {
        Set(sessions.values.filter { $0.mayBeStuck(now: now) }.map(\.id))
    }

    /// The sessions with a compaction running (`AgentSession.compacting`), by id: compared the same way before and
    /// after a change, so an "is compacting" notice comes down when the compaction ends, however it ends
    /// (`PostCompact`, the turn's end, the sweep retiring one that never reported its end, or the session going).
    func compacting() -> Set<String> {
        Set(sessions.values.filter { $0.compacting != nil }.map(\.id))
    }

    /// Every request still standing, with the session it stands on, newest first.
    func pending(now: Date) -> [(session: AgentSession, request: PendingRequest)] {
        sessions.values.compactMap { session in session.pending.map { (session, $0) } }
            .filter { now.timeIntervalSince($0.request.since) < Self.pendingTimeout }
            .sorted { $0.request.since > $1.request.since }
    }


    /// A Cursor chat's task list as its transcript and plan file give it (UsageStore.cursorPlanRead), with the
    /// plan's file and whether the list is no longer the plan the row knew. It is a reading of files, not an event
    /// from the chat, so nothing else about the session moves: not its clock, its state, nor a compaction under
    /// way. A list whose every task was cancelled is kept, since that is how the row knows the plan was cancelled.
    mutating func cursorPlan(_ id: String, todos: TodoPlan, planFile: String?, replaced: Bool) {
        guard var session = sessions[id] else { return }
        if replaced {
            session.planFile = nil
            session.planBuilt = false
        }
        if let planFile {
            if let old = session.planFile, planFile != old { session.planBuilt = false }
            session.planFile = planFile
        }
        session.todos = todos.items.isEmpty ? nil : todos
        sessions[id] = session
    }

    /// Ends the request `requestID`, because the app answered it or handed it back to the terminal. A decision
    /// the assistant acts on puts the session back to work, since nothing else will say so until its next event;
    /// a pass leaves it waiting, because the terminal is now asking. Returns the session the request stood on, or
    /// nil when no session holds that id: a decision can only land on a request the tracker is showing.
    @discardableResult
    mutating func resolve(requestID: String, resumes: Bool, now: Date) -> AgentSession? {
        guard let entry = sessions.first(where: { $0.value.pending?.id == requestID }) else { return nil }
        var session = entry.value
        session.pending = nil
        if resumes, session.isWaiting { session.state = .working(since: now) }
        if !session.isWaiting {
            session.waitsOnMCP = false
            session.waitsOnAgent = false
        }
        session.lastEvent = now
        sessions[entry.key] = session
        return session
    }

    /// Cursor's own word about a subagent `id` is running (CursorSubagents): the chat it runs as, found by the
    /// tool call that started it, and Cursor's name for that chat, which is the few words the subagent was
    /// started with. Nothing happens for a session that is not on the list or a call no running subagent was
    /// started by; a name already held stays when none is given.
    mutating func describeAgent(on id: String, call: String, chat: String, name: String?) {
        guard var session = sessions[id],
              let agent = session.agents.keys.first(where: { session.agentDetails[$0]?.call == call }) ?? (session.agents[call] != nil ? call : nil)
        else { return }
        var detail = session.agentDetails[agent] ?? AgentDetail()
        detail.chat = chat
        if let name { detail.name = name }
        guard detail != session.agentDetails[agent] else { return }
        // A chat is one subagent's at a time: one started again runs as the chat it had, under a new call, and a
        // line still standing for its earlier run is that chat's no longer.
        for (other, earlier) in session.agentDetails where other != agent && earlier.chat == chat { session.agentDetails[other]?.chat = nil }
        session.agentDetails[agent] = detail
        sessions[id] = session
    }

    /// Cursor's own name for a chat (CursorChatNames), held as the session's name so a prompt title still comes
    /// first. Set on a session set aside as well, so one that comes back has it; a session gone altogether is not
    /// brought back for a name.
    mutating func name(_ id: String, _ name: String) {
        if sessions[id] != nil { sessions[id]?.sessionName = name } else if dismissed[id] != nil { dismissed[id]?.sessionName = name }
    }

    /// Drops every title, session name, task-list text and teammate name held: *Show what a session is working on*
    /// was turned off, and with it off nothing of a prompt is held anywhere in the app (docs/hooks.md), not only
    /// nothing new. Set-aside sessions too: one that comes back must not bring a title the setting has since
    /// forbidden. A task list keeps its statuses, which are counts and not words, and an idle teammate its opaque
    /// key, so the count of them stays right.
    mutating func clearTitles() {
        sessions = sessions.mapValues { $0.withoutTitles() }
        dismissed = dismissed.mapValues { $0.withoutTitles() }
    }

    /// A status-line update is proof the session is alive; its project, branch and pull request are taken. Only
    /// Claude Code has a status line, and its key is the bare id, so no `key(tool:session:host:)` is needed here.
    /// The status line's per-session figures. The model, the name and the line counts are Claude Code's running
    /// values and replace what was held; the prompt-cache object is priced here at the session model's
    /// cache-write rate (`PromptCacheStats`), so the tracker holds a figure the card can show without pricing. The
    /// context fill is the session's own, for the gauge on its row; a payload without one keeps the last one held.
    mutating func statusline(sessionID: String?, project: String?, branch: String? = nil, prURL: String? = nil, model: String? = nil,
                             sessionName: String? = nil, linesAdded: Int? = nil, linesRemoved: Int? = nil,
                             promptCache: Statusline.PromptCache? = nil, contextUsed: Double? = nil, now: Date) {
        guard let sessionID else { return }
        expire(now: now)
        // A removed or aged-out session that redraws its status line is back, as `apply` brings one back: made anew
        // here, it lost its title and figures, and the set-aside copy overwrote it at the next hook event.
        if let returning = dismissed.removeValue(forKey: sessionID) { sessions[sessionID] = returning }
        var session: AgentSession
        if let existing = sessions[sessionID] {
            session = existing
        } else {
            // Made by the status line alone: its figures are Claude Code's own, but nothing here says when a turn
            // starts or ends, so the scan says whether it is working (`detected`) and the card marks it as found
            // without the hook until a hook event makes it the hook's (SessionSource.statusline).
            session = AgentSession(id: sessionID, project: project, state: .idle, started: now, lastEvent: now, turnStarted: nil)
            session.source = .statusline
        }
        if session.project == nil { session.project = project }
        if let branch { session.branch = branch }
        session.prURL = prURL ?? session.prURL
        if let model {
            session.model = model
            session.modelFromStatusline = true
        }
        if let sessionName { session.sessionName = sessionName }
        if let linesAdded { session.linesAdded = linesAdded }
        if let linesRemoved { session.linesRemoved = linesRemoved }
        if let contextUsed, contextUsed.isFinite { session.contextUsed = Swift.min(1, Swift.max(0, contextUsed)) }
        if let promptCache { session.promptCache = PromptCacheStats(promptCache, model: model ?? session.model) }
        session.lastEvent = now
        sessions[sessionID] = session
    }

    // MARK: - Sessions found without the hook

    /// What one scan changed, for the oracle's `detection` line (docs/testing.md): the rows it put on the list and
    /// took off, and the detected rows working now.
    struct DetectionChange: Equatable, Sendable {
        var added: [String] = []
        var removed: [String] = []
        var working: [String] = []
        var workingChanged = false

        var isEmpty: Bool { added.isEmpty && removed.isEmpty && !workingChanged }
    }

    /// An assistant and a project on this Mac: what a process-keyed row and a hook's session are matched on.
    private struct Slot: Hashable {
        let tool: ToolID
        let project: String?
    }

    /// Busy first, then the most recently active: the order a hook's session accounts for the processes of its
    /// project in, since the one the hook is hearing from is the one doing something.
    private static func busiestFirst(_ a: DetectedSession, _ b: DetectedSession) -> Bool {
        if a.busy != b.busy { return a.busy }
        if a.lastActivity != b.lastActivity { return a.lastActivity > b.lastActivity }
        return a.key < b.key
    }

    /// Takes one scan's rows (SessionDetector). The hook always wins:
    ///
    /// - A row under an id the hook has reported (on the list or set aside) is not the scan's: the hook's session
    ///   stands, however much more the scan knows about it. A row the status line alone made (`Source.statusline`)
    ///   is the scan's for its state: the status line reports figures and never a turn, so the scan's working or
    ///   idle goes onto it as onto a detected row, while the model, the name and the context fill the status line
    ///   gave it stand.
    /// - An id the hook ended inside `endedGrace` is left alone: Claude Code sends `SessionEnd` while its process
    ///   and session file are still there, and a scan in that window would put the row straight back. A session
    ///   file started after the end is a new session under a reused id, and is taken.
    /// - A process-keyed row (`DetectedSession.exact` false) cannot be matched by id, so the hook's sessions of the
    ///   same assistant and project on this Mac account for that many of its processes, busiest first, and only the
    ///   rest are rows. Two Codex sessions in one repository with one of them reporting through the hook are one
    ///   hook row and one detected row, never three. A hook session set aside still accounts for its process while
    ///   it is working or has spoken inside `idleAfter`, so removing a hook row does not conjure a detected twin;
    ///   older than that it accounts for nothing: Cursor and Codex send no end when a chat is closed, and a dead
    ///   session set aside by the clock would otherwise hide a live process of the same assistant and project for
    ///   the four hours `staleAfter` keeps it.
    /// - A detected row is added only while it is working or was active inside `idleAfter`, which is the age an
    ///   idle hook session is set aside at: a terminal left open all day with an assistant idle in it is not news
    ///   at launch. One the user removed (`dismiss`) or that aged out comes back only when it has done something
    ///   since.
    /// - A row whose process has gone is taken off, on the list or set aside: a detected row, or a status line's
    ///   row the scan had matched to its process. A hook's session is never taken off by the scan.
    ///
    /// A busy row stays working from the first scan that saw it busy (or from Claude Code's own `statusUpdatedAt`)
    /// until a scan sees it idle, and its `lastEvent` moves at most once a minute while it works, so a working row
    /// does not republish the tracker, and redraw every panel, on every scan.
    @discardableResult
    mutating func detected(_ found: [DetectedSession], now: Date) -> DetectionChange {
        var change = DetectionChange()
        let workingBefore = Set(sessions.values.filter { $0.isDetected && $0.isWorking }.map(\.id))
        let named = Set(found.filter(\.exact).map(\.key))
        var accounted: [Slot: Int] = [:]
        let setAsideRecently = dismissed.values.filter { $0.isWorking || now.timeIntervalSince($0.lastEvent) < Self.idleAfter }
        for session in Array(sessions.values) + setAsideRecently
        where session.source != .detected && session.host == nil && !named.contains(session.id) {
            accounted[Slot(tool: session.tool, project: session.project), default: 0] += 1
        }
        var kept: [DetectedSession] = []
        for entry in found.sorted(by: Self.busiestFirst) {
            if entry.exact {
                if (sessions[entry.key] ?? dismissed[entry.key])?.source == .hook { continue }
                if let endedAt = ended[entry.key], now.timeIntervalSince(endedAt) < Self.endedGrace, entry.started <= endedAt { continue }
            } else {
                let slot = Slot(tool: entry.tool, project: entry.project)
                if let count = accounted[slot], count > 0 {
                    accounted[slot] = count - 1
                    continue
                }
            }
            kept.append(entry)
        }
        let keys = Set(kept.map(\.key))
        for key in scanned.sorted() where !keys.contains(key) {
            if sessions[key]?.isDetected == true {
                sessions[key] = nil
                change.removed.append(key)
            }
            if dismissed[key]?.isDetected == true { dismissed[key] = nil }
        }
        var managed: Set<String> = []
        for entry in kept {
            if var setAside = dismissed[entry.key] {
                managed.insert(entry.key)
                // Set aside mid-turn, it stays aside for the rest of that turn and comes back with the next one, the
                // way a removed hook session comes back with its next event; set aside idle, it comes back on any
                // sign of life since.
                let returns = entry.busy ? !setAside.isWorking : !setAside.isWorking && entry.lastActivity > setAside.lastEvent
                guard returns else {
                    if !entry.busy, setAside.isWorking {
                        setAside.state = .idle
                        setAside.turnStarted = nil
                        setAside.lastEvent = entry.lastActivity
                        dismissed[entry.key] = setAside
                    }
                    continue
                }
                dismissed[entry.key] = nil
                sessions[entry.key] = setAside
                change.added.append(entry.key)
            }
            var session: AgentSession
            if let existing = sessions[entry.key] {
                session = existing
            } else {
                guard entry.busy || now.timeIntervalSince(entry.lastActivity) < Self.idleAfter else { continue }
                session = AgentSession(id: entry.key, tool: entry.tool, project: entry.project, state: .idle, started: entry.started,
                                       lastEvent: entry.lastActivity, turnStarted: nil)
                session.source = .detected
                change.added.append(entry.key)
            }
            managed.insert(entry.key)
            if let project = entry.project { session.project = project }
            if let branch = entry.branch { session.branch = branch }
            if let model = entry.model, !session.modelFromStatusline { session.model = model }
            // The status line's name is Claude Code's own word for the same thing, and stands while it has one.
            if let name = entry.name, session.source != .statusline || session.sessionName == nil { session.sessionName = name }
            if let terminal = entry.terminal { session.terminal = session.terminal?.merging(terminal) ?? terminal }
            if entry.busy {
                if !session.isWorking {
                    let since = entry.busySince ?? now
                    session.state = .working(since: since)
                    session.turnStarted = since
                    session.lastEvent = now
                } else if now.timeIntervalSince(session.lastEvent) >= 60 {
                    session.lastEvent = now
                }
            } else {
                session.state = .idle
                session.turnStarted = nil
                session.lastEvent = entry.lastActivity
            }
            sessions[entry.key] = session
        }
        scanned = managed
        change.added.sort()
        change.working = sessions.values.filter { $0.isDetected && $0.isWorking }.map(\.id).sorted()
        change.workingChanged = Set(change.working) != workingBefore
        return change
    }

    /// A new hook session on this Mac accounts at once for one process-keyed row of its assistant and project, the
    /// busiest, rather than leaving both on the card until the next scan (`detected` pairs them the same way).
    private mutating func absorbDetected(tool: ToolID, project: String?) {
        let twins = (Array(sessions.values) + Array(dismissed.values)).filter {
            $0.source == .detected && $0.tool == tool && $0.project == project && SessionDetection.isProcessKey($0.id)
        }
        guard let twin = twins.max(by: { ($0.isWorking ? 1 : 0, $0.lastEvent, $1.id) < ($1.isWorking ? 1 : 0, $1.lastEvent, $0.id) }) else { return }
        sessions[twin.id] = nil
        dismissed[twin.id] = nil
        scanned.remove(twin.id)
    }

    /// A Cowork task's change, for the oracle: first seen, began a turn, finished one at the log's own end line,
    /// went idle without one, or left the list.
    struct CoworkChange: Equatable, Sendable {
        enum Kind: String, Equatable, Sendable { case seen, working, finished, idle, gone }
        let session: String
        let kind: Kind
        /// The finished turn's length.
        var turn: TimeInterval?
    }

    struct CoworkOutcome: Sendable {
        var changes: [CoworkChange] = []
        /// Turns that ended at the log's own end line while the app watched them run, with the session as it stood
        /// at the end: the finished banner and the news take these as they take a hook's `Stop`.
        var finished: [(session: AgentSession, turn: TimeInterval)] = []
        /// Waits `expire` timed out on the way, as `apply` reports them.
        var stoppedWaiting: [String] = []
    }

    /// Claude Cowork's tasks as the reader last saw them (CoworkSessions), all of them at once: a Cowork session
    /// not in `tasks` has left the list (archived, quiet past `CoworkSessions.listedFor`, or the Claude app quit,
    /// for which the store passes none), and says so with a `gone` whether it was on the card or set aside. A
    /// task the user set aside stays aside until its log is written again, as a hook's session does until its next
    /// event. `hooksSeen` is never touched: a task read from a file is no proof about Claude Code's hook, and the
    /// calm rule (Presence.level) reads that set.
    ///
    /// The rule (docs/accuracy.md, *Claude Cowork's tasks*): a task is working while its log has a turn open, was
    /// written inside `CoworkSessions.busyWindow`, and has not stopped at a request to the user for longer than
    /// `CoworkSessions.askGrace`. A working task whose log then shows the turn's end line has finished at that line,
    /// for the line's own duration, unless the turn failed; one that goes quiet or stops at a request is idle and
    /// claims nothing, and works again, on the same clock, when the log moves on. A turn's clock starts at its
    /// prompt when the lines read reach back to it, and otherwise when the app first saw it running. Nothing here
    /// makes a Cowork session wait.
    @discardableResult
    mutating func observeCowork(_ tasks: [CoworkSessions.Observation], now: Date) -> CoworkOutcome {
        var outcome = CoworkOutcome()
        outcome.stoppedWaiting = expire(now: now)
        let live = Set(tasks.map { CoworkSessions.key($0.id) })
        for (key, session) in sessions where session.source == .coworkLog && !live.contains(key) {
            sessions[key] = nil
            outcome.changes.append(CoworkChange(session: key, kind: .gone))
        }
        // A task set aside leaves the same way, and one that ages out is always here by now: `listedFor` is
        // `idleAfter`, so the `expire` above sets an idle task aside on the very poll the reader stops listing it.
        for (key, session) in dismissed where session.source == .coworkLog && !live.contains(key) {
            dismissed[key] = nil
            outcome.changes.append(CoworkChange(session: key, kind: .gone))
        }
        for task in tasks {
            let key = CoworkSessions.key(task.id)
            if let aside = dismissed[key] {
                guard task.lastWrite > aside.lastEvent else { continue }
                dismissed[key] = nil
                sessions[key] = aside
            }
            var session: AgentSession
            if let known = sessions[key] {
                session = known
            } else {
                session = AgentSession(id: key, project: task.project, state: .idle, started: now, lastEvent: task.lastWrite, turnStarted: nil)
                outcome.changes.append(CoworkChange(session: key, kind: .seen))
            }
            session.source = .coworkLog
            // A click brings the Claude app forward (TerminalJump's `activate`): the one place the task is shown.
            session.terminal = TerminalRef(bundleID: CoworkSessions.bundleID)
            session.project = task.project
            session.sessionName = task.title
            session.lastEvent = Swift.max(session.lastEvent, task.lastWrite)
            let turn = task.turn
            let quiet = now.timeIntervalSince(task.lastWrite)
            let running = turn.open && quiet < CoworkSessions.busyWindow && !(turn.asking && quiet >= CoworkSessions.askGrace)
            // `turnStarted` outlives a quiet spell: a turn that went idle at a request or a long pause keeps its
            // start, so its end line still finishes it and a resumed turn keeps its clock.
            if let held = session.turnStarted {
                if let end = turn.end, let at = end.at, at >= held {
                    // The turn the row has been showing ended at the log's own line.
                    let length = end.duration ?? at.timeIntervalSince(held)
                    if end.failed {
                        if session.isWorking { outcome.changes.append(CoworkChange(session: key, kind: .idle)) }
                    } else {
                        session.finished = ToolSignal.Finish(turn: length, at: at)
                        outcome.finished.append((session, length))
                        outcome.changes.append(CoworkChange(session: key, kind: .finished, turn: length))
                    }
                    session.state = .idle
                    session.turnStarted = nil
                } else if !running, session.isWorking {
                    // Quiet with no end line, or stopped at a request to the user: idle, and nothing claimed about
                    // how the turn will go.
                    session.state = .idle
                    outcome.changes.append(CoworkChange(session: key, kind: .idle))
                }
            }
            if !session.isWorking, running {
                // The held start, unless the log shows a prompt after it: then this is a turn of its own.
                let began = turn.began.map { Swift.min($0, now) }
                let start = session.turnStarted.map { held in began.map { $0 > held ? $0 : held } ?? held } ?? began ?? now
                session.state = .working(since: start)
                session.turnStarted = start
                session.finished = nil
                outcome.changes.append(CoworkChange(session: key, kind: .working))
            }
            sessions[key] = session
        }
        return outcome
    }

    /// Waits older than ten minutes fall back to idle, a finished turn's mark is dropped once its ninety seconds
    /// are up, agents silent that long are forgotten, idle sessions silent for thirty minutes are set aside
    /// (`idleAfter`), and sessions silent for four hours are dropped. This is the
    /// app's answer to a hook that stops reporting mid-session: every state here has an end that arrives whether or
    /// not another event ever does.
    /// Returns the sessions that stopped waiting by timing out or going stale, so their delivered "is waiting"
    /// notices can be withdrawn like every other end of a wait. Without this a wait nobody ever answered left its
    /// banner in Notification Center for good, and the hand stayed up there long after the ring had put it down.
    @discardableResult
    mutating func expire(now: Date) -> [String] {
        var stoppedWaiting: [String] = []
        dismissed = dismissed.filter { now.timeIntervalSince($0.value.lastEvent) < Self.staleAfter }
        ended = ended.filter { now.timeIntervalSince($0.value) < Self.endedGrace }
        for (id, var session) in sessions {
            if now.timeIntervalSince(session.lastEvent) >= Self.staleAfter {
                if session.isWaiting { stoppedWaiting.append(id) }
                sessions[id] = nil
                continue
            }
            if case .waiting(let since) = session.state, now.timeIntervalSince(since) >= Self.waitingTimeout {
                session.state = .idle
                stoppedWaiting.append(id)
            }
            if let pending = session.pending, now.timeIntervalSince(pending.since) >= Self.pendingTimeout {
                session.pending = nil
            }
            if let finished = session.finished, now.timeIntervalSince(finished.at) >= Self.finishedHold {
                session.finished = nil
            }
            // An agent nothing has been heard from since it started; one whose own chat still speaks (a Cursor
            // subagent's, AgentDetail.heard) is at work however long it has been.
            session.agents = session.agents.filter { agent in
                now.timeIntervalSince(Swift.max(agent.value, session.agentDetails[agent.key]?.heard ?? agent.value)) < Self.agentTimeout
            }
            if !session.agentDetails.isEmpty { session.agentDetails = session.agentDetails.filter { session.agents[$0.key] != nil } }
            // A compaction that never reported its end, and idle teammates nothing has been heard of for as long as
            // an idle session is kept, are retired the same way.
            if let compacting = session.compacting, now.timeIntervalSince(compacting.at) >= Self.waitingTimeout { session.compacting = nil }
            session.idleTeammates = session.idleTeammates.filter { now.timeIntervalSince($0.at) < Self.idleAfter }
            // Checked after the wait's own timeout above, so a wait nobody answered goes idle and then ages out.
            if case .idle = session.state, session.pending == nil, now.timeIntervalSince(session.lastEvent) >= Self.idleAfter {
                sessions[id] = nil
                dismissed[id] = session
                continue
            }
            sessions[id] = session
        }
        return stoppedWaiting
    }

    /// "notchmeter (and 1 more)": the projects waiting, newest first.
    static func waitingPhrase(_ waiting: [AgentSession]) -> String? {
        guard let first = waiting.first else { return nil }
        let name = first.displayName ?? L("a session")
        return waiting.count > 1 ? L("%1$@ (and %2$ld more)", name, waiting.count - 1) : name
    }
}

import Foundation

/// The `--hook` half of the assistant integrations: a hook command that turns one Claude Code, Codex, Cursor,
/// Gemini CLI, GitHub Copilot or OpenCode event into one line on the running app's socket carrying the event name, whether the
/// assistant is waiting on the user, the session id, the folder name of the working directory (or of the
/// repository, when the working directory is a git worktree: ProjectName in ProviderCost.swift), the git branch
/// checked out there, the permission mode, the subagent id, a stop failure's kind and — only when it is not
/// Claude Code — which assistant sent it. Since 0.7.0 three more things ride along, each documented in
/// docs/hooks.md and each bounded here: on a prompt, the prompt's first line as a title for the session; on a
/// permission request or a question, a display summary of what the assistant wants (never the raw tool input:
/// Hook+Decision.swift), with a nonce the app's answer is addressed to; and on every event, where the hook's own
/// terminal is, read from the hook process's environment and ancestry (TerminalIdentity.swift). Nothing else.
/// Claude Code's command sends no tool; every other installer sends `--tool <id>` and each ToolID has a parser of
/// its own (Hook+Codex.swift, Hook+Cursor.swift, Hook+Gemini.swift, Hook+Copilot.swift, Hook+OpenCode.swift); failing the flag, a
/// payload whose shape only one vendor produces is recognised by it. The running app listens in UsageStore, over
/// the socket HookSocket.swift describes (until 0.6.0 it was a distributed notification, which any local process
/// could read or forge); a remote host's hook posts the same fields to the local API instead (docs/hooks.md).
///
/// A request that awaits a decision is the one case where the command does not fire and forget: it holds the
/// socket open until the app writes its answer back (or hangs up without one), and prints the vendor's decision
/// JSON when there is one (`Hook.Answer`). Everything else about the command is unchanged, and so is its
/// fail-open guarantee: no app, a refusal, a hold that ran out or any error prints nothing and exits 0, and the
/// terminal asks as it always has.
enum Hook {
    static let eventKey = "hook_event_name"
    static let needsInputKey = "needsInput"
    static let sessionKey = "session_id"
    static let projectKey = "project"
    static let typeKey = "notification_type"
    static let branchKey = "branch"
    static let permissionKey = "permission_mode"
    static let agentKey = "agent_id"
    static let failureKey = "failure"
    static let hostKey = "host"
    /// Which assistant sent the event. Claude Code's hook does not send it and does not need to — the fallback is
    /// Claude — but every other installer's command carries `--tool <id>` and a remote post may name one, and
    /// this is the field that lets the app tell them apart.
    static let toolKey = "tool"
    /// Which login the session runs under, when it is one kept in a folder of its own (ToolAccount.tag): eight hex
    /// digits, from the hook process's environment, and never the folder. Absent for every other session.
    static let accountKey = "account"
    /// The prompt's first line, on `UserPromptSubmit` only (`title(fromPrompt:)`).
    static let titleKey = "title"
    /// Present, and true, on a `UserPromptSubmit` nobody typed (`Hook.harnessTags`).
    static let harnessTurnKey = "harnessTurn"
    static let headlessKey = "headless"
    /// The request keys, present together on a deciding event and absent otherwise.
    static let awaitsDecisionKey = "awaitsDecision"
    static let requestIDKey = "requestID"
    static let toolNameKey = "toolName"
    static let toolSummaryKey = "toolSummary"
    static let toolDetailKey = "toolDetail"
    static let suggestionsKey = "suggestions"
    static let questionsKey = "questions"
    /// Claude Code's task list, on a `PostToolUse` for `TodoWrite` only (`todos(from:)`).
    static let todosKey = "todos"
    /// One task tool call, on a `PostToolUse` for `TaskCreate` or `TaskUpdate` only (`taskChange(...)`).
    static let taskKey = "task"
    /// The 0.11 events' fields (Hook+Events.swift), each on its own event only: a compaction's trigger; a model
    /// switch's target, origin and source; the teammate that went idle; a failed tool and whether it was an abort; a
    /// tool auto mode denied and the kind of denial; the size of a batch; and whether `cwd` is a git worktree.
    static let compactionKey = "compaction"
    /// The model an assistant other than Claude Code names on an event (0.9.13): Codex on every payload, Cursor where
    /// it sends one, OpenCode's plugin on a prompt. Claude Code's comes from its status line and its model switches.
    static let reportedModelKey = "reportedModel"
    /// The conversation's transcript a Cursor event names (0.9.13), which the app follows for Cursor's task list
    /// (CursorPlans); only ever one of Cursor's own transcripts.
    static let transcriptKey = "transcriptPath"
    /// The Cursor plan file a Build names (`~/.cursor/plans/*.plan.md`, CursorPlanFiles.allowed), its composer mode
    /// (agent, ask, plan…), whether the conversation is a background agent, and the context fill a compaction reports.
    static let planFileKey = "planFile"
    /// The prompt is the one Cursor's Build submits (Hook.Cursor.build).
    static let planBuildKey = "planBuild"
    static let composerModeKey = "composerMode"
    static let backgroundKey = "background"
    static let contextKey = "context"
    /// The chat a Cursor subagent ran as, on the `SubagentStop` that reports its end (0.9.21, CursorSubagents).
    static let childSessionKey = "childSession"
    /// The tool call that started a Cursor subagent, on its `SubagentStart` (0.9.22): what the chat the subagent
    /// runs as is matched to its line on the row by.
    static let agentCallKey = "agentCall"
    static let modelKey = "model"
    static let fromModelKey = "from_model"
    static let modelSourceKey = "model_source"
    static let teammateKey = "teammate"
    static let failedToolKey = "failed_tool"
    static let interruptKey = "interrupt"
    static let deniedToolKey = "denied_tool"
    static let denialKey = "denial"
    static let batchKey = "batch"
    static let worktreeKey = "worktree"
    /// `true` when the command read the payload only to its head (`Hook.headObject`), so a field past the cut is
    /// not absent but unread; written only then, so every whole line is byte for byte what it was.
    static let truncatedKey = "truncated"
    /// The terminal keys, each written only when the hook could read it (TerminalIdentity.swift).
    static let terminalProgramKey = "terminal_program"
    static let terminalBundleKey = "terminal_bundle"
    static let terminalTTYKey = "terminal_tty"
    static let terminalSessionKey = "terminal_session"
    static let terminalFocusURLKey = "terminal_focus_url"
    static let terminalTmuxKey = "terminal_tmux"
    static let terminalTmuxPaneKey = "terminal_tmux_pane"
    static let terminalKittySocketKey = "terminal_kitty_socket"
    static let terminalGhosttyKey = "terminal_ghostty"
    static let terminalWorkspaceKey = "terminal_workspace"

    /// How long the command waits for the app's answer to a deciding event. The app's own hold
    /// (Preferences.promptHoldSeconds, two minutes by default) is what ends the wait in practice; this is the
    /// socket's ceiling, matched by the `timeout` the deciding entries carry, so the vendor never cancels the
    /// command before the socket gives up on its own.
    static let decisionWait: TimeInterval = 600

    /// What the hook carries for an event the assistant is holding the session on. `id` is a nonce the command
    /// generates per request; the app answers only a request it is showing under that id, and only from its own
    /// UI, so a line forged onto the socket can start a request but never settle one.
    struct Request: Equatable, Sendable {
        let id: String
        let kind: PendingRequest.Kind

        init(id: String, kind: PendingRequest.Kind) {
            self.id = id
            self.kind = kind
        }
    }

    struct Message: Equatable, Sendable {
        let event: String
        let needsInput: Bool
        let sessionID: String?
        /// The folder name of `cwd`, or of the repository when `cwd` is a git worktree (ProjectName); never the path.
        let project: String?
        let notificationType: String?
        /// Whether a wait this message begins has stopped the session, as against merely reporting that the user
        /// has gone quiet. Anything without a type counts as blocking: no vendor but Claude Code reports an idle
        /// nudge at all, so a wait with nothing to say for itself is one that is holding.
        var blocksSession: Bool { notificationType != Hook.idleNotificationType }
        /// What a wait this message begins is asking for (`Hook.waitKind`). Read before the store drops a request
        /// the notch will not answer, since the request is where a plan tells itself apart from a permission.
        var waitKind: Hook.WaitKind { Hook.waitKind(event: event, notificationType: notificationType, request: request) }

        /// The branch checked out in `cwd`, when it is a git checkout.
        let branch: String?
        /// `permission_mode`: default, plan, acceptEdits, auto, dontAsk, bypassPermissions.
        let permissionMode: String?
        /// `agent_id` on SubagentStart and SubagentStop.
        let agentID: String?
        /// A StopFailure's kind: rate_limit, overloaded, billing_error, account_on_hold. For Cursor, a `stop`'s
        /// status when it is not completed: aborted, error. For Codex, `interrupted` when the user interrupted
        /// the turn.
        let failure: String?
        /// A label for the machine a remote hook posted from; nil for this Mac.
        let host: String?
        /// Which assistant the event came from. Claude Code's hook sends nothing here and is read as Claude, which
        /// is why adding this field changes nothing about the events the app receives today; Cursor's names itself
        /// on the command line, or is recognised by the shape of its payload.
        let tool: ToolID
        /// The prompt's first line on `UserPromptSubmit` (`Hook.title(fromPrompt:)`); nil on every other event, and
        /// dropped by the store when *Show what a session is working on* is off.
        var title: String?
        /// A `UserPromptSubmit` the assistant's harness wrote rather than the person (`Hook.harnessTags`): it starts
        /// a turn but leaves the session's title as it was, where a prompt with no title clears it.
        var harnessTurn = false
        /// The login the session runs under (`Hook.accountKey`), set by the command and never by a payload.
        var account: String?
        /// Sent by a Cursor agent nobody is watching (`TerminalIdentity.isHeadless`): no terminal and no app above
        /// it, such as `cursor-agent -p` run by a script or a server. The store keeps such an event off the panel
        /// unless its session already has a row (`UsageStore.hookReceived`).
        var headless = false
        /// A decision the assistant is holding the session for; the command waits on the socket while it is set.
        var request: Request?
        /// Where the hook process's terminal is; absent for a remote post, whose terminal is on another machine.
        var terminal: TerminalRef?
        /// The task list on a `PostToolUse` for `TodoWrite` (`Hook.todos(from:)`); nil on every other event. Its
        /// text is dropped by the store when *Show what a session is working on* is off, as the title is.
        var todos: TodoPlan?
        /// One task tool call on a `PostToolUse` for `TaskCreate` or `TaskUpdate` (`Hook.taskChange`); nil on every
        /// other event. Its subject is dropped by the store when *Show what a session is working on* is off.
        var task: TaskChange?
        /// `.localStorage` for an event the app worked out from an assistant's own database (OpenCodeSessions) rather
        /// than one a hook sent. Never written to or read from a socket line, so nothing outside the app can claim it.
        var source: SessionSource = .hook
        // The 0.11 events (Hook+Events.swift). Each is nil (or false) on every other event, and an absent one writes
        // no key, so every line from before them is byte for byte what it was.
        /// `trigger` on `PreCompact` and `PostCompact`.
        var compaction: Compaction.Trigger?
        /// The model the assistant says the session runs on (`Hook.reportedModelKey`); nil when it said none.
        var reportedModel: String?
        /// Cursor's transcript for the conversation (`Hook.transcriptKey`, CursorPlans.transcript); nil otherwise.
        var transcriptPath: String?
        /// The Cursor plan this turn builds or this list came from (`Hook.planFileKey`); nil otherwise.
        var planFile: String?
        /// The turn is a Build of the chat's plan (`Hook.planBuildKey`).
        var planBuild = false
        /// Cursor's composer mode on `sessionStart` and on a prompt (`Hook.composerMode`); nil otherwise.
        var composerMode: String?
        /// Cursor's `is_background_agent`, on the events that carry it.
        var background = false
        /// How full the context window was, 0…1, when a compaction began (Cursor's `context_usage_percent`).
        var context: Double?
        /// The conversation a Cursor subagent ran as, which its `SubagentStop` names (`Hook.childSessionKey`): one
        /// of Cursor's own ids, or nil.
        var childSessionID: String?
        /// The tool call that started a subagent, on a Cursor `SubagentStart` (`Hook.agentCallKey`): Cursor records
        /// the chat the subagent runs as under the same id, which is how that chat is matched to its line.
        var agentCall: String?
        /// The model a subagent runs on, on an event of the subagent's own chat once the app has put it on its
        /// conversation's row (CursorSubagents.folded): that chat's own word for its model, kept apart from the
        /// conversation's. Set by the app alone, like `source`, and never written to or read from a socket line.
        var agentModel: String?
        /// The models and the source of a `PostModelSwitch`.
        var modelSwitch: ModelSwitch?
        /// The MCP server an `Elicitation` or `ElicitationResult` names.
        var mcpServer: String?
        /// The teammate a `TeammateIdle` names. Its name is dropped by the store when *Show what a session is
        /// working on* is off, as the title is, and only an opaque key is kept.
        var teammate: Teammate?
        /// The tool a `PostToolUseFailure` names, and whether the failure was an abort.
        var toolFailure: ToolFailure?
        /// The tool a `PermissionDenied` names, and the kind of denial.
        var denial: Denial?
        /// How many tool calls a `PostToolBatch` resolved, when the command read the whole payload.
        var batchSize: Int?
        /// Whether `cwd` is a git worktree (ProjectName), read with `project`, so it says something whenever
        /// `project` does. Claude Code's hook alone reads it.
        var worktree = false
        /// Whether the payload was read only to its head (`Hook.headEvents`, `headObject`): the fields before the
        /// first bulky one are what they say, and every field after it is unread rather than absent, so a reader
        /// of one of those (a failure's `is_interrupt`, the `agent_id` a subagent's event carries) must treat this
        /// message as one that does not say. Never set on a payload read whole.
        var truncated = false

        /// Whether the command holds the socket for the app's answer.
        var awaitsDecision: Bool { request != nil }

        init(event: String, needsInput: Bool, sessionID: String? = nil, project: String? = nil, notificationType: String? = nil, branch: String? = nil,
             permissionMode: String? = nil, agentID: String? = nil, failure: String? = nil, host: String? = nil, tool: ToolID = .claude) {
            self.event = event
            self.needsInput = needsInput
            self.sessionID = sessionID
            self.project = project
            self.notificationType = notificationType
            self.branch = branch
            self.permissionMode = permissionMode
            self.agentID = agentID
            self.failure = failure
            self.host = host
            self.tool = tool
        }

        init?(userInfo: [AnyHashable: Any]?) {
            guard let event = userInfo?[Hook.eventKey] as? String, !event.isEmpty else { return nil }
            self.event = event
            needsInput = (userInfo?[Hook.needsInputKey] as? Bool) ?? false
            sessionID = userInfo?[Hook.sessionKey] as? String
            project = userInfo?[Hook.projectKey] as? String
            notificationType = userInfo?[Hook.typeKey] as? String
            branch = userInfo?[Hook.branchKey] as? String
            permissionMode = userInfo?[Hook.permissionKey] as? String
            agentID = userInfo?[Hook.agentKey] as? String
            failure = userInfo?[Hook.failureKey] as? String
            host = userInfo?[Hook.hostKey] as? String
            tool = (userInfo?[Hook.toolKey] as? String).flatMap(ToolID.init(rawValue:)) ?? .claude
            title = (userInfo?[Hook.titleKey] as? String).flatMap { $0.isEmpty ? nil : $0 }
            harnessTurn = userInfo?[Hook.harnessTurnKey] as? Bool ?? false
            account = (userInfo?[Hook.accountKey] as? String).flatMap { ToolAccount.isTag($0) ? $0 : nil }
            headless = userInfo?[Hook.headlessKey] as? Bool ?? false
            request = Hook.request(userInfo: userInfo)
            terminal = Hook.terminal(userInfo: userInfo)
            // Read back under the command's own limits, since a line on the socket may not be the command's.
            todos = Hook.todos(from: userInfo?[Hook.todosKey])
            task = Hook.task(userInfo: userInfo?[Hook.taskKey])
            compaction = Hook.compactionTrigger(userInfo?[Hook.compactionKey])
            reportedModel = Hook.reportedModel(userInfo?[Hook.reportedModelKey])
            transcriptPath = CursorPlans.transcript(userInfo?[Hook.transcriptKey] as? String)?.path
            planFile = (userInfo?[Hook.planFileKey] as? String).flatMap { CursorPlanFiles.allowed($0)?.path }
            planBuild = userInfo?[Hook.planBuildKey] as? Bool ?? false
            composerMode = Hook.composerMode(userInfo?[Hook.composerModeKey])
            background = userInfo?[Hook.backgroundKey] as? Bool == true
            context = Hook.contextFraction(userInfo?[Hook.contextKey])
            childSessionID = (userInfo?[Hook.childSessionKey] as? String).flatMap { CursorChatNames.isConversationID($0) ? $0 : nil }
            agentCall = Hook.callID(userInfo?[Hook.agentCallKey])
            if let to = Hook.modelID(userInfo?[Hook.modelKey]) {
                modelSwitch = ModelSwitch(from: Hook.modelID(userInfo?[Hook.fromModelKey]), to: to,
                                          source: (userInfo?[Hook.modelSourceKey] as? String).flatMap(ModelSwitch.Source.init(rawValue:)))
            }
            mcpServer = Hook.shortName(userInfo?[Hook.mcpServerKey])
            teammate = Hook.shortName(userInfo?[Hook.teammateKey]).map { Teammate(key: $0, name: $0) }
            toolFailure = Hook.toolName(userInfo?[Hook.failedToolKey]).map { ToolFailure(tool: $0, interrupt: userInfo?[Hook.interruptKey] as? Bool == true) }
            denial = Hook.toolName(userInfo?[Hook.deniedToolKey]).map {
                Denial(tool: $0, kind: (userInfo?[Hook.denialKey] as? String).flatMap(Denial.Kind.init(rawValue:)) ?? .other)
            }
            batchSize = (userInfo?[Hook.batchKey] as? Int).flatMap { $0 >= 0 ? $0 : nil }
            worktree = userInfo?[Hook.worktreeKey] as? Bool == true
            truncated = userInfo?[Hook.truncatedKey] as? Bool == true
        }

        var userInfo: [String: Any] {
            var info: [String: Any] = [Hook.eventKey: event, Hook.needsInputKey: needsInput]
            if let sessionID { info[Hook.sessionKey] = sessionID }
            if let project { info[Hook.projectKey] = project }
            if let notificationType { info[Hook.typeKey] = notificationType }
            if let branch { info[Hook.branchKey] = branch }
            if let permissionMode { info[Hook.permissionKey] = permissionMode }
            if let agentID { info[Hook.agentKey] = agentID }
            if let failure { info[Hook.failureKey] = failure }
            if let host { info[Hook.hostKey] = host }
            // Claude Code's own hook sends no tool and is read back as Claude, so the key is written only when it
            // would say something: Claude Code's payload stays exactly what it has always been, and Cursor's says
            // `cursor`.
            if tool != .claude { info[Hook.toolKey] = tool.rawValue }
            // The same rule for everything 0.7.0 added: an absent field writes no key, so an event that carries
            // none of them is byte for byte the line it was.
            if let title { info[Hook.titleKey] = title }
            if harnessTurn { info[Hook.harnessTurnKey] = true }
            if headless { info[Hook.headlessKey] = true }
            if let account { info[Hook.accountKey] = account }
            if let request { info.merge(Hook.userInfo(request: request)) { _, new in new } }
            if let terminal { info.merge(Hook.userInfo(terminal: terminal)) { _, new in new } }
            if let todos { info[Hook.todosKey] = Hook.userInfo(todos: todos) }
            if let task { info[Hook.taskKey] = Hook.userInfo(task: task) }
            if let compaction { info[Hook.compactionKey] = compaction.rawValue }
            if let reportedModel { info[Hook.reportedModelKey] = reportedModel }
            if let transcriptPath { info[Hook.transcriptKey] = transcriptPath }
            if let planFile { info[Hook.planFileKey] = planFile }
            if planBuild { info[Hook.planBuildKey] = true }
            if let composerMode { info[Hook.composerModeKey] = composerMode }
            if background { info[Hook.backgroundKey] = true }
            if let context { info[Hook.contextKey] = context }
            if let childSessionID { info[Hook.childSessionKey] = childSessionID }
            if let agentCall { info[Hook.agentCallKey] = agentCall }
            if let modelSwitch {
                info[Hook.modelKey] = modelSwitch.to
                if let from = modelSwitch.from { info[Hook.fromModelKey] = from }
                if let source = modelSwitch.source { info[Hook.modelSourceKey] = source.rawValue }
            }
            if let mcpServer { info[Hook.mcpServerKey] = mcpServer }
            // The name only: the key is the name until the store replaces both (UsageStore.hookReceived).
            if let name = teammate?.name { info[Hook.teammateKey] = name }
            if let toolFailure {
                info[Hook.failedToolKey] = toolFailure.tool
                if toolFailure.interrupt { info[Hook.interruptKey] = true }
            }
            if let denial {
                info[Hook.deniedToolKey] = denial.tool
                info[Hook.denialKey] = denial.kind.rawValue
            }
            if let batchSize { info[Hook.batchKey] = batchSize }
            if worktree { info[Hook.worktreeKey] = true }
            if truncated { info[Hook.truncatedKey] = true }
            return info
        }

        /// A notification that says the agent no longer needs the user: it finished, or the elicitation was answered
        /// (the `elicitation_complete` and `elicitation_response` types, and since 0.11 the `ElicitationResult` event,
        /// which Claude Code runs the moment the user answers an MCP server).
        var clearsWaiting: Bool {
            Hook.clearingEvents.contains(event) || (event == "Notification" && notificationType.map(Hook.completionNotificationTypes.contains) == true)
        }

        /// Claude Code's own wait for quota: it is holding the session until the window resets.
        var waitsOnQuota: Bool {
            event == "Notification" && notificationType.map(Hook.quotaWaitNotificationTypes.contains) == true
        }

        /// Claude Code resumed by itself after its quota wait.
        var resumesFromQuota: Bool {
            event == "Notification" && notificationType == "quota_auto_resume_fired"
        }

        /// The session stopped because the limit was hit.
        var hitRateLimit: Bool {
            event == "StopFailure" && failure == "rate_limit"
        }
    }

    /// Events after which Claude is no longer waiting on the user.
    static let clearingEvents: Set<String> = ["Stop", "SessionEnd", "UserPromptSubmit", "StopFailure", "ElicitationResult"]

    /// Notification types that mean Claude Code is waiting for the user, per the hooks reference.
    static let waitingNotificationTypes: Set<String> = ["permission_prompt", "idle_prompt", "elicitation_dialog", "elicitation_url_dialog", "agent_needs_input"]

    /// The one waiting type that does not block: `idle_prompt` says the user has gone quiet, not that Claude
    /// cannot go on without them. Every other waiting type any vendor reports — a permission prompt, an
    /// elicitation, an agent asking — means the session has stopped until it is answered. The difference decides
    /// whether a wait is worth a banner over a frontmost terminal, because only a stopped session costs anything
    /// by going unseen.
    static let idleNotificationType = "idle_prompt"

    /// The one waiting type that is not the main loop's: "a background session starts waiting on your input while
    /// agent view is open" (the hooks reference, 2026-09-24). The tracker remembers it (`AgentSession.waitsOnAgent`)
    /// so the foreground loop's own progress — a batch resolving, a subagent starting — is not read as its end.
    static let agentInputNotificationType = "agent_needs_input"

    /// Notification types that end a wait without a Stop: a subagent finished, the elicitation was answered,
    /// Claude Code's own quota wait ended, or OpenCode's permission request was answered (`permission.replied`,
    /// Hook+OpenCode.swift), a type no other assistant sends.
    static let completionNotificationTypes: Set<String> = ["agent_completed", "elicitation_complete", "elicitation_response", "quota_auto_resume_fired",
                                                           Hook.OpenCode.permissionReplied]

    /// Claude Code is holding the session for a quota reset it will not resume from on its own.
    static let quotaWaitNotificationTypes: Set<String> = ["quota_auto_resume_stale", "quota_auto_resume_disabled"]

    /// The permission modes worth a badge; `default` and `acceptEdits` are the ordinary ones and get none.
    static func permissionBadge(_ mode: String?) -> String? {
        switch mode {
        case "bypassPermissions": L("bypass")
        case "auto": L("auto")
        case "plan": L("plan")
        case "dontAsk": L("don't ask")
        default: nil
        }
    }

    /// `--tool <id>` on the hook command line; nil when absent or not a ToolID (an unknown value is ignored, not an
    /// error, so a mistyped entry still posts the event as Claude's rather than dropping it).
    static func tool(in arguments: [String]) -> ToolID? {
        guard let index = arguments.firstIndex(of: "--tool"), index + 1 < arguments.count else { return nil }
        return sender(named: arguments[index + 1])
    }

    /// The tool a hook names itself as, on the command line or in a remote post's `"tool"` key. `antigravity` is
    /// the name every Gemini CLI entry installed before 0.9.0 carries, from when Gemini CLI's hook lit the combined
    /// Antigravity ring; the Antigravity IDE has never had a hook of ours, so that name can only be Gemini CLI's,
    /// and it lands on Gemini CLI's row until Repair rewrites the entry to `--tool gemini`.
    static func sender(named name: String) -> ToolID? {
        name == ToolID.antigravity.rawValue ? .gemini : ToolID(rawValue: name)
    }

    /// `--event <name>` on the hook command line: the event a Copilot entry was registered under, because Copilot's
    /// camelCase payload does not say. nil when absent or dangling.
    static func event(in arguments: [String]) -> String? {
        guard let index = arguments.firstIndex(of: "--event"), index + 1 < arguments.count, !arguments[index + 1].isEmpty else { return nil }
        return arguments[index + 1]
    }

    /// Reads one hook payload onto a Message. The sender is settled before any field is read: the `--tool` flag
    /// first, then a `"tool"` key in the JSON (what a remote post carries), then the shape of the payload, and
    /// Claude Code otherwise. The shape is asked in a fixed order: OpenCode's dotted event names first, which no
    /// other assistant's names are; then Copilot's camelCase `sessionId`, a key no
    /// other assistant sends, because eight of Copilot's camelCase names (`sessionStart`, `sessionEnd`,
    /// `subagentStart`, `subagentStop`, `preToolUse`, `postToolUse`, `postToolUseFailure`, `preCompact`) are Cursor's
    /// too; then Cursor's `conversation_id`, `cursor_version` or one of its own event names; then Gemini CLI's own
    /// names, its hook environment or its documented notification type; then a name only Copilot documents. So a
    /// shared camelCase name with no `sessionId` reads as Cursor's, and docs/hooks.md says so. Codex's payload is
    /// shaped like Claude Code's, so nothing recognises it without the flag or the key. The payload's `hook_event_name`
    /// outranks the `--event` argument (the vendor's own word over ours); the argument only fills a payload that
    /// has none. Each parser reads only the fields docs/hooks.md lists; the branch is read from the working
    /// directory's `.git`.
    static func message(from payload: Data, tool: ToolID? = nil, event argumentEvent: String? = nil,
                        environment: [String: String] = ProcessInfo.processInfo.environment,
                        branch: (String) -> String? = gitBranch(cwd:), requestID: String = UUID().uuidString,
                        cursorApproval: Bool? = nil) -> Message? {
        // A payload cut short at the command's read limit is read up to its head, for the few events that carry
        // their bulk after the fields kept (Hook.headEvents); any other event that does not parse is dropped, as ever.
        let parsed = (try? JSONSerialization.jsonObject(with: payload)) as? [String: Any]
        guard let object = parsed ?? headObject(of: payload).flatMap({ head in (head[eventKey] as? String).map(headEvents.contains) == true ? head : nil }),
              let event = (object[eventKey] as? String).flatMap({ $0.isEmpty ? nil : $0 }) ?? argumentEvent
        else { return nil }
        let claimed = tool ?? (object[toolKey] as? String).flatMap(sender(named:))
        let vendor: HookVendor = claimed.flatMap(HookVendor.vendor(for:))
            ?? (OpenCode.recognises(event: event) ? .opencode
                : Copilot.recognises(object: object) ? .copilot
                : Cursor.recognises(event: event, object: object) ? .cursor
                : Gemini.recognises(event: event, object: object, environment: environment) ? .gemini
                : Copilot.recognises(event: event, object: object) ? .copilot
                : .claude)
        var message: Message? = switch vendor {
        case .claude: Claude.message(event: event, object: object, tool: claimed ?? .claude, branch: branch, requestID: requestID)
        case .codex: Codex.message(event: event, object: object, branch: branch, requestID: requestID)
        case .cursor: Cursor.message(event: event, object: object, environment: environment, branch: branch, requestID: requestID,
                                     approval: Cursor.decisionEvents.contains(event) && (cursorApproval ?? Cursor.approvalEnabled()))
        case .gemini: Gemini.message(event: event, object: object, environment: environment, branch: branch)
        case .copilot: Copilot.message(event: event, object: object, branch: branch, requestID: requestID)
        case .kimi: Kimi.message(event: event, object: object, branch: branch)
        case .opencode: OpenCode.message(event: event, object: object, branch: branch)
        }
        // A head-read message says so on the line, since the app is what weighs a field that sat past the cut.
        message?.truncated = parsed == nil
        return message
    }

    /// Claude Code's payload (docs/hooks.md). `needsInput(event:notificationType:)` is Claude Code's vocabulary
    /// and is called only from here; the other parsers derive the wait from their own documented signal.
    enum Claude {
        /// Only the event name, the notification type, the session id, the folder name of `cwd` (or of the repository
        /// when `cwd` is a git worktree: ProjectName), the permission mode, the agent id and a stop failure's kind
        /// are read from the payload; the branch is read from `cwd`'s `.git`. Since 0.7.0 also: `prompt` on
        /// `UserPromptSubmit`, kept as its first line; and on `PermissionRequest` `tool_name`, `tool_input` and
        /// `permission_suggestions`, and on a `PreToolUse` for `AskUserQuestion` the `questions`, each reduced to
        /// the display summary Hook+Decision.swift describes before it leaves the process. And on a `PostToolUse`
        /// for `TodoWrite`, `tool_input.todos` reduced to each item's status and one line of its text (`todos(from:)`);
        /// on one for `TaskCreate` or `TaskUpdate`, the task's id, status and one line of its subject (`taskChange`).
        /// Since 0.11 (Hook+Events.swift, Hook+Elicitation.swift): a compaction's `trigger`; a model switch's
        /// `to_model`, `from_model` and `source`; an MCP request's `mcp_server_name`, and on `Elicitation` its
        /// `message` and `requested_schema` when a click can answer the form; `teammate_name`; a failed or denied
        /// tool's `tool_name` (and a failure's `is_interrupt`, a denial's kind told from `reason`); the length of a
        /// batch's `tool_calls`; `new_cwd` on `CwdChanged`; and whether `cwd` is a git worktree.
        /// Claude Code names no tool, so its events read as Claude's, which is what they have always been.
        static func message(event: String, object: [String: Any], tool: ToolID, branch: (String) -> String?, requestID: String) -> Message {
            let type = object["notification_type"] as? String
            // A `CwdChanged` names the directory the session moved to; its `cwd` is documented as the current one,
            // which is the same place, and `new_cwd` is read first so a move into a worktree is seen as it happens.
            let cwd = (event == "CwdChanged" ? object["new_cwd"] as? String : nil) ?? object["cwd"] as? String
            let place = cwd.map(Hook.place(ofPath:))
            let failure = (object["error"] as? String) ?? (object["error_type"] as? String) ?? ((object["error"] as? [String: Any])?["type"] as? String)
            let request = event == "Elicitation" ? Hook.elicitationRequest(object: object, id: requestID) : Hook.request(event: event, object: object, id: requestID)
            var message = Message(event: event, needsInput: needsInput(event: event, notificationType: type) || request != nil,
                                  sessionID: (object["session_id"] as? String).flatMap { $0.isEmpty ? nil : $0 },
                                  project: place?.project,
                                  notificationType: type,
                                  branch: cwd.flatMap(branch),
                                  permissionMode: (object["permission_mode"] as? String).flatMap { $0.isEmpty ? nil : $0 },
                                  agentID: (object["agent_id"] as? String).flatMap { $0.isEmpty ? nil : $0 },
                                  failure: event == "StopFailure" ? failure : nil,
                                  tool: tool)
            message.title = event == "UserPromptSubmit" ? Hook.title(fromPrompt: object["prompt"]) : nil
            message.harnessTurn = event == "UserPromptSubmit" && Hook.isHarnessTurn(prompt: object["prompt"])
            message.request = request
            message.worktree = place?.worktree ?? false
            switch event {
            case "PreCompact", "PostCompact": message.compaction = Hook.compactionTrigger(object["trigger"])
            case "PostModelSwitch": message.modelSwitch = Hook.modelSwitch(object: object)
            case "Elicitation", "ElicitationResult": message.mcpServer = Hook.shortName(object["mcp_server_name"])
            case "TeammateIdle": message.teammate = Hook.shortName(object["teammate_name"]).map { Teammate(key: $0, name: $0) }
            case "PostToolUseFailure": message.toolFailure = Hook.toolFailure(object: object)
            case "PermissionDenied": message.denial = Hook.denial(object: object)
            case Hook.batchEvent: message.batchSize = Hook.batchSize(object: object)
            default: break
            }
            if event == "PostToolUse" {
                let tool = object["tool_name"] as? String
                if tool == todoWriteTool {
                    // Claude Code's three statuses only: the two later ones are other assistants' (TodoPlan.Status).
                    message.todos = Hook.plan(from: (object["tool_input"] as? [String: Any])?["todos"], text: "content", statuses: Hook.planStatuses)
                } else {
                    message.task = Hook.taskChange(tool: tool, input: object["tool_input"], response: object["tool_response"])
                }
            }
            return message
        }
    }

    /// The tool older Claude Code builds kept their plan with, the whole list per call.
    static let todoWriteTool = "TodoWrite"
    /// The tools current Claude Code keeps its plan with, one task per call (checked against 2.1.281's transcripts:
    /// `TaskCreate` takes `subject`, `description`, `activeForm` and answers `{task: {id, subject}}`; `TaskUpdate`
    /// takes `taskId` and whichever of `status` and `subject` it changes, and answers `{success, taskId, ...}`).
    static let taskCreateTool = "TaskCreate"
    static let taskUpdateTool = "TaskUpdate"
    /// The tools the `PostToolUse` entry is matched to (HookVendor.matcher(for:)).
    static let taskTools = [todoWriteTool, taskCreateTool, taskUpdateTool]
    /// The longest task id kept; Claude Code's are short numbers, and anything longer is not one of them.
    static let taskIDLimit = 64
    /// The most items a forwarded task list carries; a plan longer than this is a plan nobody reads in a notch.
    static let todoLimit = 50

    /// `TodoWrite`'s `todos` array (`[{content, status, activeForm}]`, as Claude Code documents it) reduced to what
    /// the row shows: each item's status and the first line of its `content`, collapsed and cut to `titleLimit`
    /// characters like a title. `activeForm` and anything else an item carries is left in the payload. An item with
    /// a status Claude Code does not document is dropped rather than guessed at; nil when the value is not an
    /// array at all, and an empty plan for an empty one, which is the list being cleared.
    static func todos(from value: Any?) -> TodoPlan? {
        guard let entries = value as? [[String: Any]] else { return nil }
        let items = entries.prefix(todoLimit).compactMap { entry -> TodoPlan.Item? in
            guard let status = (entry["status"] as? String).flatMap(TodoPlan.Status.init(rawValue:)) else { return nil }
            return TodoPlan.Item(content: title(fromPrompt: entry["content"]), status: status)
        }
        return TodoPlan(items: items)
    }

    /// Another assistant's task list reduced as `todos(from:)` reduces Claude Code's (0.9.13): `value` is its array
    /// of items, `text` the key each item's words are under, and `statuses` that assistant's own words for the three
    /// states the row draws. An item whose status is not among them is dropped rather than guessed at, and nil when
    /// the value is not an array at all.
    static func plan(from value: Any?, text: String, statuses: [String: TodoPlan.Status]) -> TodoPlan? {
        guard let entries = value as? [[String: Any]] else { return nil }
        let items = entries.prefix(todoLimit).compactMap { entry -> TodoPlan.Item? in
            guard let status = (entry["status"] as? String).flatMap({ statuses[$0] }) else { return nil }
            return TodoPlan.Item(content: title(fromPrompt: entry[text]), status: status)
        }
        return TodoPlan(items: items)
    }

    /// The three states in the words Claude Code, Codex and OpenCode share.
    static let planStatuses: [String: TodoPlan.Status] = ["pending": .pending, "in_progress": .inProgress, "completed": .completed]

    /// A list whose shape no vendor documents (GitHub Copilot's `update_todo`, which its hooks reference maps to
    /// `TodoWrite` and says no more of), read in either form a to-do tool takes: an array of items under `todos`,
    /// `items` or `plan`, with their words under `content`, `title`, `description` or `step` and a status in
    /// `planStatuses` (or `done`); or a Markdown checklist (`- [x] Read the card`) as a string under one of those keys
    /// or as the whole value. Anything else is nil, so a shape this does not recognise shows no list rather than a
    /// wrong one.
    static func plan(fromUndocumented value: Any?) -> TodoPlan? {
        var value = value
        if let text = value as? String, let data = text.data(using: .utf8), let decoded = try? JSONSerialization.jsonObject(with: data),
           decoded is [String: Any] || decoded is [Any] {
            value = decoded
        }
        if let object = value as? [String: Any] {
            guard let list = ["todos", "items", "plan"].lazy.compactMap({ object[$0] }).first else { return nil }
            value = list
        }
        if let checklist = value as? String { return plan(fromChecklist: checklist) }
        guard let entries = value as? [[String: Any]] else { return nil }
        let statuses = planStatuses.merging(["done": .completed]) { first, _ in first }
        let items = entries.prefix(todoLimit).compactMap { entry -> TodoPlan.Item? in
            guard let status = (entry["status"] as? String).flatMap({ statuses[$0] }) else { return nil }
            let words = ["content", "title", "description", "step"].lazy.compactMap { entry[$0] as? String }.first
            return TodoPlan.Item(content: title(fromPrompt: words), status: status)
        }
        // An item dropped for a status this does not know would leave a count that is wrong, not short: no list.
        return items.count < min(entries.count, todoLimit) ? nil : TodoPlan(items: items)
    }

    /// `- [ ] step` and `- [x] step` lines (also `*`, and `[X]`); an in-progress state has no Markdown form. nil when
    /// no line is a checklist item.
    static func plan(fromChecklist text: String) -> TodoPlan? {
        let items = text.split(whereSeparator: \.isNewline).prefix(todoLimit * 4).compactMap { line -> TodoPlan.Item? in
            let trimmed = line.drop { $0.isWhitespace }
            guard trimmed.hasPrefix("- [") || trimmed.hasPrefix("* [") else { return nil }
            let rest = trimmed.dropFirst(3)
            guard let mark = rest.first, rest.dropFirst().first == "]" else { return nil }
            let status: TodoPlan.Status
            switch mark {
            case " ": status = .pending
            case "x", "X": status = .completed
            default: return nil
            }
            return TodoPlan.Item(content: title(fromPrompt: String(rest.dropFirst(2))), status: status)
        }
        return items.isEmpty ? nil : TodoPlan(items: Array(items.prefix(todoLimit)))
    }

    /// A `TaskCreate` or `TaskUpdate` call reduced to what the plan needs: the task's id (the response's `task.id`
    /// for a create, the input's `taskId` for an update), its status when the call set one (`deleted` removes it; a
    /// status nobody documents is left out rather than guessed at), and the first line of `subject`, cut like a
    /// title. `description`, `activeForm` and the rest stay in the payload. nil for any other tool, an update that
    /// says it failed, or a call with no usable id.
    static func taskChange(tool: String?, input: Any?, response: Any?) -> TaskChange? {
        let input = input as? [String: Any] ?? [:]
        let response = response as? [String: Any] ?? [:]
        func identifier(_ value: Any?) -> String? {
            let text = (value as? String) ?? (value as? NSNumber).map(\.stringValue)
            guard let text = text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty, text.count <= taskIDLimit else { return nil }
            return text
        }
        let subject = title(fromPrompt: input["subject"])
        switch tool {
        case taskCreateTool:
            guard let id = identifier((response["task"] as? [String: Any])?["id"]) else { return nil }
            return TaskChange(kind: .created, id: id, subject: subject, status: .pending)
        case taskUpdateTool:
            if response["success"] as? Bool == false { return nil }
            guard let id = identifier(input["taskId"]) ?? identifier(response["taskId"]) else { return nil }
            let status = input["status"] as? String
            return TaskChange(kind: .updated, id: id, subject: subject, status: status.flatMap(TodoPlan.Status.init(rawValue:)),
                              deleted: status == "deleted")
        default:
            return nil
        }
    }

    /// A task change as the socket line carries it: `kind`, `id`, and `status` (`deleted` for a removal) and
    /// `subject` only when there is one to send.
    static func userInfo(task: TaskChange) -> [String: String] {
        var entry = ["kind": task.kind.rawValue, "id": task.id]
        if task.deleted { entry["status"] = "deleted" } else if let status = task.status { entry["status"] = status.rawValue }
        if let subject = task.subject { entry["subject"] = subject }
        return entry
    }

    /// A task change read back off the socket, under the command's own limits.
    static func task(userInfo value: Any?) -> TaskChange? {
        guard let entry = value as? [String: Any], let kind = (entry["kind"] as? String).flatMap(TaskChange.Kind.init(rawValue:)),
              let id = entry["id"] as? String, !id.isEmpty, id.count <= taskIDLimit else { return nil }
        let status = entry["status"] as? String
        return TaskChange(kind: kind, id: id, subject: title(fromPrompt: entry["subject"]), status: status.flatMap(TodoPlan.Status.init(rawValue:)),
                          deleted: status == "deleted")
    }

    /// The task list as the socket line carries it: one `{status, content}` object per item, `content` only when
    /// there is text to send.
    static func userInfo(todos: TodoPlan) -> [[String: String]] {
        todos.items.map { item in
            var entry = ["status": item.status.rawValue]
            if let content = item.content { entry["content"] = content }
            return entry
        }
    }

    static func needsInput(event: String, notificationType: String?) -> Bool {
        switch event {
        case "PermissionRequest", "Elicitation": true
        case "Notification": notificationType.map(waitingNotificationTypes.contains) ?? false
        default: false
        }
    }

    /// What `git symbolic-ref --short HEAD` would print for `cwd`, read from `.git/HEAD` (following a worktree's
    /// `gitdir:` file) rather than by forking git, so it costs a file read and not a process launch inside a command
    /// that is back in milliseconds; nil when `cwd` is not a checkout or HEAD is detached.
    static func gitBranch(cwd: String) -> String? {
        let fm = FileManager.default
        var dotGit = URL(fileURLWithPath: cwd).appendingPathComponent(".git")
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: dotGit.path, isDirectory: &isDirectory) else { return nil }
        if !isDirectory.boolValue {
            guard let pointer = try? String(contentsOf: dotGit, encoding: .utf8), let line = pointer.split(separator: "\n").first,
                  line.hasPrefix("gitdir:") else { return nil }
            let target = line.dropFirst("gitdir:".count).trimmingCharacters(in: .whitespaces)
            dotGit = target.hasPrefix("/") ? URL(fileURLWithPath: target) : URL(fileURLWithPath: cwd).appendingPathComponent(target)
        }
        guard let head = try? String(contentsOf: dotGit.appendingPathComponent("HEAD"), encoding: .utf8),
              let first = head.split(separator: "\n").first, first.hasPrefix("ref: refs/heads/") else { return nil }
        let name = first.dropFirst("ref: refs/heads/".count).trimmingCharacters(in: .whitespaces)
        return name.isEmpty ? nil : name
    }

    /// `Notchmeter --hook [--tool <id>] [--event <name>]`: read what the assistant pipes in, hand it to the running
    /// app, exit 0. The whole run is milliseconds in the ordinary case and one second at most when the app is
    /// stopped or starved (`HookSocket.send`'s timeout; docs/hooks.md gives the figures), so the read gives up after
    /// 25 ms and an empty or unreadable payload is not an error. The tool flag names the sender before a byte of payload is read;
    /// without it the payload's shape decides. The event flag names the event for a payload that does not
    /// (Copilot's). The hand-over is one line on the app's socket (HookSocket.send). For every event but one kind
    /// its answer is not looked at: no app listening is the everyday case of Notchmeter not running, and a refusal
    /// is the app's to log, so the command has nothing to say to the assistant and exits 0 silently. The one kind
    /// is a request awaiting a decision (`Message.request`), for which the command holds the socket for the app's
    /// reply, up to `decisionWait`, and prints the vendor's decision JSON when the reply carries one (`Answer`).
    /// No reply, an empty one, no app, or any error prints nothing, so the terminal asks as it always has.
    static func runCommand(arguments: [String] = CommandLine.arguments) -> Never {
        let sender = tool(in: arguments)
        // With *Require notch approval* on, Cursor's two deciding events are answered whatever becomes of the
        // payload: Cursor runs a call its hook said nothing about, so a payload too large to parse, late on its pipe
        // or naming no command must not pass for an answer. Such a call is handed to Cursor's own prompt.
        let cursorHolds = sender == .cursor && Cursor.approvalEnabled()
        let payload = readPayload(patient: cursorHolds)
        let mustAnswer = cursorHolds && Cursor.isDecisionEvent(payload)
        guard var message = message(from: payload, tool: sender, event: event(in: arguments)) else {
            if mustAnswer { print(Answer.cursorDefer) }
            exit(0)
        }
        message.account = ToolAccount.tag(for: message.tool, environment: ProcessInfo.processInfo.environment)
        // A batch boundary fires once per model step and says nothing about where the session runs that the
        // session's other events have not already said, so it skips the ancestry walk, which is most of a hook's
        // few milliseconds (docs/hooks.md gives the figures).
        if message.event != Hook.batchEvent {
            let captured = TerminalIdentity.captureWithHeadless(tool: message.tool)
            message.terminal = captured.terminal
            // A headless Cursor agent (`cursor-agent -p` run by a script or a server) has no window or terminal
            // to open, and each run is a new conversation, so it would be a row that cannot be opened and keeps
            // jumping around the list. The event is marked and sent as usual; the store decides, since only it
            // knows whether the session already has a row (one a request made) that this event has to end.
            message.headless = message.tool == .cursor && captured.headless
        }
        if TerminalJump.opensFolders(message.terminal?.bundleID) { message.terminal?.workspace = folder(in: payload) }
        if message.request != nil {
            var output: String?
            // Cursor stops waiting at its entry's timeout and then runs the call; the command's own wait ends
            // before that, so its answer is always printed first.
            let wait = message.tool == .cursor ? decisionWait - cursorMargin : decisionWait
            if case .sent(let reply?) = HookSocket.send(.hook, message.userInfo, timeout: wait) {
                output = Answer.output(event: message.event, reply: reply, payload: payload)
            }
            // A held Cursor call with no answer (a pass, the hold running out, no app) is never left to run: these
            // hooks fire after Cursor's own allowlist, so silence would be an allow. `ask` hands it to Cursor's prompt.
            if output == nil, message.tool == .cursor { output = Answer.cursorDefer }
            if let output { print(output) }
        } else {
            HookSocket.send(.hook, message.userInfo)
            // A deciding event no request could be made of (an empty command, a tool with no usable name).
            if mustAnswer { print(Answer.cursorDefer) }
        }
        exit(0)
    }

    /// How long before Cursor's own timeout a held Cursor call's wait ends.
    static let cursorMargin: TimeInterval = 15

    /// The folder the session runs in, for a jump back to the editor window showing it (`TerminalRef.workspace`):
    /// Cursor's first workspace root, else the `cwd` every other assistant sends. Read only when the terminal is
    /// such an editor, and sent only as that field.
    static func folder(in payload: Data) -> String? {
        guard let object = try? JSONSerialization.jsonObject(with: payload) as? [String: Any] else { return nil }
        let root = (object["workspace_roots"] as? [String])?.first { !$0.isEmpty } ?? (object["cwd"] as? String)
        return TerminalJump.validWorkspace(root)
    }

    /// The payload, read within the 25 ms and 64 KB the command has always allowed itself; a payload that filled
    /// that and looks like a deciding event (a permission request's `tool_input` can carry a whole file for
    /// `Write`) is read on to `decidingPayloadLimit`, since it is the one kind whose input the command echoes back
    /// (`Answer.output`) and whose summary has to see the whole of it.
    /// `patient` is a Cursor event while *Require notch approval* is on. A payload that is whole within the 25 ms
    /// costs nothing more; one that is not yet whole JSON (slow onto its pipe on a loaded Mac) is waited for up to
    /// a second, because what may be riding on it is a call that must not run unanswered.
    static func readPayload(patient: Bool = false) -> Data {
        var payload = readStandardInput(within: 0.025)
        if patient, payload.count < quickPayloadLimit {
            let deadline = Date().addingTimeInterval(1)
            while Date() < deadline, payload.count < quickPayloadLimit, (try? JSONSerialization.jsonObject(with: payload)) == nil {
                let more = readStandardInput(within: 0.05, limit: quickPayloadLimit - payload.count)
                if more.isEmpty { usleep(10_000) } else { payload.append(more) }
            }
        }
        if payload.count >= quickPayloadLimit, looksDeciding(payload) {
            payload.append(readStandardInput(within: 0.1, limit: decidingPayloadLimit - payload.count))
        }
        return payload
    }

    static let quickPayloadLimit = 64 * 1024
    static let decidingPayloadLimit = 256 * 1024

    /// Whether the head of a payload names a deciding event, judged on bytes because the whole of it is not in yet.
    static func looksDeciding(_ head: Data) -> Bool {
        let text = String(decoding: head.prefix(4096), as: UTF8.self)
        return text.contains("\"PermissionRequest\"") || text.contains("\"AskUserQuestion\"") || text.contains("\"Elicitation\"")
            || Cursor.decisionEvents.contains { text.contains("\"\($0)\"") }
    }

    /// Reads standard input without ever blocking on it: a closed pipe or a file returns at once, a terminal
    /// or an idle pipe returns empty when the budget runs out.
    static func readStandardInput(within budget: TimeInterval, limit: Int = quickPayloadLimit) -> Data {
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        let deadline = Date().addingTimeInterval(budget)
        while buffer.count < limit {
            var descriptor = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
            let remaining = Int32(max(0, deadline.timeIntervalSinceNow * 1000))
            guard poll(&descriptor, 1, remaining) > 0, descriptor.revents & Int16(POLLNVAL) == 0 else { break }
            let count = read(STDIN_FILENO, &chunk, min(chunk.count, limit - buffer.count))
            guard count > 0 else { break }
            buffer.append(chunk, count: count)
        }
        return buffer
    }
}

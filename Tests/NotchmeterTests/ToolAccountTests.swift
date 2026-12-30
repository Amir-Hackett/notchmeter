import Foundation
import Testing
@testable import Notchmeter

/// A second login of Claude Code or Codex (ToolAccounts.swift): found by its folder, read from its own credential
/// and no other, and metered beside the tool's own login without either one's trouble becoming the other's. Every
/// folder and every credential here is a fixture; no test meets this Mac's own.
@MainActor @Suite struct ToolAccounts {
    init() { Localization.use(language: "en") }

    nonisolated static let now = DateParsing.iso8601("2026-12-30T12:00:00Z")!
    nonisolated static let claudeLogin = Data(#"{"claudeAiOauth":{"accessToken":"fixture-work","expiresAt":1900000000000,"subscriptionType":"team"}}"#.utf8)
    nonisolated static let codexLogin = Data(#"{"tokens":{"access_token":"fixture-codex","account_id":"fixture"}}"#.utf8)

    // MARK: - Fixtures

    nonisolated static func session(_ used: Double, resets: Date? = nil) -> LimitWindow {
        LimitWindow(id: "five_hour", label: .key("Session"), usedFraction: used, resetsAt: resets, periodDuration: Period.fiveHours)
    }

    nonisolated static func weekly(_ used: Double) -> LimitWindow {
        LimitWindow(id: "seven_day", label: .key("Weekly"), usedFraction: used, resetsAt: nil, periodDuration: Period.week)
    }

    nonisolated static func reading(_ windows: [LimitWindow], tool: ToolID = .claude, plan: String? = "Max") -> UsageReading {
        UsageReading(tool: tool, windows: windows, plan: plan, fetchedAt: now, observedAt: nil)
    }

    func withHome(_ body: (URL) throws -> Void) throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("notchmeter-accounts-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        try body(home)
    }

    func folder(_ name: String, in home: URL, file: String? = nil, _ data: Data = Data()) throws {
        let folder = home.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        if let file { try data.write(to: folder.appendingPathComponent(file)) }
    }

    func finder(_ home: URL, keychain: Set<String> = []) -> ToolAccountFinder {
        ToolAccountFinder(home: home, own: [.claude: home.appendingPathComponent(".claude"), .codex: home.appendingPathComponent(".codex")],
                          keychainHolds: { keychain.contains($0) })
    }

    let work = ToolAccount(tool: .claude, folder: "/Users/example/.claude-work")

    /// A store whose tools and accounts answer from providers a test can change under it. `started` stays false, so
    /// nothing is read but what the test reads.
    func withStore(_ name: String, own: UsageReading? = ToolAccounts.reading([ToolAccounts.session(0.2), ToolAccounts.weekly(0.1)]),
                   _ body: (UsageStore, SwitchableProvider, SwitchableProvider, UserDefaults) async throws -> Void) async throws {
        let suite = "NotchmeterTests.ToolAccounts.\(name)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        let prefs = Preferences(defaults: defaults)
        prefs.enabledTools = [.claude, .codex]
        let main = SwitchableProvider(own.map { .success($0) } ?? .failure(.notSignedIn("out")))
        let other = SwitchableProvider(.success(Self.reading([Self.session(0.6), Self.weekly(0.4)], plan: "Team")))
        let store = UsageStore(prefs: prefs, providers: [main], cache: ReadingCache(defaults: defaults), defaults: defaults,
                               drainLog: nil, reportFile: nil, accountProvider: { _ in other })
        try await body(store, main, other, defaults)
    }

    // MARK: - Identity

    /// Claude Code's own naming, checked against digests worked out with another tool (`shasum -a 256`). A change
    /// here is a change to which Keychain item is asked for.
    @Test func theKeychainItemIsNamedTheWayClaudeCodeNamesIt() {
        #expect(ClaudeProvider.keychainServices(folder: "/Users/example/.claude-work")
            == ["Claude Code-credentials-dd1118a7", "Claude Code-credentials-16c171f6"])
        #expect(ToolAccount(tool: .claude, folder: "/Users/example/.claude-work/").id == "dd1118a7", "a trailing slash is the same account")
        #expect(ToolAccount.tag(of: "/Users/example/.claude-cafe\u{301}") == ToolAccount.tag(of: "/Users/example/.claude-caf\u{e9}"),
                "one folder, however its name is composed")
    }

    @Test func aHookSaysWhichLoginItRanUnder() throws {
        #expect(ToolAccount.tag(for: .claude, environment: ["CLAUDE_CONFIG_DIR": "/Users/example/.claude-work"]) == "dd1118a7")
        #expect(ToolAccount.tag(for: .claude, environment: ["CLAUDE_CONFIG_DIR": ""]) == nil)
        #expect(ToolAccount.tag(for: .claude, environment: ["CODEX_HOME": "/Users/example/.codex-work"]) == nil)
        #expect(ToolAccount.tag(for: .cursor, environment: ["CLAUDE_CONFIG_DIR": "/Users/example/.claude-work"]) == nil)

        var message = Hook.Message(event: "Stop", needsInput: false, sessionID: "a1")
        #expect(message.userInfo[Hook.accountKey] == nil, "a session of the tool's own login sends what it always has")
        message.account = "dd1118a7"
        var info = message.userInfo
        let read = try #require(Hook.Message(userInfo: info))
        #expect(read.account == "dd1118a7")
        info[Hook.accountKey] = "/Users/example/.claude-work"
        let forged = try #require(Hook.Message(userInfo: info))
        #expect(forged.account == nil, "a tag and nothing else")
    }

    @Test func aFolderNamesItsAccountUntilTheUserDoes() {
        #expect(work.defaultName == "Work")
        #expect(ToolAccount(tool: .codex, folder: "/Volumes/x/client logins").defaultName == "Client logins")
        var settings = AccountSettings()
        settings.names[work.id] = "  "
        #expect(settings.name(of: work) == "Work")
        settings.names[work.id] = " Acme "
        #expect(settings.name(of: work) == "Acme")
    }

    @Test func windowIDsKeepTheAccountAndGiveBackTheVendors() {
        let id = AccountWindows.id("weekly_scoped.opus", account: "dd1118a7")
        #expect(id == "acct.dd1118a7.weekly_scoped.opus")
        #expect(AccountWindows.vendorID(id) == "weekly_scoped.opus")
        #expect(AccountWindows.account(of: id) == "dd1118a7")
        #expect(AccountWindows.vendorID("five_hour") == "five_hour")
        #expect(AccountWindows.account(of: "five_hour") == nil)
    }

    // MARK: - Finding them

    @Test func onlyAFolderThatHoldsALoginIsFound() throws {
        try withHome { home in
            try folder(".claude", in: home, file: ".credentials.json", Self.claudeLogin)
            try folder(".claude-work", in: home, file: ".credentials.json", Self.claudeLogin)
            try folder(".claude-empty", in: home)
            try folder(".claude-torn", in: home, file: ".credentials.json", Data("{".utf8))
            try folder(".claude-keychain", in: home)
            try folder(".codex-work", in: home, file: "auth.json", Self.codexLogin)
            try folder(".codex-key", in: home, file: "auth.json", Data(#"{"OPENAI_API_KEY":"x","tokens":null}"#.utf8))
            try Data().write(to: home.appendingPathComponent(".claude-file"))
            let item = ClaudeProvider.keychainServices(folder: home.appendingPathComponent(".claude-keychain").path)[0]
            let found = finder(home, keychain: [item, "Claude Code-credentials"]).find(AccountSettings())
            #expect(found.map(\.defaultName) == ["Keychain", "Work", "Work"])
            #expect(found.map(\.tool) == [.claude, .claude, .codex])
            #expect(!found.contains { $0.added })
        }
    }

    /// The tool's own folder under another name, or a folder whose login file is the tool's own, is one account seen
    /// twice.
    @Test func theToolsOwnLoginIsNeverASecondOne() throws {
        try withHome { home in
            let fm = FileManager.default
            try folder(".claude", in: home, file: ".credentials.json", Self.claudeLogin)
            try fm.createSymbolicLink(at: home.appendingPathComponent(".claude-link"), withDestinationURL: home.appendingPathComponent(".claude"))
            try folder(".claude-shared", in: home)
            try fm.createSymbolicLink(at: home.appendingPathComponent(".claude-shared/.credentials.json"),
                                      withDestinationURL: home.appendingPathComponent(".claude/.credentials.json"))
            #expect(finder(home).find(AccountSettings()).isEmpty)
            var settings = AccountSettings()
            settings.folders["claude"] = [home.appendingPathComponent(".claude").path]
            #expect(finder(home).find(settings).isEmpty, "added by hand, it is still the tool's own")
        }
    }

    @Test func aFolderAddedByHandIsKeptWhateverIsInIt() throws {
        try withHome { home in
            try folder("logins", in: home)
            try folder(".claude-work", in: home, file: ".credentials.json", Self.claudeLogin)
            var settings = AccountSettings()
            settings.folders["claude"] = [home.appendingPathComponent("logins").path, home.appendingPathComponent(".claude-work").path]
            let found = finder(home).find(settings)
            #expect(found.map(\.defaultName) == ["Work", "Logins"])
            #expect(found.map(\.added) == [true, true], "found and added is one account")
        }
    }

    // MARK: - Its credential and no other

    /// The default login's chain ends in `~/.claude`'s file and a token from the environment; a second login's must
    /// not, or one account's figures would be shown under another's name.
    @Test func aSecondLoginNeverReadsAnothersCredential() throws {
        try withHome { home in
            try folder(".claude-work", in: home)
            let account = ToolAccount(tool: .claude, folder: home.appendingPathComponent(".claude-work").path)
            var asked: [String] = []
            let missing: (String, Bool) throws -> Data = { service, _ in
                asked.append(service)
                throw KeychainError.notFound
            }
            #expect(throws: ProviderError.self) {
                try ClaudeProvider.resolveCredentials(account: account, mayPrompt: false, keychain: missing, securityTool: { _ in nil })
            }
            #expect(!asked.isEmpty)
            #expect(!asked.contains("Claude Code-credentials"), "the default login's item is never asked for")
            try Self.claudeLogin.write(to: home.appendingPathComponent(".claude-work/.credentials.json"))
            let read = try ClaudeProvider.resolveCredentials(account: account, mayPrompt: false, keychain: missing, securityTool: { _ in nil })
            #expect(read.accessToken == "fixture-work")
        }
    }

    @Test func aDeniedItemIsAskedForOnlyWhenTheUserAsks() throws {
        var prompts: [Bool] = []
        let denied: (String, Bool) throws -> Data = { _, prompt in
            prompts.append(prompt)
            throw KeychainError.denied(errSecInteractionNotAllowed)
        }
        var tool: [String] = []
        _ = try? ClaudeProvider.resolveCredentials(account: work, mayPrompt: false, keychain: denied, securityTool: { tool.append($0); return nil })
        #expect(prompts == [false])
        #expect(tool == ["Claude Code-credentials-dd1118a7"], "the security tool is asked for the item that was refused")
        prompts = []
        _ = try? ClaudeProvider.resolveCredentials(account: work, mayPrompt: true, keychain: denied, securityTool: { _ in nil })
        #expect(prompts == [false, true])
    }

    // MARK: - One login's trouble is its own

    @Test func withNoSecondLoginTheToolReadsAsItAlwaysHas() async throws {
        try await withStore("alone") { store, _, _, _ in
            await store.refresh(.claude, force: true)
            #expect(store.accounts.isEmpty)
            #expect(store.ringReading(.claude) == store.status(.claude).reading)
            #expect(store.ringStatus(.claude) == store.status(.claude))
            #expect(store.accountReports.isEmpty)
        }
    }

    @Test func aFailingLoginLeavesTheOtherAlone() async throws {
        try await withStore("independent") { store, main, other, _ in
            store.setAccounts([work])
            await store.refresh(.claude, force: true)
            await store.refresh(work, force: true)
            #expect(store.status(.claude).reading?.windows.first?.usedFraction == 0.2)
            #expect(store.status(of: work).reading?.windows.first?.usedFraction == 0.6)

            await other.answer(.failure(.rateLimited(retryAfter: 300)))
            await store.refresh(work, force: true)
            #expect(store.status(.claude).staleReading == nil, "the tool's own login is as live as it was")
            guard case .rateLimited(_, let kept) = store.status(of: work) else {
                Issue.record("the account's wait is its own state")
                return
            }
            #expect(kept?.windows.first?.usedFraction == 0.6, "with its last figures kept")

            await other.answer(.success(Self.reading([Self.session(0.7)])))
            await store.refresh(work, force: true)
            await main.answer(.failure(.notSignedIn("out")))
            await store.refresh(.claude, force: true)
            #expect(store.status(.claude).problem != nil)
            #expect(store.status(of: work).problem == nil)
            #expect(store.status(of: work).reading?.windows.first?.usedFraction == 0.7)
        }
    }

    /// A ring set to a login that has stopped answering is empty, never an old number drawn as a live one.
    @Test func aStaleLoginsRingHasNoFigure() async throws {
        try await withStore("stale") { store, _, other, _ in
            store.setAccounts([work])
            await store.refresh(.claude, force: true)
            await store.refresh(work, force: true)
            let id = AccountWindows.id("five_hour", account: work.id)
            #expect(store.ringReading(.claude)?.windows.first { $0.id == id }?.usedFraction == 0.6)
            #expect(store.ringReading(.claude)?.windows.first { $0.id == id }?.label == "Work Session")
            await other.answer(.failure(.notSignedIn("out")))
            await store.refresh(work, force: true)
            let window = store.ringReading(.claude)?.windows.first { $0.id == id }
            #expect(window != nil, "still there to be picked")
            #expect(window?.usedFraction == nil)
        }
    }

    @Test func aWaitIsServedPerLogin() async throws {
        try await withStore("backoff") { store, _, other, _ in
            let home = ToolAccount(tool: .claude, folder: "/Users/example/.claude-home")
            store.setAccounts([home, work])
            #expect(store.accountDue(work))
            await other.answer(.failure(.rateLimited(retryAfter: 600)))
            await store.refresh(work, force: true)
            await other.answer(.success(Self.reading([Self.session(0.1)])))
            await store.refresh(home, force: true)
            // Used a moment ago, so both are on the working cadence (five minutes, ten on battery); only one has a
            // wait on top of it.
            store.hookReceived(message(from: home), now: Date())
            store.hookReceived(message(from: work), now: Date())
            let later = Date().addingTimeInterval(700)
            #expect(store.accountDue(home, now: later))
            #expect(!store.accountDue(work, now: later))
        }
    }

    @Test func switchedOffALoginIsForgottenAndNotRead() async throws {
        try await withStore("off") { store, _, other, defaults in
            store.setAccounts([work])
            await store.refresh(work, force: true)
            #expect(AccountReadingCache(defaults: defaults).load()[work.id] != nil)
            store.setEnabled(work, false)
            #expect(store.accountStatuses[work.id] == nil)
            #expect(AccountReadingCache(defaults: defaults).load()[work.id] == nil)
            let reads = await other.reads
            await store.refresh(work, force: true)
            #expect(await other.reads == reads)
            #expect(!store.accountDue(work))
            #expect(store.accounts == [work], "it stays in Settings to be switched on again")
        }
    }

    @Test func theLastReadingIsBackAfterARestart() async throws {
        try await withStore("cache") { store, _, other, defaults in
            store.setAccounts([work])
            await store.refresh(work, force: true)
            let next = UsageStore(prefs: store.prefs, providers: [], cache: ReadingCache(defaults: defaults), defaults: defaults,
                                  drainLog: nil, reportFile: nil, accountProvider: { _ in other })
            next.setAccounts([work])
            #expect(next.status(of: work).reading?.windows.first?.usedFraction == 0.6)
            #expect(next.status(.claude).reading == nil, "never as the tool's own")
        }
    }

    // MARK: - Rings and hidden windows

    @Test func aSecondLoginMovesNoRingNobodyPicked() async throws {
        try await withStore("rings") { store, _, _, _ in
            await store.refresh(.claude, force: true)
            let before = store.prefs.ringWindows(of: try #require(store.ringReading(.claude))).map(\.id)
            store.setAccounts([work])
            await store.refresh(work, force: true)
            let both = try #require(store.ringReading(.claude))
            #expect(store.prefs.ringWindows(of: both).map(\.id) == before)
            let id = AccountWindows.id("five_hour", account: work.id)
            store.prefs.setRingWindow(at: 1, to: id, in: both)
            #expect(store.prefs.ringWindows(of: both).map(\.id)[1] == id)
        }
    }

    @Test func aWindowIsHiddenForEveryLoginOfItsTool() async throws {
        try await withStore("hidden") { store, _, _, _ in
            store.setAccounts([work])
            await store.refresh(.claude, force: true)
            await store.refresh(work, force: true)
            store.prefs.setHidden(true, window: Self.weekly(0.1), of: .claude)
            let shown = store.prefs.shownWindows(of: try #require(store.ringReading(.claude))).map(\.id)
            #expect(shown == ["five_hour", AccountWindows.id("five_hour", account: work.id)])
        }
    }

    /// Someone whose every login is in a folder of its own still has a ring to look at.
    @Test func aToolWithOnlyOtherLoginsDrawsTheirs() async throws {
        try await withStore("only", own: nil) { store, _, _, _ in
            store.setAccounts([ToolAccount(tool: .codex, folder: "/Users/example/.codex-work")])
            let account = store.accounts[0]
            await store.refresh(account, force: true)
            #expect(store.isInstalled(.codex))
            guard case .ready(let reading) = store.ringStatus(.codex) else {
                Issue.record("the readout is drawn from the login that answered")
                return
            }
            let drawn = store.prefs.ringWindows(of: reading).map(\.isAccount)
            #expect(!drawn.isEmpty)
            #expect(!drawn.contains(false))
        }
    }

    // MARK: - Hooks and the status line

    func message(from account: ToolAccount?, event: String = "Stop") -> Hook.Message {
        var message = Hook.Message(event: event, needsInput: false, sessionID: account?.id ?? "main")
        message.account = account?.id
        return message
    }

    @Test func aStatusLineIsReadAsItsOwnLogins() async throws {
        try await withStore("statusline") { store, _, _, _ in
            store.setAccounts([work])
            await store.refresh(.claude, force: true)
            await store.refresh(work, force: true)
            let now = Date()
            var line = StatuslineFirst.statusline(receivedAt: now)
            line.account = work.id
            store.statuslineReceived(line, now: now)
            #expect(store.status(of: work).reading?.windows.first?.usedFraction == 0.61)
            #expect(store.status(.claude).reading?.windows.first?.usedFraction == 0.2, "the tool's own login did not move")
            #expect(!store.accountDue(work, now: now), "a fresh line stands in for the endpoint here too")

            store.setEnabled(work, false)
            store.statuslineReceived(line, now: now)
            #expect(store.accountStatuses[work.id] == nil)
            #expect(store.status(.claude).reading?.windows.first?.usedFraction == 0.2, "nor when that login is off")

            line.account = "00000000"
            store.statuslineReceived(line, now: now)
            #expect(store.status(.claude).reading?.windows.first?.usedFraction == 0.61, "a tag nobody knows is read as before there were tags")
        }
    }

    @Test func aLimitHitUnderAnotherLoginIsNotTheToolsOwn() {
        var tracker = SessionTracker()
        var hit = Hook.Message(event: "StopFailure", needsInput: false, sessionID: "a1", failure: "rate_limit")
        hit.account = work.id
        tracker.apply(hit, now: Self.now)
        #expect(tracker.limitHitTools(now: Self.now) == [.claude])
        #expect(tracker.limitHitTools(now: Self.now, besides: [work.id]).isEmpty)
    }

    // MARK: - Advice

    func advice(own: [LimitWindow], work windows: [LimitWindow], tool: ToolID = .claude) -> [Advice] {
        var context = Advisor.Context(readings: [Self.reading(own, tool: tool)], awaitingInput: [], cost: nil, timeFormat: .twentyFourHour, now: Self.now, calendar: .current)
        let other = Self.reading(windows, tool: tool)
        context.accounts = [Advisor.Account(id: work.id, name: "Work", reading: other, tagged: AccountWindows.tagged(other, account: work.id, name: "Work"))]
        return Advisor.advise(context)
    }

    @Test func oneLoginNearlyOutNamesTheOneWithRoom() {
        let toWork = advice(own: [Self.session(0.95), Self.weekly(0.3)], work: [Self.session(0.1), Self.weekly(0.4)])
        #expect(toWork.map(\.text).contains("Claude Work has 60% of its weekly left."), "by its tightest window, not its emptiest")
        let toMain = advice(own: [Self.session(0.1), Self.weekly(0.2)], work: [Self.session(0.95), Self.weekly(0.4)])
        #expect(toMain.map(\.text) == ["Claude main login has 80% of its weekly left."])
        #expect(advice(own: [Self.session(0.95)], work: [Self.session(0.92)]).isEmpty, "no room, nothing to say")
        #expect(advice(own: [Self.session(0.3)], work: [Self.session(0.1)]).isEmpty, "and nothing while neither is short")
    }

    /// Opus used up at work and Sonnet free at home is not a model anyone can switch to.
    @Test func modelsAreNeverRoutedAcrossLogins() {
        func model(_ name: String, _ used: Double) -> LimitWindow {
            LimitWindow(id: "weekly_\(name)", label: .scoped(model: name, of: .key("Weekly")), usedFraction: used, resetsAt: Self.now.addingTimeInterval(86400),
                        periodDuration: Period.week, model: name)
        }
        let mixed = advice(own: [model("Opus", 1)], work: [model("Sonnet", 0.1)])
        #expect(!mixed.contains { $0.text.contains("Sonnet") })
        #expect(AccountWindows.tagged(Self.reading([model("Opus", 1)]), account: work.id, name: "Work").windows[0].model == nil)
    }

    // MARK: - The report

    @Test func theReportListsALoginUnderItsToolAndLeavesTheRestAsItWas() throws {
        let own = Self.reading([Self.session(0.2)])
        let plain = UsageReport(tools: [.claude: .ready(own)], order: [.claude], cost: nil, advice: [], now: Self.now)
        let account = UsageReport.Account(tool: .claude, id: work.id, name: "Work", status: .ready(Self.reading([Self.session(1)], plan: "Team")))
        let both = UsageReport(tools: [.claude: .ready(own)], order: [.claude], cost: nil, advice: [], accounts: [account], now: Self.now)
        func claude(_ report: UsageReport) throws -> [String: Any] {
            let tools = try #require(report.object["tools"] as? [[String: Any]])
            return try #require(tools.first { $0["tool"] as? String == "claude" })
        }
        let alone = try claude(plain), beside = try claude(both)
        #expect(alone["accounts"] == nil)
        let listed = try #require(beside["accounts"] as? [[String: Any]])
        #expect(listed.count == 1)
        #expect(listed[0]["id"] as? String == work.id)
        #expect(listed[0]["name"] as? String == "Work")
        #expect((listed[0]["windows"] as? [[String: Any]])?.count == 1)
        #expect((beside["windows"] as? [[String: Any]])?.count == 1, "the tool's own windows are its own")
        let text = CommandLineTool.describe(both.object)
        #expect(text.contains("Claude Work (Team): ready\n  Session: 100%"), "and the command prints it by name")
        #expect(both.exitCode == plain.exitCode, "a script asks about the login it runs under")
    }
}

/// A provider whose next answer a test sets.
actor SwitchableProvider: UsageProvider {
    nonisolated let tool: ToolID = .claude
    private var outcome: Result<UsageReading, ProviderError>
    private(set) var reads = 0

    init(_ outcome: Result<UsageReading, ProviderError>) { self.outcome = outcome }

    func answer(_ outcome: Result<UsageReading, ProviderError>) { self.outcome = outcome }

    nonisolated var refreshInterval: TimeInterval { 300 }
    nonisolated func isInstalled() -> Bool { true }
    func fetch() async throws -> UsageReading { try await fetch(interactive: false) }
    func fetch(interactive: Bool) async throws -> UsageReading {
        reads += 1
        return try outcome.get()
    }
}

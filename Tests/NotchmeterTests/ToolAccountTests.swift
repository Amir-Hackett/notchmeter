import Foundation
import os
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

    /// Switched off is not looked into: a file that could not be read as a login would drop the row, and the Keychain
    /// would be asked for the item of a folder without one.
    @Test func aLoginSwitchedOffKeepsItsRowUnopened() throws {
        try withHome { home in
            try folder(".codex-work", in: home, file: "auth.json", Data("not opened".utf8))
            try folder(".claude-work", in: home)
            let asked = OSAllocatedUnfairLock(initialState: [String]())
            var finder = finder(home)
            finder.keychainHolds = { service in
                asked.withLock { $0.append(service) }
                return false
            }
            let codex = ToolAccount(tool: .codex, folder: home.appendingPathComponent(".codex-work").path)
            let claude = ToolAccount(tool: .claude, folder: home.appendingPathComponent(".claude-work").path)
            var settings = AccountSettings()
            settings.off = [codex.id, claude.id]
            #expect(finder.find(settings) == [claude, codex])
            #expect(asked.withLock { $0 }.isEmpty)
            settings.off = []
            #expect(finder.find(settings).isEmpty, "on again, each has to hold a login")
        }
    }

    /// One folder can hold a login of each tool, and they are two accounts.
    @Test func oneFolderUnderBothToolsIsTwoAccounts() throws {
        let claude = ToolAccount(tool: .claude, folder: "/Users/example/logins"), codex = ToolAccount(tool: .codex, folder: "/Users/example/logins")
        #expect(claude.id != codex.id)
        #expect(ToolAccount.tag(for: .claude, environment: ["CLAUDE_CONFIG_DIR": "/Users/example/logins/"]) == claude.id)
        #expect(ToolAccount.tag(for: .codex, environment: ["CODEX_HOME": "/Users/example/logins/"]) == codex.id)
        #expect(ToolAccount.isTag(codex.id))
    }

    // MARK: - Its credential and no other

    /// A folder added by hand is listed whatever is in it, so the link is refused where the file is read as well.
    @Test func aLinkToTheMainLoginIsNotASecondOne() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("notchmeter-accounts-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        // Expired, so that a read which did take it would stop there and send nothing. Put together here and not
        // written out, since a token written out is what the secret scan looks for.
        let token = ["{}", #"{"exp":1}"#].map { Data($0.utf8).base64EncodedString() }.joined(separator: ".") + ".x"
        let expired = try JSONSerialization.data(withJSONObject: ["tokens": ["access_token": token, "account_id": "fixture"]])
        try folder(".claude", in: home, file: ".credentials.json", Self.claudeLogin)
        try folder(".codex", in: home, file: "auth.json", expired)
        try folder("logins", in: home)
        let logins = home.appendingPathComponent("logins")
        let mainFile = home.appendingPathComponent(".claude/.credentials.json"), mainCodex = home.appendingPathComponent(".codex")
        try FileManager.default.createSymbolicLink(at: logins.appendingPathComponent(".credentials.json"), withDestinationURL: mainFile)
        try FileManager.default.createSymbolicLink(at: logins.appendingPathComponent("auth.json"), withDestinationURL: mainCodex.appendingPathComponent("auth.json"))

        #expect(throws: ProviderError.notSignedIn(L("Sign in to Claude Code to read your usage"))) {
            try ClaudeProvider.resolveCredentials(account: ToolAccount(tool: .claude, folder: logins.path), mayPrompt: false, mainFiles: [mainFile],
                                                  keychain: { _, _ in throw KeychainError.notFound }, securityTool: { _ in nil })
        }
        let codex = CodexProvider(root: logins, readResetCredits: { false }, secondLogin: true, mainHomes: [mainCodex])
        await #expect(throws: ProviderError.notSignedIn(L("Sign in to Codex (run `codex login`) to read your usage"))) {
            _ = try await codex.fetch()
        }
    }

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

    /// Every window of the tool's own login hidden, one is still shown (WindowFloor) and still has the ring, whatever
    /// the other login has on show.
    @Test func anotherLoginsWindowTakesNoRingFromAHiddenOne() async throws {
        try await withStore("floor") { store, _, other, _ in
            await store.refresh(.claude, force: true)
            store.prefs.hiddenWindows[.claude] = ["five_hour", "seven_day"]
            store.setAccounts([work])
            await other.answer(.success(Self.reading([Self.session(0.6), Self.extra])))
            await store.refresh(work, force: true)
            let both = try #require(store.ringReading(.claude))
            #expect(store.prefs.shownWindows(of: both).map(\.id) == ["five_hour", AccountWindows.id("extra_usage", account: work.id)])
            #expect(store.prefs.ringWindows(of: both).map(\.id) == ["five_hour"])
        }
    }

    nonisolated static let extra = LimitWindow(id: "extra_usage", label: .key("Extra usage"), usedFraction: 0.5, resetsAt: nil, amountUSD: 5)

    @Test func aWindowOnlyTheOtherLoginHasCanBeHidden() async throws {
        try await withStore("hide") { store, _, other, _ in
            await store.refresh(.claude, force: true)
            store.setAccounts([work])
            await other.answer(.success(Self.reading([Self.session(0.6), Self.extra])))
            await store.refresh(work, force: true)
            let choices = store.hideChoices(.claude)
            #expect(choices.map(\.id) == ["five_hour", "seven_day", "extra_usage"], "each window once, by the vendor's id")
            let extra = try #require(choices.last)
            store.prefs.setHidden(true, window: extra.window, in: extra.reading)
            let shown = store.prefs.shownWindows(of: try #require(store.ringReading(.claude))).map(\.id)
            #expect(shown == ["five_hour", "seven_day", AccountWindows.id("five_hour", account: work.id)])
        }
    }

    // MARK: - Overlapping work

    /// A look that began before a folder was taken away and ended after must not bring it back.
    @Test func onlyTheNewestLookForLoginsCounts() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("notchmeter-accounts-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        try folder("logins", in: home)
        try folder(".claude-slow", in: home)
        let suite = "NotchmeterTests.ToolAccounts.scan"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        let calls = OSAllocatedUnfairLock(initialState: 0)
        let held = DispatchSemaphore(value: 0)
        var finder = finder(home)
        finder.keychainHolds = { _ in
            let first = calls.withLock { $0 += 1; return $0 == 1 }
            // Bounded, so a look nobody lets go of fails the test rather than hanging the run.
            if first { _ = held.wait(timeout: .now() + 20) }
            return false
        }
        let prefs = Preferences(defaults: defaults)
        prefs.accounts.folders["claude"] = [home.appendingPathComponent("logins").path]
        let store = UsageStore(prefs: prefs, providers: [], cache: ReadingCache(defaults: defaults), defaults: defaults, drainLog: nil, reportFile: nil,
                               accountFinder: finder, accountProvider: { _ in nil })
        let old = Task { await store.findAccounts() }
        for _ in 0..<2000 where calls.withLock({ $0 }) == 0 { try? await Task.sleep(nanoseconds: 2_000_000) }
        #expect(calls.withLock { $0 } > 0, "the first look is under way")
        await store.removeAccount(ToolAccount(tool: .claude, folder: home.appendingPathComponent("logins").path, added: true))
        #expect(store.accounts.isEmpty)
        held.signal()
        await old.value
        #expect(store.accounts.isEmpty)
    }

    /// Taken away and added again while a read is out: the old read's answer is dropped, and its end does not make
    /// room for a second read beside the new one.
    @Test func anOldReadHasNoSayInTheNewOnes() async throws {
        let suite = "NotchmeterTests.ToolAccounts.slot"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        let prefs = Preferences(defaults: defaults)
        prefs.enabledTools = [.claude]
        let first = ParkedProvider(tool: .claude), second = ParkedProvider(tool: .claude)
        var providers = [first, second]
        let store = UsageStore(prefs: prefs, providers: [], cache: ReadingCache(defaults: defaults), defaults: defaults, drainLog: nil, reportFile: nil,
                               accountProvider: { _ in providers.removeFirst() })
        store.setAccounts([work])
        let old = Task { await store.refresh(work, force: true) }
        #expect(await first.fetchesBegun(1, within: 10))
        store.setAccounts([])
        store.setAccounts([work])
        let new = Task { await store.refresh(work, force: true) }
        #expect(await second.fetchesBegun(1, within: 10))
        await first.release()
        await old.value
        #expect(store.status(of: work).reading == nil, "the old read's answer is not the new account's")
        let third = Task { await store.refresh(work, force: true) }
        #expect(await !second.fetchesBegun(2), "the new read is still the one under way")
        await second.release()
        await new.value
        await third.value
        #expect(store.status(of: work).reading != nil)
    }

    /// The reset timer polls the logins, so a vendor slow to answer for one of them must hold up neither the other's
    /// read nor the timer.
    @Test func aSlowLoginHoldsUpNeitherTheNextNorTheTimer() async throws {
        let suite = "NotchmeterTests.ToolAccounts.slow"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        let prefs = Preferences(defaults: defaults)
        prefs.enabledTools = [.claude]
        let home = ToolAccount(tool: .claude, folder: "/Users/example/.claude-home")
        let slow = ParkedProvider(tool: .claude), next = ParkedProvider(tool: .claude)
        let store = UsageStore(prefs: prefs, providers: [], cache: ReadingCache(defaults: defaults), defaults: defaults, drainLog: nil, reportFile: nil,
                               accountProvider: { $0.id == home.id ? next : slow })
        store.setAccounts([work, home])
        var returned = false
        let poll = Task { await store.pollAccounts(); returned = true }
        #expect(await slow.fetchesBegun(1, within: 10))
        #expect(await next.fetchesBegun(1, within: 10), "the next login is read while the first is out")
        #expect(returned, "and the timer has its thread back")
        await slow.release()
        await next.release()
        await poll.value
        for _ in 0..<2000 where store.status(of: home).reading == nil || store.status(of: work).reading == nil {
            try? await Task.sleep(nanoseconds: 2_000_000)
        }
        #expect(store.status(of: work).reading != nil)
        #expect(store.status(of: home).reading != nil)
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

    /// While the status line reports, a turn's end reads nothing: what a hook asks for unasked by the user is held to
    /// the endpoint's own spacing, as the timer is.
    @Test func aHookLeavesTheEndpointToTheStatusLine() async throws {
        try await withStore("spacing") { store, _, other, _ in
            store.setAccounts([work])
            await store.refresh(work, force: true)
            var line = StatuslineFirst.statusline(receivedAt: Date())
            line.account = work.id
            store.statuslineReceived(line)
            let reads = await other.reads
            await store.refresh(work, force: true)
            #expect(await other.reads == reads)
            await store.refresh(work, force: true, interactive: true)
            #expect(await other.reads == reads + 1, "a Refresh still goes to the endpoint")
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

    /// A gateway's status line gives the spend limit no period, and a login that has used it up has no room.
    @Test func aSpentSpendLimitIsNoRoom() {
        let spent = LimitWindow(id: "spend_limit", label: .key("Spend limit"), usedFraction: 1, resetsAt: nil)
        let said = advice(own: [Self.session(0.95)], work: [Self.session(0.1), Self.weekly(0.4), spent])
        #expect(!said.contains { $0.id.hasPrefix("account/") })
        let capped = advice(own: [Self.session(0.95)], work: [Self.session(0.1), Self.weekly(0.4), Self.extra])
        #expect(capped.contains { $0.id.hasPrefix("account/") }, "extra usage is beside the limits, not one of them")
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

import AppKit
import os

private let log = Logger(subsystem: "com.amirhackett.notchmeter", category: "app")

@main
enum NotchmeterMain {
    @MainActor
    static func main() {
        let arguments = CommandLine.arguments
        // --hook [--tool codex|cursor|gemini|copilot|kimi|opencode] [--event <name>]: an assistant's hook command; must
        // return within 50 ms, so nothing else is set up first.
        if arguments.contains("--hook") {
            Hook.runCommand(arguments: arguments)
        }
        // --statusline: Claude Code's status-line command; forwards the payload and prints one line.
        if arguments.contains("--statusline") {
            Statusline.runCommand(arguments: arguments)
        }
        // --lang zh-Hans: pin the copy to one shipped language, whatever System Settings says; nothing is read before it.
        if let index = arguments.firstIndex(of: "--lang"), index + 1 < arguments.count {
            Localization.use(language: arguments[index + 1])
        }
        // --no-prompt: never raise the Keychain dialog; a locked item reports "needs attention" instead. The
        // command-line tool and the MCP server run headless and never ask either.
        if arguments.contains("--no-prompt") || arguments.contains("--smoke") || arguments.contains("--render-assets") || arguments.contains("--render-gallery")
            || arguments.contains("--render-dashboard") || arguments.contains("--mcp") || CommandLineTool.isInvokedAsTool(arguments: arguments) {
            Keychain.setPromptsAllowed(false)
        }
        // --e2e-oracle <path> (or NOTCHMETER_ORACLE): a JSON line per state change for a tester (docs/testing.md).
        // Started before anything that reports, so the launch preferences are the first lines.
        if let path = Oracle.path() {
            Oracle.shared.start(path: path)
        }
        ModelPricing.loadOverrides()
        // The cached catalog, so the command-line tool and the MCP server price the way the app does; the app
        // itself fetches a fresh one through PricingCatalogFetcher once it is up.
        PricingCatalog.applyCached()
        NetworkSession.configure(proxy: UserDefaults.standard.string(forKey: "proxyURL"))
        if CommandLineTool.isInvokedAsTool(arguments: arguments) {
            CommandLineTool.run(arguments: arguments)
        }
        if arguments.contains("--mcp") {
            Task.detached {
                await MCPServer(report: {
                    if let (data, _) = CommandLineTool.cachedReport(force: false), let cached = UsageReport.decode(data) { return cached }
                    return await Probe.gather()
                }).run()
                exit(0)
            }
            RunLoop.main.run()
        }
        if arguments.contains("--menu-bar") {
            MenuBarExtent.printInventory()
            return
        }
        if arguments.contains("--probe") {
            Probe.run(json: arguments.contains("--json"), history: arguments.contains("--history"))
            return
        }
        // One app at a time: a second copy would put a second icon in the bar and a second panel over the same
        // notch, which reads as a stray rectangle nothing will close rather than as two apps (SingleInstance.swift).
        guard SingleInstance.claim(arguments: arguments) else {
            log.notice("another copy is already running; asking it to show itself and exiting")
            SingleInstance.askRunningCopyToShowItself()
            return
        }
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let delegate = AppDelegate()
        AppDelegate.shared = delegate
        app.delegate = delegate
        app.run()
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    static var shared: AppDelegate?

    let prefs = Preferences()
    let actions = NotchActions()
    let notifier = Notifier()
    let requests = SettingsRequests()
    private(set) var store: UsageStore!
    private var presenters: [any PanelPresenting] = []
    private var settings: SettingsWindowController?
    private var settingsObserver: NSObjectProtocol?
    /// The first-launch Welcome (WelcomeWindow), kept only while it is up.
    private var welcome: WelcomeWindowController?
    private var welcomeObserver: NSObjectProtocol?
    private var dashboard: DashboardWindowController?
    private var dashboardObserver: NSObjectProtocol?
    /// The usage card's studio (ShareCardWindow), built the first time it is asked for.
    private var shareCard: ShareCardWindowController?
    private var shareCardObserver: NSObjectProtocol?
    /// The one-time offer of the card after an update (ShareCardOffer): looks every half minute until it has
    /// opened the card or found a reason not to for this version.
    private var shareCardOffer: Task<Void, Never>?
    private var snapshotObserver: NSObjectProtocol?
    private var reopenObserver: NSObjectProtocol?
    private var screenObserver: NSObjectProtocol?
    private(set) var updater: Updater?
    let updaterGate = Updater.gate()
    private var holds = PanelHolds()
    private var menuBarItem: MenuBarItem?
    private let capture = ScreenCaptureMonitor()
    private var localAPI: LocalAPI?
    private var hotkeyIDs: [UInt32] = []
    private var screenKey = ""
    /// Each rebuild takes a number; a build for an older number is dropped, so two screen notifications a few
    /// milliseconds apart cannot leave two sets of presenters (and their monitors) alive.
    private var rebuildGeneration = 0
    private var screenDebounce: Task<Void, Never>?
    private var pointerMonitor: Any?
    private var pointerSettle: Task<Void, Never>?
    private let awake = AwakeKeeper()
    /// Notchmeter's published price catalog, fetched once a day while the switch is on (PricingCatalog.swift); a
    /// catalog that changes a rate re-runs the cost scan.
    private lazy var pricingCatalog = PricingCatalogFetcher(prefs: prefs, rescan: { [weak self] in
        guard let self else { return }
        Task { await self.store.refreshCost() }
    })
    /// The ECB's rate for *Fetch today's rate*; asks for nothing while that is off (ReferenceRates.swift).
    private lazy var rateFetcher = ReferenceRateFetcher(prefs: prefs)
    /// The one jump at a time back to a session's terminal (TerminalJump.swift).
    private let jumper = TerminalJump.Executor()
    private lazy var autoSideProbe = CompactStripProbe(store: store)
    /// Auto's watcher: idle unless the readouts are set to Auto, and never a timer (MenuBarExtent).
    private lazy var autoSide = AutoSideWatcher(prefs: prefs) { [weak self] in
        guard let self, let screen = self.presenter?.screen ?? NSScreen.main ?? NSScreen.screens.first else {
            return CompactMetrics(notch: .zero, tools: 0) { _ in 0 }
        }
        return CompactMetrics(notch: NotchController.notchRect(on: screen), tools: self.autoSideProbe.toolCount) {
            self.autoSideProbe.width($0)
        }
    }

    private var smokeRestoreEdge: PanelEdge?
    private var smokeRestoreStyle: CompactStyle?
    private var smokeRestoreVisibility: NotchVisibility?
    private var smokeRestoreDisplay: DisplayChoice?
    private var smokeRestoreDetails: Bool?

    static let screenDebounceInterval: TimeInterval = 0.15
    static let pointerSettleInterval: TimeInterval = 0.5

    /// The first presenter: the one on the built-in (or chosen) display.
    var presenter: (any PanelPresenting)? { presenters.first }

    /// The presenter whose screen holds the pointer (under "All displays"), else the first.
    var pointerPresenter: (any PanelPresenting)? {
        Self.presenter(for: NSEvent.mouseLocation, among: presenters) ?? presenters.first
    }

    static func presenter(for pointer: CGPoint, among presenters: [any PanelPresenting]) -> (any PanelPresenting)? {
        presenters.first { $0.screen.frame.contains(pointer) }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let arguments = CommandLine.arguments
        // --render-assets <dir>: the README's pictures from fixture readings; no store, no provider, no panel.
        if let index = arguments.firstIndex(of: "--render-assets"), index + 1 < arguments.count {
            exit(AssetRenderer.render(into: URL(fileURLWithPath: arguments[index + 1])) ? 0 : 1)
        }
        // --render-dashboard <dir>: the usage dashboard from the same fixtures, light and dark. Without a directory it
        // exits rather than falling through: the flag alone exempts this copy from the single-instance guard.
        if let index = arguments.firstIndex(of: "--render-dashboard") {
            guard index + 1 < arguments.count else {
                Probe.emit("render-dashboard: needs a directory")
                exit(2)
            }
            exit(AssetRenderer.dashboard(into: URL(fileURLWithPath: arguments[index + 1])) ? 0 : 1)
        }
        // --render-gallery <dir> [--gallery-scale 2]: the Product Hunt composites and thumbnail, from the same fixtures;
        // at 2 the same frames come out at 2540×1520, for the demo video.
        if let index = arguments.firstIndex(of: "--render-gallery"), index + 1 < arguments.count {
            if let scaleIndex = arguments.firstIndex(of: "--gallery-scale"), scaleIndex + 1 < arguments.count,
               let value = Double(arguments[scaleIndex + 1]), value >= 1, value <= 4 {
                AssetRenderer.galleryScale = CGFloat(value)
            }
            exit(AssetRenderer.gallery(into: URL(fileURLWithPath: arguments[index + 1])) ? 0 : 1)
        }
        if arguments.contains("--smoke"), let index = arguments.firstIndex(of: "--edge"), index + 1 < arguments.count,
           let edge = PanelEdge(rawValue: arguments[index + 1]) {
            smokeRestoreEdge = prefs.edge
            prefs.edge = edge
        }
        if arguments.contains("--smoke"), let index = arguments.firstIndex(of: "--compact-style"), index + 1 < arguments.count,
           let style = CompactStyle(rawValue: arguments[index + 1]) {
            smokeRestoreStyle = prefs.compactStyle
            prefs.compactStyle = style
        }
        if arguments.contains("--smoke"), let index = arguments.firstIndex(of: "--visibility"), index + 1 < arguments.count,
           let visibility = NotchVisibility(rawValue: arguments[index + 1]) {
            smokeRestoreVisibility = prefs.visibility
            prefs.visibility = visibility
        }
        if arguments.contains("--smoke"), let index = arguments.firstIndex(of: "--display"), index + 1 < arguments.count,
           let display = DisplayChoice(rawValue: arguments[index + 1]) {
            smokeRestoreDisplay = prefs.display
            prefs.display = display
        }
        if arguments.contains("--smoke"), let index = arguments.firstIndex(of: "--details"), index + 1 < arguments.count,
           ["on", "off"].contains(arguments[index + 1]) {
            smokeRestoreDetails = prefs.showDetails
            prefs.showDetails = arguments[index + 1] == "on"
        }
        MainMenu.install(actions: actions)
        AccessibilityDisplay.shared.reduceAnimations = prefs.reduceAnimations
        LegacyCaches.clean()
        CostHistory.migrateFromCaches()
        store = UsageStore(prefs: prefs, accountFinder: ToolAccountFinder())
        // An end-to-end run's stand-in for Cursor's window (FileCursorUI): only beside the oracle, and only once it writes.
        if let cards = FileCursorUI.path() { store.cursorUI = FileCursorUI(path: cards) }
        // The privacy setting is answered here, at the three places a banner is handed over (this pair and
        // `sessionEvent`), rather than by giving the Notifier the store: it stays a type with no dependencies,
        // which is what lets its copy be pinned in tests without Notification Center.
        store.deliverAlerts = { [weak self] alerts in
            guard let self else { return }
            self.notifier.send(alerts, context: self.store.adviceContext(), hidingFigures: self.store.hidesFigures)
        }
        store.deliverAdvice = { [weak self] advice in
            guard let self else { return }
            self.notifier.send(advice: advice, hidingFigures: self.store.hidesFigures)
        }
        store.deliverSessionEvent = { [weak self] event, session in self?.sessionEvent(event, session: session) }
        store.removeNotifications = { [weak self] identifiers in self?.notifier.remove(identifiers: identifiers) }
        store.promptRequested = { [weak self] session, request in self?.actions.showPrompt(session, request) }
        store.promptEnded = { [weak self] requestID in self?.actions.promptEnded(requestID) }
        store.cursorCardsChanged = { [weak self] started, ended in self?.cursorCardsChanged(started: started, ended: ended) }
        store.handedOff = { [weak self] in self?.handedOff() }
        store.panelIsOpen = { [weak self] in self?.presenters.contains { $0.hover.state == .expanded } ?? false }
        // The news peek is drawn by the notch strips alone (NotchController); the edge pills keep their readouts.
        store.canPeek = { [weak self] in
            self?.presenters.contains { ($0 as? NotchController)?.canShowPeek ?? false } ?? false
        }
        store.announceNews = { words in NotchNewsAnnouncer.post(words) }
        store.awakeChanged = { [weak self] hold in
            self?.awake.apply(hold: hold)
            self?.refreshFooterNote()
        }
        notifier.sound = { [weak self] event in self?.prefs.sound(for: event) ?? NotificationSound.defaultChoice }
        notifier.quiet = { [weak self] in self?.prefs.isQuietHour() ?? false }
        notifier.terminalRule = { [weak self] in self?.prefs.quietWhileTerminalFrontmost ?? true }
        notifier.onOpen = { [weak self] tool in self?.openFromNotification(tool) }
        store.start()
        pricingCatalog.start()
        requests.pricingCatalog = { [weak self] in self?.pricingCatalog }
        rateFetcher.start()
        actions.refresh = { [weak self] in self?.store.refreshAll(interactive: true) }
        actions.openSettings = { [weak self] in self?.showSettings() }
        actions.openSettingsPane = { [weak self] pane in self?.showSettings(pane: pane) }
        actions.openDashboard = { [weak self] in self?.showDashboard() }
        actions.openShareCard = { [weak self] cause in self?.showShareCard(cause: cause) }
        actions.showOptions = { [weak self] in self?.pointerPresenter?.showOptions() }
        actions.applyLayout = { [weak self] in self?.applyLayout() }
        actions.fullScreenApps = { [weak self] in self?.pointerPresenter?.fullScreenApps ?? [] }
        actions.togglePanel = { [weak self] in self?.pointerPresenter?.toggle(cause: .hotkey) }
        actions.copyPanelImage = { [weak self] in self?.copyPanelImage() }
        actions.installCommandLineTool = { [weak self] in self?.installCommandLineTool() }
        actions.sendFeedback = { [weak self] in self?.showFeedback() }
        actions.accessibilityIsStale = { [weak self] in
            guard let self, case .stale = self.autoSide.trust else { return false }
            return true
        }
        actions.fixAccessibility = { [weak self] in
            guard let self else { return }
            self.offerAccessibilityReset(replaced: self.accessibilityEntryWasReplaced)
        }
        actions.chooseCompactSide = { [weak self] side in
            guard let self, case .stale(_, let replaced) = self.autoSide.sideChosen(side) else { return }
            self.offerAccessibilityReset(replaced: replaced)
        }
        actions.showPrompt = { [weak self] session, request in self?.promptRequested(session, request) }
        actions.promptEnded = { [weak self] requestID in self?.promptEnded(requestID) }
        actions.passPrompt = { [weak self] in self?.passPrompts() }
        actions.openNews = { [weak self] news in
            guard let self else { return }
            let strips = self.presenters.compactMap { $0 as? NotchController }
            (strips.first { $0 === self.pointerPresenter } ?? strips.first { $0.canShowPeek })?.open(on: news)
        }
        actions.jump = { [weak self] session in
            guard let self, self.prefs.jumpToTerminal else { return }
            self.jumper.jump(session)
            // Where there is a window to go to, the panel gets out of its way, as it does for a plan (`handedOff`),
            // and at once: whether the jump landed is only known when its script returns, which for a terminal
            // asked for Automation the first time is after a prompt, with the panel standing over it meanwhile, and
            // a script that raised the terminal and then could not find the pane reports a jump that did not land.
            if NoticeCard.canJump(session, enabled: true) { self.handedOff() }
        }
        actions.dropFiles = { [weak self] urls, chosen in
            guard let self, self.prefs.fileDrop, !urls.isEmpty else { return }
            guard let session = chosen ?? FileDrop.target(among: self.store.sessions.all) else {
                self.showDropNotice(FileDrop.Notice(kind: .nothing, session: nil, files: urls.count))
                return
            }
            self.jumper.drop(urls, onto: session) { [weak self] kind in
                self?.showDropNotice(FileDrop.Notice(kind: kind, session: session, files: urls.count))
            }
        }
        actions.answerInCursor = { [weak self] session in
            guard let self else { return }
            if session.host == nil, let terminal = session.terminal, TerminalJump.resolve(terminal) != .none {
                self.jumper.jump(session)
                self.handedOff()
            } else if CursorPlanOpener.activateCursor() {
                self.handedOff()
            }
        }
        actions.offerHook = { [weak self] tool in self?.offerHook(for: tool) }
        requests.rootsChanged = { [weak self] in self?.store.reloadRoots() }
        requests.menuBarChanged = { [weak self] in self?.applyMenuBarItem() }
        requests.hotkeysChanged = { [weak self] in self?.registerHotkeys() }
        requests.localAPIChanged = { [weak self] in self?.applyLocalAPI() }
        requests.privacyChanged = { [weak self] in self?.applyPrivacy() }
        requests.awakeChanged = { [weak self] in self?.store.applyAwake() }
        requests.diagnostics = { [weak self] in self?.diagnostics() ?? "" }
        requests.diagnosticsInBackground = { [weak self] in await self?.diagnosticsOffMain() ?? "" }
        requests.installCommandLineTool = { [weak self] in self?.installCommandLineTool() }
        requests.showWelcomeTour = { [weak self] in self?.showWelcomeTour() }
        requests.updater = { [weak self] in self?.updater }
        buildPresenters()
        // The app's own menu bar icon is one of the status items Auto measures against, so it exists before the
        // first fit is taken.
        applyMenuBarItem()
        autoSide.refresh()
        // `--stale-sim` shows the stale-entry alert on a copy whose permission is in perfect order. Rehearsing it
        // otherwise means revoking a real Accessibility grant, which costs the tester the very minutes the alert
        // exists to save, and the alert is copy a person has to read to judge. It shows the replaced-copy wording;
        // `--stale-sim same` shows the same-copy one (the 2026-09-19 case, or a switch turned off by hand).
        if let at = arguments.firstIndex(of: "--stale-sim") {
            let replaced = arguments.dropFirst(at + 1).first != "same"
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(1))
                self.offerAccessibilityReset(replaced: replaced, simulated: true)
            }
        } else if !CommandLine.arguments.contains("--smoke"), case .stale(_, let replaced)? = autoSide.askAgainIfAutoIsStranded() {
            // Nil is a launch that asked nothing: a fixed side, a grant that holds, or a copy that has had its one
            // offer already (MenuBarExtent.asksAtLaunch). Only a launch that asked shows the alert.
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(1))
                self.offerAccessibilityReset(replaced: replaced)
            }
        }
        applyPrivacy()
        applyLocalAPI()
        applyPointerFollowing()
        registerHotkeys()
        observeSettings()
        screenObserver = NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.screensChanged() }
        }
        Oracle.shared.emit("launched", ["version": AppInfo.version, "edge": prefs.edge.rawValue, "visibility": prefs.visibility.rawValue,
                                        "compactStyle": prefs.compactStyle.rawValue, "toolOrder": prefs.toolOrder.map(\.rawValue),
                                        "display": prefs.display.rawValue, "bundle": Bundle.main.bundlePath])
        Oracle.shared.emit("screens", ["screens": NSScreen.descriptions])
        // A second copy that found the lock taken asks this one to show itself before it goes, so double-clicking
        // the app still opens the panel instead of appearing to do nothing.
        reopenObserver = DistributedNotificationCenter.default().addObserver(forName: SingleInstance.reopenNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                // Not under a window of the app's own: the panel is held closed for it, so a glance could not close.
                guard let self, !self.isSettingsVisible, !self.isDashboardVisible, !self.isShareCardVisible else { return }
                self.pointerPresenter?.glance()
            }
        }
        if Oracle.shared.isActive {
            snapshotObserver = DistributedNotificationCenter.default().addObserver(forName: Oracle.snapshotNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.emitSnapshot() }
            }
        }
        // A self check reports the gate and never starts Sparkle, so a signed build's --smoke neither reaches the feed
        // nor shows an update; it never touches settings.json either.
        if arguments.contains("--smoke") {
            Task { await self.smokeTest() }
        } else {
            if let updater = Updater.start(gate: updaterGate, beta: { [weak self] in self?.prefs.betaUpdates ?? false },
                                           session: { [weak self] shown in self?.updateSession(shown) }) {
                self.updater = updater
                actions.checkForUpdates = { updater.checkForUpdates() }
            }
            autoRepairHooks()
            store.hookInstalledTools = HookSettings.installedTools()
            store.hooksInstalled = !store.hookInstalledTools.isEmpty
            // Before the Welcome branch below marks a first launch welcomed: whether this copy has been through
            // the Welcome or the hook offer is what tells an update from a first install (ShareCardOffer.updated).
            noteLaunchedVersion()
            if Translocation.shouldOffer(bundlePath: Bundle.main.bundlePath) {
                Task { @MainActor in
                    try? await Task.sleep(for: .seconds(1))
                    self.hold(.alert, true)
                    Translocation.offerMove()
                    self.hold(.alert, false)
                }
            } else if !prefs.welcomed, !prefs.hookOfferShown {
                // A copy that has seen neither: the Welcome, whose last step is the hook offer with the status
                // line beside it, so the offer's own branch below never fires on top of it.
                prefs.welcomed = true
                prefs.hookOfferShown = true
                Task { @MainActor in
                    try? await Task.sleep(for: .seconds(2))
                    self.showWelcome()
                }
            } else if !prefs.hookOfferShown, store.isShown(.claude), HookSettings.status() == .notInstalled {
                prefs.hookOfferShown = true
                Task { @MainActor in
                    try? await Task.sleep(for: .seconds(2))
                    self.requests.hookOffer = true
                    self.showSettings()
                }
            } else if !prefs.welcomed {
                // Set up before the Welcome existed: it has been through the offer, so there is nothing to show.
                prefs.welcomed = true
            }
            scheduleShareCardOffer()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        HotkeyCenter.shared.unregisterAll()
        localAPI?.stop()
        store.stopListeningForHooks()
        // Cursor is told the app has stopped reading its windows, or it would go on believing a screen reader is there.
        store.cursorUI.release()
        awake.apply(hold: false)
        // The drain log's appends are asynchronous on its serial queue, and GCD does not run what is still queued
        // when the process exits, so the row for a reading adopted in the last moments before quit was lost until
        // 0.6.0. Bounded, so a quit never hangs behind a compaction.
        DrainLog.flush()
    }

    // MARK: - Hooks

    /// A hook (any assistant's user-level file, HookVendor) or status line that names an old copy of this app,
    /// or misses an event or the current flags, is rewritten at launch, after the usual backup, when the entry is
    /// provably Notchmeter's own; never from a build/ copy (the developer's own, which must not capture the user's
    /// installed one) and never under --smoke. One footer note covers however many files were touched.
    private func autoRepairHooks() {
        guard prefs.autoRepairHooks, HookRepair.mayRepair(executable: HookSettings.executablePath) else { return }
        var notes: [String] = []
        for vendor in HookVendor.allCases where HookSettings.status(vendor: vendor).needsRepair {
            do {
                let repaired = try HookSettings.repairInstall(vendor: vendor)
                if repaired.backup != nil {
                    if !notes.contains(L("Hook repaired")) { notes.append(L("Hook repaired")) }
                    log.notice("\(vendor.rawValue, privacy: .public) hook repaired to this executable; backup \(repaired.backup?.lastPathComponent ?? "", privacy: .public)")
                }
            } catch {
                log.error("\(vendor.rawValue, privacy: .public) hook repair failed: \(error.localizedDescription, privacy: .public)")
            }
        }
        if case .stale = HookSettings.statuslineStatus() {
            do {
                let installed = try HookSettings.installStatusline()
                if installed.backup != nil {
                    notes.append(L("Status line repaired"))
                    log.notice("status line repaired to this executable")
                }
            } catch {
                log.error("status line repair failed: \(error.localizedDescription, privacy: .public)")
            }
        }
        if !notes.isEmpty {
            store.setFooterNote(notes.joined(separator: " · "))
            Oracle.shared.emit("hookRepair", ["repaired": notes])
        }
    }

    // MARK: - Session attention

    /// The notification, then the notch itself: a glance or an open, on the presenter under the pointer. Both go
    /// through the one rule, with the same event, so the panel cannot disagree with the banner about whether the
    /// user is looking at the session — a wait the session has stopped for is worth the glance for the same
    /// reason it is worth the banner. They part in one place only, deliberately: the ceiling on repeat blocking
    /// waits (`Notifier.blockingWaitInterval`) is the notifier's own memory of what it has sent, and this call
    /// passes no allowance, so a second wait inside ten minutes still reaches the panel while the banner is held.
    /// A glance is three seconds of a panel that closes itself, silent and leaving nothing in Notification Center,
    /// and it shows the waiting session rather than a copy of it: the ceiling is on interruption, and that is not
    /// one. *Open the panel* is not a glance and is not capped either — it is off by default, and a panel the user
    /// asked to have opened is one they can close, where a banner they were never shown is one they cannot get
    /// back. Neither makes up for a held banner in the default setup, where `sessionAttention` is `.nothing` and
    /// nothing happens below this line at all.
    private func sessionEvent(_ event: Notifier.SessionEvent, session: AgentSession) {
        notifier.notify(event, session: session, hidingFigures: store.hidesFigures)
        // A compaction, a run of failures or an auto-mode denial is a notice and a word beside the notch, never a
        // glance or an opened panel: the attention setting is about a session that waits or has finished, and one
        // that is still working needs nothing from the user's screen.
        if case .trouble = event { return }
        let suppressed = Notifier.shouldSuppress(event: event, frontmost: NSWorkspace.shared.frontmostApplication?.bundleIdentifier,
                                                 quiet: prefs.isQuietHour(), host: session.host, terminalRule: prefs.quietWhileTerminalFrontmost)
        guard prefs.sessionAttention != .nothing, !suppressed,
              !isSettingsVisible, !isDashboardVisible, !isShareCardVisible, let presenter = pointerPresenter else { return }
        switch prefs.sessionAttention {
        case .glance:
            // The session's card alone (NoticeCard), not the whole panel. A panel already open is already being
            // read: the session's row and the advice line say it there.
            guard presenter.hover.state != .expanded else { break }
            let notice = AttentionNotice(session: session, event: event)
            store.attentionNotice = notice
            presenter.glance(for: NoticeCard.duration(for: notice))
            // A glance that opened nothing (Always open, with the panel put away by the shortcut) leaves no card
            // behind: the next opening would have shown it alone, for news long past.
            if presenter.hover.state != .expanded { store.attentionNotice = nil }
        case .openPanel: presenter.expandNow(cause: .notification)
        case .nothing: break
        }
    }

    // MARK: - Settings

    /// Collapses the panel first and holds it closed for as long as the window is up: the panel window spans the
    /// screen's height at a level above every other window, so Settings would otherwise open behind it. Opens on
    /// the screen the pointer is on.
    /// `pane` puts a particular sidebar row on screen: the window is built on it, or, once up, asked for it
    /// through `SettingsRequests.showPane`.
    func showSettings(pane: SettingsPane? = nil) {
        if settings == nil {
            let controller = SettingsWindowController(store: store, prefs: prefs, actions: actions, notifier: notifier, requests: requests,
                                                      pane: pane ?? .general)
            settings = controller
            if let window = controller.window {
                settingsObserver = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { [weak self] _ in
                    Task { @MainActor in self?.settingsDidClose() }
                }
            }
        } else if let pane {
            requests.showPane = pane
        }
        hold(.settings, true)
        prefs.refreshLaunchAtLogin()
        settings?.present(on: .pointerScreen, below: presenter?.hover.regions.compact, above: presenter?.window?.level,
                          aside: holds.contains(.update) || holds.contains(.alert))
        Oracle.shared.emit("settings", settingsFields(action: "shown"))
    }

    private func settingsDidClose() {
        ColourWell.closePanel()
        // The window is kept for next time; a feedback sheet it was closed under is not, or it would come back up
        // over whatever the next opening was for.
        requests.feedback = false
        hold(.settings, false)
        Oracle.shared.emit("settings", settingsFields(action: "hidden"))
        reopenPendingPrompt()
    }

    // MARK: - Welcome

    /// The first-launch Welcome, held open the way Settings is. Its install button closes it and opens Settings
    /// on Claude Code's page with the hook offer and the status line queued (`offerClaudeSetup`). A second ask while it
    /// is up brings the one already open forward rather than stacking another.
    private func showWelcome() {
        if let welcome {
            welcome.present(on: .pointerScreen)
            return
        }
        let connected = WelcomeWindowController.connected(hook: HookSettings.status(), statusline: HookSettings.statuslineStatus())
        let controller = WelcomeWindowController(connected: connected, openCode: store.isInstalled(.opencode), panelMode: store.prefs.panelMode,
                                                 install: { [weak self] in self?.offerClaudeSetup() },
                                                 finish: { [weak self] in self?.welcome?.close() })
        welcome = controller
        if let window = controller.window {
            welcomeObserver = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.welcomeDidClose() }
            }
        }
        hold(.welcome, true)
        controller.present(on: .pointerScreen)
        Oracle.shared.emit("settings", ["action": "welcome"])
    }

    /// Settings › General › "Show the welcome tour again". Settings steps aside first: it sits above the tour's
    /// level, and the tour's last step sends the reader back into it anyway.
    private func showWelcomeTour() {
        settings?.close()
        showWelcome()
    }

    private func welcomeDidClose() {
        hold(.welcome, false)
        if let welcomeObserver { NotificationCenter.default.removeObserver(welcomeObserver) }
        welcomeObserver = nil
        welcome = nil
        reopenPendingPrompt()
    }

    /// The Sessions card's upgrade line (SessionsCard, a row found without the hook): the hook's own install flow,
    /// never an install. For Claude Code the offer sheet the first launch raises, over Integrations; for any other
    /// assistant Integrations itself, where its row's Add button is the installer. Either way the file is written
    /// only on the user's click there, after the usual backup (HookSettings.install).
    private func offerHook(for tool: ToolID) {
        if tool == .claude, HookSettings.status() == .notInstalled { requests.hookOffer = true }
        showSettings(pane: .integrations)
    }

    /// What the Welcome's install button asks for: the hook offer sheet where the hook is not installed, and the
    /// status line install once that sheet is answered — or at once when the hook is already there. Both run in
    /// the Settings window, which is the one installer (SettingsView.installHook, installStatusline), on Claude
    /// Code's own page, where the two rows they explain are.
    private func offerClaudeSetup() {
        welcome?.close()
        if case .installed = HookSettings.statuslineStatus() {} else { requests.statuslineOffer = true }
        if case .installed = HookSettings.status() {} else { requests.hookOffer = true }
        showSettings(pane: .agent(.claude))
    }

    // MARK: - Dashboard

    /// The usage dashboard, held open the way Settings is: the panel stays collapsed while it is up so the
    /// full-height panel never covers it. It reads only this account's store.
    func showDashboard() {
        if dashboard == nil {
            let controller = DashboardWindowController(store: store, prefs: prefs, actions: actions)
            dashboard = controller
            if let window = controller.window {
                dashboardObserver = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { [weak self] _ in
                    Task { @MainActor in
                        self?.hold(.dashboard, false)
                        Oracle.shared.emit("dashboard", ["action": "hidden"])
                        self?.reopenPendingPrompt()
                    }
                }
            }
        }
        hold(.dashboard, true)
        dashboard?.present(on: .pointerScreen, below: presenter?.hover.regions.compact, above: presenter?.window?.level,
                           aside: holds.contains(.update) || holds.contains(.alert))
        Oracle.shared.emit("dashboard", ["action": "shown"])
    }

    // MARK: - The usage card

    /// The usage card's studio (ShareCardWindow), held open the way the dashboard is. `cause` says where it was
    /// asked for; the app's own offer after an update is the one that puts a banner over the controls.
    func showShareCard(cause: ShareCardCause) {
        if shareCard == nil {
            let controller = ShareCardWindowController(store: store, prefs: prefs)
            shareCard = controller
            if let window = controller.window {
                shareCardObserver = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { [weak self] _ in
                    Task { @MainActor in
                        self?.hold(.shareCard, false)
                        Oracle.shared.emit("shareCard", ["action": "hidden"])
                        self?.reopenPendingPrompt()
                    }
                }
            }
        }
        // The card has opened for this version, and that is all the offer exists to achieve (ShareCardOffer.afterOpening):
        // a card opened by hand spends it and stops its loop, which would otherwise wait out this window and open
        // the card again, banner and all, half a minute after it closes. The offer's own opening has already spent it.
        let remaining = ShareCardOffer.afterOpening(pending: prefs.shareCardOfferPending, current: AppInfo.version)
        if remaining != prefs.shareCardOfferPending {
            prefs.shareCardOfferPending = remaining
            shareCardOffer?.cancel()
        }
        hold(.shareCard, true)
        shareCard?.present(on: .pointerScreen, below: presenter?.hover.regions.compact, above: presenter?.window?.level,
                           aside: holds.contains(.update) || holds.contains(.alert), cause: cause)
        Oracle.shared.emit("shareCard", ["action": "shown", "cause": cause.rawValue])
    }

    var isShareCardVisible: Bool {
        shareCard?.window?.isVisible ?? false
    }

    /// Remembers which version this launch is, and leaves the card's offer pending when it is the first launch of
    /// a new one on a Mac that ran an earlier one (ShareCardOffer.updated). A copy set up before 0.9.0 recorded no
    /// version, so having been through the Welcome or the hook offer stands in for one.
    private func noteLaunchedVersion() {
        let existing = prefs.welcomed || prefs.hookOfferShown
        if ShareCardOffer.updated(previous: prefs.lastLaunchedVersion, current: AppInfo.version, existingInstall: existing) {
            prefs.shareCardOfferPending = AppInfo.version
        }
        prefs.lastLaunchedVersion = AppInfo.version
    }

    /// The offer's own loop: a first look once the cost scan has had a moment, then every half minute while the
    /// rule says to wait (nothing scanned yet, figures hidden for a screen share, a full-screen app on the display,
    /// or one of the app's own windows up). It opens the card once and clears the pending version, or clears it
    /// without opening when the rule says the version gets no offer; a launch that quits mid-wait leaves the
    /// version pending, so the next launch asks again, and only once the card has opened is it done for good,
    /// whether this loop opened it or the reader did (showShareCard), which is the one thing that cancels it.
    /// The card it opens takes no keystrokes (ShareCardWindowController.present): nobody asked for it just then.
    private func scheduleShareCardOffer() {
        shareCardOffer?.cancel()
        guard prefs.shareCardOfferPending == AppInfo.version else { return }
        shareCardOffer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(20))
            while !Task.isCancelled, let self {
                switch self.shareCardOfferDecision() {
                case .show:
                    self.prefs.shareCardOfferPending = nil
                    self.showShareCard(cause: .offer)
                    return
                case .drop:
                    self.prefs.shareCardOfferPending = nil
                    return
                case .wait:
                    try? await Task.sleep(for: .seconds(30))
                }
            }
        }
    }

    private func shareCardOfferDecision() -> ShareCardOffer.Decision {
        ShareCardOffer.decide(pending: prefs.shareCardOfferPending, current: AppInfo.version, enabled: prefs.offerShareCardAfterUpdate,
                              showSpend: prefs.showSpend, costReady: store.cost != nil, activeDays: ShareCardOffer.activeDays(store.cost?.daily ?? []),
                              hidesFigures: store.hidesFigures, fullScreen: !(pointerPresenter?.fullScreenApps.isEmpty ?? true),
                              busy: holds.isHeld || holds.holdsOpen || welcome != nil || isShareCardVisible)
    }

    /// Sparkle has a window on screen, or its last one has gone. Its windows are ordinary ones: the panel would
    /// draw over them from screen-saver level, and the Settings window from the level above that, so both stand
    /// down for as long as the update session lasts.
    private func updateSession(_ shown: Bool) {
        hold(.update, shown)
        settings?.standAside(shown)
        dashboard?.standAside(shown)
        shareCard?.standAside(shown)
        Oracle.shared.emit("updateSession", ["action": shown ? "shown" : "hidden"])
    }

    /// Whether the entry Accessibility is refusing was recorded under a signature other than the one running, for
    /// the Repair button in Settings, which sees only that the entry is stale (`actions.accessibilityIsStale`).
    /// False when nothing is stale, which the button never is while it shows.
    private var accessibilityEntryWasReplaced: Bool {
        guard case .stale(_, let replaced) = autoSide.trust else { return false }
        return replaced
    }

    /// An Accessibility entry macOS keeps for Notchmeter that no longer applies to the copy running: Auto is
    /// refused, and the system's own prompt leads straight to a switch in Privacy & Security. Two stories end
    /// there, and the alert tells the one the code can stand behind (`MenuBarExtent.Trust.stale(replaced:)`). A
    /// replaced copy — a rebuild, a build swapped for a release — leaves the switch on for a copy that is gone, and
    /// nothing but clearing the entry fixes it. The same copy refused is either the entry stopping to apply on its
    /// own, with the switch still on (the 2026-09-19 recording), or the switch turned off by hand; the app cannot
    /// tell those apart, so that wording names turning the switch on as the first thing to try and clearing as the
    /// second. Until 0.5.0 every path here asserted a replaced copy with the switch on, which was true by
    /// construction while only a changed signature counted as stale, and false for the users 0.5.0 let through. The
    /// grant is only re-read at launch, so the offer is to clear it and restart — the same two commands as by hand,
    /// and the ordinary prompt on the way back up.
    func offerAccessibilityReset(replaced: Bool, simulated: Bool = false) {
        let alert = NSAlert()
        if replaced {
            alert.messageText = L("%@'s Accessibility permission belongs to an older copy", AppInfo.name)
            alert.informativeText = L("macOS ties the permission to the exact copy it was granted to, and this copy replaced that one. Privacy & Security › Accessibility still shows the switch on, but it no longer applies, and only clearing the entry brings it back. %@ can clear it and restart; you are asked to switch it on once more, and Auto keeps to the side it has until you do.", AppInfo.name)
        } else {
            alert.messageText = L("%@'s Accessibility permission has stopped applying", AppInfo.name)
            alert.informativeText = L("macOS is refusing the Accessibility permission it once granted this very copy. If the switch in Privacy & Security › Accessibility is off, turning it on is enough. If it is on and Auto still does not measure, the entry behind it has stopped applying and only clearing it brings it back: %@ can clear it and restart, you are asked to switch it on once more, and Auto keeps to the side it has until you do.", AppInfo.name)
        }
        alert.addButton(withTitle: L("Clear and Restart"))
        alert.addButton(withTitle: L("Open Accessibility Settings"))
        alert.addButton(withTitle: L("Not Now"))
        // Settings is raised above the panel (SettingsWindowController.present), so it would stand over this alert
        // exactly as the panel would: the Repair button in Settings is one of the two places this is offered from.
        hold(.alert, true)
        settings?.standAside(true)
        dashboard?.standAside(true)
        shareCard?.standAside(true)
        NSApp.activate()
        // The offer is made here, so it is remembered here (AutoSideWatcher.rememberAsked): a launch that reported
        // the stale entry but was quit before this line kept its turn. The rehearsal leaves the marker alone.
        if !simulated { autoSide.rememberAsked() }
        // Shown as a window, never run modally: `runModal` holds the main run loop in its own mode, and the hook
        // socket's lines are delivered on the main actor, so every event queued behind the alert for as long as it
        // stood — a permission request among them, sitting unanswerable in the notch (0.7.5).
        accessibilityAlertAnswer = { [weak self] response in
            self?.answerAccessibilityReset(response, replaced: replaced, simulated: simulated)
        }
        for (index, button) in alert.buttons.enumerated() {
            button.tag = NSApplication.ModalResponse.alertFirstButtonReturn.rawValue + index
            button.target = self
            button.action = #selector(accessibilityAlertButton(_:))
        }
        accessibilityAlert = alert
        alert.layout()
        alert.window.level = .floating
        alert.window.center()
        alert.window.makeKeyAndOrderFront(nil)
    }

    /// The stale-entry alert on screen, and what its answer does; both cleared as it closes.
    private var accessibilityAlert: NSAlert?
    private var accessibilityAlertAnswer: ((NSApplication.ModalResponse) -> Void)?

    @objc private func accessibilityAlertButton(_ sender: NSButton) {
        accessibilityAlert?.window.orderOut(nil)
        accessibilityAlert = nil
        let answer = accessibilityAlertAnswer
        accessibilityAlertAnswer = nil
        answer?(NSApplication.ModalResponse(rawValue: sender.tag))
    }

    private func answerAccessibilityReset(_ response: NSApplication.ModalResponse, replaced: Bool, simulated: Bool) {
        settings?.standAside(false)
        dashboard?.standAside(false)
        shareCard?.standAside(false)
        hold(.alert, false)
        Oracle.shared.emit("accessibility", ["action": "staleEntry", "answer": response.rawValue, "replaced": replaced, "simulated": simulated])
        if simulated {
            Probe.emit("stale-sim: answered \(response.rawValue); the entry itself is left alone")
            return
        }
        switch response {
        case .alertFirstButtonReturn:
            guard MenuBarExtent.resetTrust() else {
                MenuBarExtent.openSettings()
                return
            }
            autoSide.forgetTrust()
            relaunch()
        case .alertSecondButtonReturn:
            MenuBarExtent.openSettings()
        default:
            break
        }
    }

    /// Starts a second copy from the same bundle and stands down; the new one takes the single-instance lock as
    /// this one drops it.
    private func relaunch() {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        process.arguments = ["-n", Bundle.main.bundlePath]
        try? process.run()
        NSApp.terminate(nil)
    }

    /// Holds the panel closed for one of the app's own windows, or releases that hold. The presenters hear only
    /// about the change from held to free and back, never about which window asked: an update session that ends
    /// while Settings is still up must not open the panel over it. `.prompt` is the hold the other way (PanelHolds).
    private func hold(_ reason: PanelHolds.Reason, _ held: Bool) {
        guard holds.set(reason, held) else { return }
        if reason == .prompt {
            for presenter in presenters { presenter.holdOpen(holds.holdsOpen) }
        } else {
            for presenter in presenters { presenter.holdCompact(holds.isHeld, cause: holdCause) }
        }
    }

    /// A request arrived (UsageStore.promptRequested): the panel is held open on it and opened with the
    /// keyboard, so ⌘Y, ⌘N and ⌘1…⌘9 land on the card. A panel already open by the pointer takes the keyboard
    /// without reopening. While one of the app's own windows holds the panel closed nothing opens: the card is
    /// there when the window goes, and the store's own hold hands the request back in time either way.
    private func promptRequested(_ session: AgentSession, _ request: PendingRequest) {
        hold(.prompt, true)
        guard !holds.isHeld, let presenter = pointerPresenter, !presenter.hover.isOffScreen() else { return }
        if presenter.hover.state == .expanded {
            // A panel that was opened on one of Cursor's cards is the request's now: its card alone, held open, and
            // closed with the request, not with the card (cursorCardsChanged).
            if store.attentionNotice?.forCursorCard == true {
                store.attentionNotice = nil
                store.panelOpenedForPrompt = true
                cursorCardPresenter = nil
            }
            presenter.window?.makeKey()
        } else {
            // A request opens the panel on its card alone (UsageStore.panelOpenedForPrompt): an approval is a
            // moment's decision, not a reason to put the whole panel on screen.
            store.panelOpenedForPrompt = true
            presenter.expandNow(cause: .notification)
        }
    }

    /// The presenter a panel was opened on for one of Cursor's cards, so that one is closed after the card and not a
    /// panel opened by hand on another display.
    private var cursorCardPresenter: (any PanelPresenting)?

    /// A read of Cursor's window changed which chats have one of its own cards waiting (*Mirror Cursor's cards*;
    /// UsageStore.cursorCardsChanged). A card that begins a wait opens the panel on that chat's card alone, its
    /// buttons on it, as a request's card opens it; until 0.9.17 the card was only on the chat's row, so the notch
    /// had to be opened by hand to reach Run. Opened to stay, as a click opens it, since a command takes a moment
    /// to read and a glance is gone before it is; but without the keyboard (PanelCause.cursorCard), which a card
    /// nobody asked for must not take from the app being typed in. It closes when the chat's cards have gone,
    /// answered here or in Cursor, or the way any open panel closes, and is not opened again for the same card.
    ///
    /// Nothing opens over one of the app's own windows, over a full-screen app the notch is keeping out of, over a
    /// panel already open (the card is on its row there), or while a held request has the panel. A card that
    /// appears on a chat already waiting does not come this way: that is a call handed back with *Answer in
    /// Cursor*, and it is being answered there.
    private func cursorCardsChanged(started: [AgentSession], ended: [String]) {
        let showing = store.attentionNotice.flatMap { $0.forCursorCard ? $0.session.id : nil }
        if let session = started.last, !holds.isHeld, store.sessions.pending(now: Date()).isEmpty,
           let presenter = pointerPresenter, !presenter.hover.isOffScreen() {
            let notice = Self.cursorCardNotice(session)
            if presenter.hover.state == .expanded {
                // The panel this opened on a card that has just gone moves to the one that has just come: one
                // change, where a close and an open would race.
                if let showing, ended.contains(showing) {
                    store.attentionNotice = notice
                    return
                }
            } else if (presenter as? NotchController)?.canShowPeek ?? presenter.fullScreenApps.isEmpty {
                store.attentionNotice = notice
                cursorCardPresenter = presenter
                presenter.expandNow(cause: .cursorCard)
                return
            }
        }
        guard let showing, ended.contains(showing) else { return }
        // A request that arrived while the card was up took the panel in `promptRequested`; one still pending here
        // keeps it, on its own card.
        guard store.sessions.pending(now: Date()).isEmpty else {
            store.attentionNotice = nil
            store.panelOpenedForPrompt = true
            cursorCardPresenter = nil
            return
        }
        // Another chat whose card is still waiting keeps the panel, moved onto that chat's card: closing here left
        // the second chat's Run or question unreachable until the notch was clicked (2026-10-24, two chats at once).
        if store.attentionNotice?.forCursorCard == true, let next = waitingCursorCardSession(excluding: Set(ended)),
           presenters.contains(where: { $0.hover.state == .expanded }) {
            store.attentionNotice = Self.cursorCardNotice(next)
            return
        }
        if let presenter = cursorCardPresenter, presenter.hover.state == .expanded { presenter.hover.dismiss(cause: .cursorCard) }
        cursorCardPresenter = nil
        // A panel that stays open all the same (Always open, or one opened by hand on another display) goes back to
        // being the whole panel, not a card that has gone.
        if store.attentionNotice?.forCursorCard == true, presenters.contains(where: { $0.hover.state == .expanded }) {
            store.attentionNotice = nil
        }
    }

    /// The notice a panel opened on one of Cursor's cards is open on.
    private static func cursorCardNotice(_ session: AgentSession) -> AttentionNotice {
        var notice = AttentionNotice(session: session, event: .waiting(blocking: true))
        notice.forCursorCard = true
        return notice
    }

    /// The most recently heard chat, other than those in `excluding`, that still has one of Cursor's cards waiting.
    private func waitingCursorCardSession(excluding: Set<String>) -> AgentSession? {
        store.sessions.all.first { !excluding.contains($0.id) && !(store.cursorCards[$0.id] ?? []).isEmpty }
    }

    /// Something on the panel sent the user to another app (a plan opened in Cursor, a row's jump to its terminal,
    /// *Answer in Cursor*): the panel closes, because it stands over the middle of the screen and, under Open on
    /// click, nothing else closes it until a click somewhere else. A panel with a request on it stays, since
    /// closing it would leave the hook held with no card to answer it on, and Always open stays as it always does.
    /// The line under the panel's header that says where a dropped file went (FileDrop.Notice), for its duration
    /// and no longer: a later drop's line replaces it, and only the latest one's timer clears it.
    private func showDropNotice(_ notice: FileDrop.Notice) {
        store.dropNotice = notice
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(FileDrop.Notice.duration))
            guard let self, self.store.dropNotice?.at == notice.at else { return }
            self.store.dropNotice = nil
        }
    }

    private func handedOff() {
        guard store.sessions.pending(now: Date()).isEmpty else { return }
        dismissOpenPanels(cause: .handOff)
    }

    /// One of the app's own windows went while a request was showing: `promptRequested` declined to open over it,
    /// so the card is opened now, on the newest request, the way it would have been had the window not been up.
    /// Nothing happens while another window still holds the panel, or when no request is left.
    private func reopenPendingPrompt() {
        guard !holds.isHeld, let pending = store.sessions.pending(now: Date()).first else { return }
        promptRequested(pending.session, pending.request)
    }

    /// A request ended (answered, passed, overtaken or timed out): the open-hold goes once none is left, and the
    /// hover machine takes the panel back from there.
    private func promptEnded(_ requestID: String) {
        guard store.sessions.pending(now: Date()).isEmpty else { return }
        hold(.prompt, false)
        // A panel that was opened for the request closes with it; one the pointer had opened stays.
        guard store.panelOpenedForPrompt else { return }
        // Unless another chat has one of Cursor's cards waiting: a card that came while the request held the panel
        // did not open it (cursorCardsChanged), so the panel moves onto that card instead of closing over it. The
        // panel that is open, not the one under the pointer: with a display apiece, the pointer may have left.
        if let next = waitingCursorCardSession(excluding: []), let presenter = presenters.first(where: { $0.hover.state == .expanded }) {
            store.attentionNotice = Self.cursorCardNotice(next)
            store.panelOpenedForPrompt = false
            cursorCardPresenter = presenter
            return
        }
        // Asked to close before the flag goes, so a panel takes what it was open on with it (PanelLeaving): with the
        // flag cleared first, the panel was every part at once for the frames its close takes (0.9.17). The flag
        // still goes here, for a panel that stays open all the same (Always open).
        dismissOpenPanels(cause: .notification)
        store.panelOpenedForPrompt = false
    }

    /// Closes every panel that is open. The notch's goes first: it keeps what it was open on as it begins to close
    /// (NotchController.leave), and an edge layout's collapse clears the store in that same turn, which asked for
    /// first left the notch nothing to keep (All displays, with a panel open on each).
    private func dismissOpenPanels(cause: PanelCause) {
        let open = presenters.filter { $0.hover.state == .expanded }
        for presenter in open.filter({ $0 is NotchController }) + open.filter({ !($0 is NotchController) }) {
            presenter.hover.dismiss(cause: cause)
        }
    }

    /// Escape on a panel with requests on it: every one goes back to its terminal (`Decision.pass`).
    private func passPrompts() {
        for pending in store.sessions.pending(now: Date()) { store.decide(pending.request.id, .pass) }
    }

    /// The oracle's name for what holds the panel: the dashboard or the usage card when it alone does, else
    /// Settings, which also stands for the update session and an alert as it always has.
    private var holdCause: PanelCause {
        guard !holds.contains(.settings) else { return .settings }
        if holds.contains(.dashboard) { return .dashboard }
        if holds.contains(.shareCard) { return .shareCard }
        return .settings
    }

    var isDashboardVisible: Bool {
        dashboard?.window?.isVisible ?? false
    }

    var isSettingsVisible: Bool {
        settings?.window?.isVisible ?? false
    }

    private func settingsFields(action: String) -> [String: Any] {
        var fields: [String: Any] = ["action": action, "panelState": presenter?.hover.state.rawValue as Any,
                                     "frontmostBundleId": NSWorkspace.shared.frontmostApplication?.bundleIdentifier as Any]
        if let settings, let window = settings.window {
            fields["frame"] = window.frame
            fields["level"] = window.level.rawValue
            fields["nonActivating"] = settings.isNonActivating
        }
        return fields
    }

    /// Preferences that the delegate applies: reduce animations mirrors into the display settings.
    private func observeSettings() {
        withObservationTracking {
            AccessibilityDisplay.shared.reduceAnimations = prefs.reduceAnimations
            _ = (prefs.keepAwake, prefs.keepAwakeOnBattery)
        } onChange: { [weak self] in
            Task { @MainActor in
                self?.store.applyAwake()
                self?.observeSettings()
            }
        }
    }

    /// "Keeping awake · 2 sessions", or the repair note, whichever is current.
    private func refreshFooterNote() {
        if store.keepingAwake {
            store.setFooterNote(AwakeRule.footer(working: store.sessions.hookWorking.count))
        } else if store.footerNote?.hasPrefix(L("Keeping awake")) == true {
            store.setFooterNote(nil)
        }
    }

    // MARK: - Layout

    /// Re-applies the visibility preference, or swaps every presenter when the edge or the display changed.
    func applyLayout() {
        applyPointerFollowing()
        guard presenters.map(\.screen) == chosenScreens(), presenters.allSatisfy({ $0.edge == prefs.edge || ($0.edge == .top && prefs.edge == .top) }),
              presenters.first.map({ ($0 is NotchController) == (prefs.edge == .top && $0.screen.safeAreaInsets.top > 0) }) ?? false
        else {
            rebuildPresenters()
            return
        }
        for presenter in presenters { presenter.show() }
    }

    private func chosenScreens() -> [NSScreen] {
        NSScreen.panelScreens(for: prefs.display, switches: prefs.displaySwitches)
    }

    /// Hides the old presenters, then builds for the newest generation only; a rebuild asked for meanwhile
    /// supersedes this one, and its own build runs when the hides are done.
    private func rebuildPresenters() {
        rebuildGeneration += 1
        let generation = rebuildGeneration
        let old = presenters
        presenters = []
        Task {
            for presenter in old { await presenter.hide() }
            guard generation == self.rebuildGeneration else { return }
            self.buildPresenters()
        }
    }

    /// One presenter per chosen screen: the notch layout on a screen with a notch, a pill under the menu bar on one
    /// without (the top layout's floating stand-in would draw nothing while closed).
    private func buildPresenters() {
        let screens = chosenScreens()
        screenKey = Self.screenKey(screens)
        presenters = screens.map { screen in
            let built: any PanelPresenting = prefs.edge == .top && screen.safeAreaInsets.top > 0
                ? NotchController(screen: screen, store: store, prefs: prefs, actions: actions)
                : EdgePanelController(edge: prefs.edge, screen: screen, store: store, prefs: prefs, actions: actions)
            return built
        }
        for presenter in presenters {
            if holds.isHeld {
                presenter.holdCompact(true, cause: holdCause)
            } else {
                presenter.show()
            }
            if holds.holdsOpen { presenter.holdOpen(true) }
        }
        Oracle.shared.emit("presenters", ["screens": presenters.map(\.screen.localizedName), "generation": rebuildGeneration])
    }

    static func screenKey(_ screens: [NSScreen]) -> String {
        screens.map { "\($0.identityKey)|\($0.frame)|\($0.safeAreaInsets.top > 0)" }.joined(separator: ";")
    }

    /// A display was plugged in or out, the lid opened or closed, or mirroring changed: macOS posts several
    /// notifications for one event, so they are coalesced over 150 ms, then the screens are re-derived and the
    /// presenters rebuilt when the set, a frame or a notch changed.
    private func screensChanged() {
        Oracle.shared.emit("screens", ["screens": NSScreen.descriptions])
        screenDebounce?.cancel()
        screenDebounce = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.screenDebounceInterval))
            guard !Task.isCancelled, let self else { return }
            self.applyScreenChange()
        }
    }

    private func applyScreenChange() {
        let key = Self.screenKey(chosenScreens())
        if key != screenKey {
            rebuildPresenters()
            applyMenuBarItem()
        } else {
            for presenter in presenters { presenter.remeasure() }
        }
    }

    /// "Display with the pointer": a global mouse monitor notices the pointer crossing to another display and,
    /// once it has stayed there half a second, rebuilds onto that display.
    private func applyPointerFollowing() {
        if prefs.display == .pointer, pointerMonitor == nil {
            pointerMonitor = NSEvent.addGlobalMonitorForEvents(matching: .mouseMoved) { [weak self] _ in
                MainActor.assumeIsolated { self?.pointerMoved() }
            }
        } else if prefs.display != .pointer, let monitor = pointerMonitor {
            NSEvent.removeMonitor(monitor)
            pointerMonitor = nil
            pointerSettle?.cancel()
            pointerSettle = nil
        }
    }

    private func pointerMoved() {
        guard prefs.display == .pointer, let current = presenter?.screen else { return }
        let target = NSScreen.pointerScreen
        guard target != current else {
            pointerSettle?.cancel()
            pointerSettle = nil
            return
        }
        guard pointerSettle == nil else { return }
        pointerSettle = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.pointerSettleInterval))
            guard !Task.isCancelled, let self else { return }
            self.pointerSettle = nil
            if NSScreen.pointerScreen != self.presenter?.screen {
                Oracle.shared.emit("screens", ["pointerMovedTo": NSScreen.pointerScreen.localizedName])
                self.rebuildPresenters()
            }
        }
    }

    private func applyMenuBarItem() {
        let shown = prefs.showMenuBarItem ?? MenuBarPolicy.defaultShown(edge: prefs.edge)
        let had = menuBarItem != nil
        if shown, menuBarItem == nil {
            menuBarItem = MenuBarItem(store: store, prefs: prefs, actions: actions)
        } else if !shown, let item = menuBarItem {
            item.remove()
            menuBarItem = nil
        }
        menuBarItem?.update(captured: store.hidesFigures)
        // Adding or removing the icon moves the right-hand end Auto measures against by about its own width.
        guard had != (menuBarItem != nil) else { return }
        autoSide.statusItemsChanged(showingOwnIcon: menuBarItem != nil)
    }

    private func applyPrivacy() {
        if prefs.hideFromScreenShare {
            capture.start()
            observeCapture()
        } else {
            capture.stop()
            store.setScreenCaptured(false)
        }
    }

    private func observeCapture() {
        withObservationTracking {
            store.setScreenCaptured(capture.captured)
            menuBarItem?.update(captured: store.hidesFigures)
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self, self.prefs.hideFromScreenShare else { return }
                self.observeCapture()
            }
        }
    }

    private func applyLocalAPI() {
        if prefs.localAPIEnabled {
            if localAPI == nil {
                localAPI = LocalAPI(allowedOrigins: { [weak self] in self?.prefs.localAPIOrigins ?? [] },
                                    hook: { [weak self] message in self?.store.hookReceived(message) },
                                    report: { [weak self] in self?.store.report() ?? UsageReport(tools: [:], cost: nil, advice: []) })
            }
            localAPI?.start()
        } else {
            localAPI?.stop()
            localAPI = nil
        }
    }

    private func registerHotkeys() {
        for id in hotkeyIDs { HotkeyCenter.shared.unregister(id) }
        hotkeyIDs = []
        if let hotkey = prefs.togglePanelHotkey, let id = HotkeyCenter.shared.register(hotkey, action: { [weak self] in self?.pointerPresenter?.toggle(cause: .hotkey) }) {
            hotkeyIDs.append(id)
        }
        if let hotkey = prefs.openSettingsHotkey, let id = HotkeyCenter.shared.register(hotkey, action: { [weak self] in self?.showSettings() }) {
            hotkeyIDs.append(id)
        }
        if let hotkey = prefs.showOverFullScreenHotkey,
           let id = HotkeyCenter.shared.register(hotkey, action: { [weak self] in self?.toggleShowOverFullScreen() }) {
            hotkeyIDs.append(id)
        }
    }

    /// The shortcut: the readouts over the full-screen app on screen, or out of its way, for this app alone.
    /// It is the answer for a browser, where the app's name cannot say whether this is a meeting or a film.
    func toggleShowOverFullScreen() {
        let covering = pointerPresenter?.fullScreenApps ?? []
        // With nothing full-screen there is no app for it to be about, and a value written now would answer for
        // whatever goes full-screen next, which nobody asked it to.
        guard !covering.isEmpty else { return }
        prefs.showOverFullScreenNow = Preferences.FullScreenOverride(show: !prefs.showsOverFullScreen(covering), apps: covering)
        applyLayout()
    }

    /// A notification's click opens the panel the way a glance does, rather than for good. Nothing that follows
    /// the click is bound to close it again: the panel is open because of something that happened elsewhere, the
    /// pointer is wherever the notification was, and in the click-to-open modes only a click outside the panel
    /// collapses it — so a click that lands in the column the panel occupies, which is the middle of the screen,
    /// leaves it standing there. A glance closes on its own clock and needs no event at all; the pointer coming
    /// into the panel still cancels it, so reading the thing you were told about keeps it open.
    private func openFromNotification(_ tool: ToolID?) {
        if tool == nil {
            showSettings()
        } else if !isSettingsVisible, !isDashboardVisible, !isShareCardVisible {
            pointerPresenter?.glance(for: HoverIntent.notificationGlance)
        }
    }

    /// The whole panel, rebuilt for the pasteboard at its natural height. The rebuild carries the density through
    /// NotchExpandedView's own environment, and its Cost card reads the range from the store
    /// (`UsageStore.spendRange`), so the copy shows the range on screen; until 0.6.0 the card kept its range as
    /// `@State` and this fresh panel pasted Today's figure under a 90d reading.
    private func copyPanelImage() {
        let edgeCard = presenter is EdgePanelController
        CardImage.copy(NotchExpandedView(store: store, prefs: prefs, actions: actions, maxHeight: 10_000, edgeCard: edgeCard),
                       width: prefs.panelWidth.points + 24, look: PanelLook.current(prefs, edgeCard: edgeCard), wholePanel: true)
    }

    private func installCommandLineTool() {
        do {
            let link = try CommandLineTool.install(executable: HookSettings.executablePath)
            let onPath = CommandLineTool.isOnPath(link.deletingLastPathComponent())
            requests.commandLineToolMessage = onPath
                ? L("Installed at %@.", link.path.replacingOccurrences(of: Paths.home.path, with: "~"))
                : L("Installed at %1$@. Add %2$@ to your PATH to use it as `notchmeter`.", link.path.replacingOccurrences(of: Paths.home.path, with: "~"),
                    link.deletingLastPathComponent().path.replacingOccurrences(of: Paths.home.path, with: "~"))
            log.notice("command line tool linked at \(link.path, privacy: .public)")
        } catch {
            requests.commandLineToolMessage = L("Could not install the command line tool: %@", error.localizedDescription)
        }
    }

    /// "Copy diagnostics": everything Diagnostics gathers, from this delegate's state.
    private func diagnostics() -> String {
        Diagnostics.report(diagnosticFacts(), log: Diagnostics.recentLog())
    }

    /// The same report for Send Feedback, with the unified log read on a background thread: the log store can take
    /// a moment to open, and the sheet should be up and typeable meanwhile rather than wait for it.
    private func diagnosticsOffMain() async -> String {
        let facts = diagnosticFacts()
        let lines = await Task.detached(priority: .userInitiated) { Diagnostics.recentLog() }.value
        return Diagnostics.report(facts, log: lines)
    }

    /// The Options menu's Send Feedback…: the sheet is raised first, so the window is built (or brought forward)
    /// with it already up over whichever pane it is on.
    private func showFeedback() {
        requests.feedback = true
        showSettings()
    }

    private func diagnosticFacts() -> Diagnostics.Facts {
        var facts = Diagnostics.Facts()
        facts.edge = prefs.edge.rawValue
        facts.display = prefs.display.rawValue
        facts.visibility = prefs.visibility.rawValue
        facts.screens = NSScreen.descriptions.map { "\($0["name"] ?? "") frame=\($0["frame"] ?? "") notch=\($0["notch"] ?? "") main=\($0["isMain"] ?? "")" }
        facts.tools = ToolID.allCases.map { ($0.displayName, Probe.describe(store.status($0)).replacingOccurrences(of: "\n", with: " ")) }
            // By tag: the name and the folder of a login are the user's own words.
            + store.meteredAccounts.map { ("\($0.tool.displayName) account \($0.id)", Probe.describe(store.status(of: $0)).replacingOccurrences(of: "\n", with: " ")) }
        facts.hook = HookVendor.allCases.map { "\($0.rawValue): \(HookSettings.status(vendor: $0).text)" }.joined(separator: "; ")
        facts.statusline = HookSettings.statuslineStatus().text
        let cursorHook = HookSettings.status(vendor: .cursor)
        var cursor = CursorCapabilities.Inputs()
        cursor.version = CursorCapabilities.installedVersion()
        if case .notInstalled = cursorHook {} else { cursor.hookInstalled = true }
        if case .installed = cursorHook { cursor.hookCurrent = true }
        cursor.readsSessions = prefs.readsSessions(of: .cursor)
        cursor.answersFromNotch = prefs.answersFromNotch(.cursor)
        cursor.requireApproval = prefs.cursorRequireApproval
        cursor.mirrorCards = prefs.cursorControl
        cursor.trusted = AXIsProcessTrusted()
        cursor.running = CursorCapabilities.running
        facts.cursor = CursorCapabilities.line(cursor)
        facts.localAPI = localAPI?.isRunning == true
        facts.debugLogging = prefs.debugLogging
        return facts
    }

    // MARK: - Oracle

    /// The Sessions card as it would draw now: whether it is on the panel, and its rows in order with their group,
    /// status, source and counts (SessionsCard.oracleRows), so grouping, the gauge and the chips can be checked
    /// without a screenshot. An empty `rows` with `shown` true is the card's empty state. `upgrade` names the
    /// assistant the card's upgrade line offers the hook for, or is null when the line is not drawn.
    private func sessionsCardFields() -> [String: Any] {
        let all = store.sessions.all
        let rows = SessionsCard.rows(all, hideTitles: true, jump: prefs.jumpToTerminal, now: Date(), cap: prefs.sessionRows, lead: prefs.sessionRowLead)
        return ["shown": prefs.sessionsCard && (store.sessions.count > 0 || store.hooksInstalled),
                "rows": SessionsCard.oracleRows(SessionsCard.groups(rows.rows, sessions: all)), "more": rows.more,
                "upgrade": SessionsCard.upgradeTool(rows.rows, installed: store.hookInstalledTools)?.rawValue as Any]
    }

    /// Each assistant's page switches as they take effect, the app-wide switches included: whether its sessions are
    /// read, whether its requests are answered in the notch, and whether its limit and session notices go out.
    /// What a tester checks after flipping one, without opening Settings to look.
    private func agentFields() -> [String: Any] {
        ToolID.allCases.reduce(into: [String: Any]()) { fields, tool in
            let sessionNotices = (prefs.notifyWaiting || prefs.notifyFinished) && prefs.readsSessions(of: tool) && prefs.notifiesSessions(of: tool)
            fields[tool.rawValue] = ["sessions": prefs.readsSessions(of: tool),
                                     "answers": tool.hasAnswerableHook && prefs.answersFromNotch(tool),
                                     "limitNotices": prefs.notificationsEnabled && prefs.notifiesLimits(of: tool),
                                     "sessionNotices": sessionNotices]
        }
    }

    /// Everything a tester could otherwise only see, in one line, on the distributed notification
    /// com.amirhackett.notchmeter.oracle.snapshot.
    private func emitSnapshot() {
        var fields: [String: Any] = [
            "edge": prefs.edge.rawValue, "visibility": prefs.visibility.rawValue, "compactStyle": prefs.compactStyle.rawValue,
            "usageDisplay": prefs.usageDisplay.rawValue, "spendFigure": prefs.spendFigure.rawValue, "toolOrder": prefs.toolOrder.map(\.rawValue),
            "enabledTools": prefs.enabledTools.map(\.rawValue).sorted(), "showSpend": prefs.showSpend, "display": prefs.display.rawValue,
            "visibleTools": store.visibleTools.map(\.rawValue), "presence": String(describing: store.presence),
            "costCard": ["carried": store.costSelection.providers.map(\.tool.rawValue),
                         "leads": store.costSelection.providers.first?.tool.rawValue as Any,
                         "gaps": store.costGaps.map { ["tool": $0.tool.rawValue, "reason": $0.text] },
                         "range": String(describing: store.spendRange.costRange),
                         "prices": store.costSelection.priceSources(store.spendRange.costRange).map(\.key).sorted()],
            "pricing": pricingCatalog.status.oracleFields.merging(["enabled": prefs.pricingCatalog]) { _, new in new },
            "currency": prefs.currencyConversion.oracleFields,
            "awaitingInput": store.awaitingInput.map(\.rawValue).sorted(), "sessions": store.sessions.count,
            "sessionsCard": sessionsCardFields(),
            "signals": ToolID.allCases.compactMap { tool in store.signal(tool).map { "\(tool.rawValue):\(String(describing: $0))" } },
            "readings": ToolID.allCases.map { Oracle.fields($0, store.status($0)) },
            "accounts": store.accounts.map { Oracle.fields($0.tool, store.status(of: $0)).merging(["account": $0.id, "metered": store.isMetered($0)]) { _, new in new } },
            "advice": store.advice.map(\.text),
            "settingsVisible": isSettingsVisible,
            "dashboardVisible": isDashboardVisible,
            "shareCardVisible": isShareCardVisible,
            "ringWindows": ToolID.allCases.reduce(into: [String: [String]]()) { rings, tool in
                if let reading = store.ringReading(tool) { rings[tool.rawValue] = prefs.ringWindows(of: reading).map(\.id) }
            },
            "figureWindows": ToolID.allCases.reduce(into: [String: [String]]()) { figures, tool in
                if let reading = store.ringReading(tool) {
                    figures[tool.rawValue] = prefs.figureWindows(of: reading, ringsDrawn: prefs.compactStyle.showsRings).map(\.id)
                }
            },
            "closedNotch": ["phase": store.closedNotchPhase.rawValue, "shows": store.closedNotchShows.rawValue],
            "screens": NSScreen.descriptions,
            "captured": store.screenCaptured,
            "presenters": presenters.map(\.screen.localizedName),
            "keepingAwake": store.keepingAwake,
            "agents": agentFields(),
            "sounds": prefs.soundFields,
            "panelTheme": prefs.panelTheme.rawValue, "panelMaterial": prefs.panelMaterial?.rawValue as Any,
            "panelAccent": prefs.panelAccent.rawValue, "usageStyle": prefs.usageStyle.rawValue, "hourClock": prefs.hourClock,
            // What the panel is actually drawn in: the choices after the layout's default material and the
            // accessibility settings that force a solid panel (PanelLook.resolve).
            "look": PanelLook.current(prefs, edgeCard: presenter is EdgePanelController).oracleFields,
        ]
        if let presenter {
            fields["panelState"] = presenter.hover.state.rawValue
            fields["panelVisible"] = presenter.isVisible
            fields["regions"] = ["compact": presenter.hover.regions.compact, "expanded": presenter.hover.regions.expanded]
            fields["panelScreen"] = presenter.screen.localizedName
            fields["panelScroll"] = presenter.scrollPosition?.fields as Any
        }
        if let window = settings?.window, window.isVisible {
            fields["settingsFrame"] = window.frame
        }
        Oracle.shared.emit("snapshot", fields)
    }

    // MARK: - Smoke

    /// `--smoke`: run for a few seconds, report what is on screen and what each provider returned, then exit.
    /// `--hover-sim` adds a scripted pointer path through the live hover machine and fails the run if it loops;
    /// `--hover-log` prints each decision the real mouse produces meanwhile; `--edge`, `--compact-style`,
    /// `--visibility`, `--display` and `--details on|off` pick the layout for the run and are restored on exit; `--idle-sim` runs the
    /// Hide when idle clock 31 minutes ahead; `--glance-sim` opens a glance and checks it settles. Two simulated
    /// screen changes are fired back to back on every run and the presenter count checked after; the Options menu
    /// is built and walked without a pointer. The copy line names the language the panel is in and shows five of
    /// its strings, so `--lang zh-Hans` can be seen to take.
    private func smokeTest() async {
        let started = Date()
        if CommandLine.arguments.contains("--hover-log") {
            presenter?.hover.log = { line in Probe.emit("hover \(String(format: "%6.3f", Date().timeIntervalSince(started))) \(line)") }
        }
        try? await Task.sleep(for: .seconds(8))
        var hoverPassed = true
        if CommandLine.arguments.contains("--hover-sim"), let presenter {
            hoverPassed = await HoverSimulation(hover: presenter.hover).run()
        }
        while store.cost == nil, Date().timeIntervalSince(started) < 90 {
            try? await Task.sleep(for: .seconds(2))
        }
        Probe.emit("smoke ran \(Int(Date().timeIntervalSince(started)))s")
        Probe.emit(Translocation.describe(bundlePath: Bundle.main.bundlePath))
        for screen in NSScreen.descriptions {
            Probe.emit("screen \(screen["name"] ?? "") [\(screen["key"] ?? "")]: frame=\(screen["frame"] ?? "") visible=\(screen["visibleFrame"] ?? "") notch=\(screen["notch"] ?? "") main=\(screen["isMain"] ?? "") primary=\(screen["isPrimary"] ?? "") keyWindow=\(screen["hasKeyWindow"] ?? "")")
        }
        Probe.emit("chrome: menu bar auto-hides=\(SystemChrome.menuBarAutoHides) dock auto-hides=\(SystemChrome.dockAutoHides) dock side=\(SystemChrome.dockOrientation) stage manager=\(SystemChrome.stageManagerEnabled) strip auto-hides=\(SystemChrome.stageManagerStripAutoHides); low power mode=\(PowerSource.lowPowerMode()); accessibility \(AccessibilityDisplay.shared.description)")
        Probe.emit("display: \(prefs.display.rawValue) → \(presenters.map { "\($0.screen.localizedName) (\(type(of: $0)))" }.joined(separator: ", ")); pointer on \(NSScreen.pointerScreen.localizedName); chosen for the pointer: \(pointerPresenter?.screen.localizedName ?? "none")")
        let frame = presenter?.window.map { "\($0.frame)" } ?? "none"
        Probe.emit("panel (\(prefs.edge.rawValue)): visible=\(presenter?.isVisible ?? false) frame=\(frame)")
        if let window = presenter?.window {
            Probe.emit("window: level=\(window.level.rawValue) fullScreenAuxiliary=\(window.collectionBehavior.contains(.fullScreenAuxiliary)) onActiveSpace=\(window.isOnActiveSpace) (show over full-screen apps=\(prefs.showOverFullScreenApps) exceptions=\(prefs.fullScreenExceptions.sorted().joined(separator: ",")) now=\(prefs.showOverFullScreenNow.map { "\($0.show ? "show" : "hide") over \($0.apps.joined(separator: "+"))" } ?? "-"))")
        }
        if let regions = presenter?.hover.regions {
            Probe.emit("hover regions: compact=\(regions.compact) expanded=\(regions.expanded)")
        }
        Probe.emit("hover: mode=\(String(describing: presenter?.hover.mode)) delay=\(prefs.hoverDelay)s gestures=\(presenter?.hover.gestures ?? false)")
        var sizingPassed = false
        if let presenter { sizingPassed = await reportSizing(presenter) }
        reportCompactStyles()
        reportRings()
        reportIdle()
        let glancePassed = await reportGlance()
        let keyPassed = await reportClickKey()
        let menuPassed = reportMenu()
        let rebuildPassed = await reportRebuild()
        for tool in ToolID.allCases {
            Probe.emit("\(tool.displayName): \(Probe.describe(store.status(tool)))")
        }
        Probe.emit("tool order: \(prefs.toolOrder.map(\.rawValue).joined(separator: ", ")); visible: \(store.visibleTools.map(\.rawValue).joined(separator: ", "))")
        Probe.emit("polling: \(store.scheduleDescription())")
        Probe.emit("presence: \(store.presence); sessions: \(store.sessions.count) (\(store.sessions.agentCount) agents, \(store.sessions.all.filter(\.isDetected).count) detected without the hook; scan \(prefs.detectSessions ? store.detectionInterval().map { "every \(Int($0)) s" } ?? "paused" : "off")); reduce motion: \(AccessibilityDisplay.shared.motionReduced); keep awake: \(prefs.keepAwake) holding=\(store.keepingAwake)")
        let signals = ToolID.allCases.compactMap { tool in store.signal(tool).map { "\(tool.rawValue) \($0)" } }
        Probe.emit("signals: \(signals.isEmpty ? "none" : signals.joined(separator: ", ")); ring colouring: \(prefs.signalRings ? "on" : "off"); finished held \(Int(ToolSignal.heldFor))s over \(Int(ToolSignal.finishedAfter))s")
        if let cost = store.cost {
            Probe.emit(Probe.describe(cost))
        } else {
            Probe.emit("cost: still scanning")
        }
        Probe.emit(store.promptCacheToday.map(Probe.describe) ?? "prompt cache: no status line with prompt_cache yet")
        Probe.emit("drain boundaries: " + (store.drainBoundaries.isEmpty ? "none" : store.drainBoundaries.map { "\($0.tool.rawValue)/\($0.window) \(Oracle.timestamp($0.t))" }.joined(separator: ", ")))
        let costCardPassed = reportCostCard()
        let scrollPassed = await reportScroll()
        Probe.emit(Probe.describe(store.advice))
        Probe.emit("notifications: \(prefs.notificationsEnabled ? "on" : "off") in settings, \(notifier.isAvailable ? "available" : "no-op in this run"); session attention: \(prefs.sessionAttention.rawValue); keychain prompts: \(prefs.keychainPrompts.rawValue)")
        Probe.emit("updater: \(updaterGate.summary); never started under --smoke")
        Probe.emit("menu bar item: \(menuBarItem == nil ? "off" : "on") style=\(prefs.menuBarStyle.rawValue); local API: \(localAPI?.isRunning == true ? "on" : "off"); privacy probe: \(ScreenCapture.probeName) captured=\(ScreenCapture.isCaptured()); proxy: \(prefs.proxyURL.isEmpty ? "system" : prefs.proxyURL)")
        Probe.emit("hooks: " + HookVendor.allCases.map { "\($0.rawValue): \(HookSettings.status(vendor: $0).text)" }.joined(separator: "; ") + "; status line: \(HookSettings.statuslineStatus().text); auto-repair: \(prefs.autoRepairHooks) (never under --smoke); command line tool: \(CommandLineTool.installedLink().map { "\($0.link.path) → \($0.destination)" } ?? "not installed"); transport: \(HookSocket.describe())")
        Probe.emit("prompts: pending=\(store.sessions.pending(now: Date()).count); answer from the notch=\(prefs.answerFromNotch ? "on" : "off") hold=\(prefs.promptHoldSeconds)s; sessions card=\(prefs.sessionsCard ? "on" : "off") titles=\(prefs.sessionTitles ? "on" : "off"); jump=\(prefs.jumpToTerminal ? "on" : "off") automation: "
                   + TerminalJump.scriptedApps.map { "\($0.name)=\(TerminalJump.automationStatus(bundleID: $0.bundleID).word)" }.joined(separator: " "))
        // Each assistant's page, a word per switch: sessions read, answers in the notch ("-" where its hook has
        // nothing to answer), limit notices, session notices; the page's own say, before the app-wide switches.
        Probe.emit("assistant pages: " + ToolID.allCases.map { tool in
            let answers = tool.hasAnswerableHook ? (prefs.notchAnswersOff.contains(tool) ? "off" : "on") : "-"
            return "\(tool.rawValue) sessions=\(prefs.readsSessions(of: tool) ? "on" : "off") answers=\(answers) "
                + "limits=\(prefs.notifiesLimits(of: tool) ? "on" : "off") session-notices=\(prefs.notifiesSessions(of: tool) ? "on" : "off")"
        }.joined(separator: "; "))
        Probe.emit(store.coworkSummary)
        Probe.emit("main menu: \(MainMenu.describe())")
        Probe.emit("readouts: \(autoSide.description)")
        Probe.emit("full screen: \(FullScreen.describe(on: .panelScreen))")
        // The look the panel is drawn in (Settings › Appearance › Theme) after the layout's default material and
        // the accessibility settings, and its weakest pairing by the contrast rules (PanelLook.audit).
        let look = PanelLook.current(prefs, edgeCard: presenter is EdgePanelController)
        let findings = look.audit()
        Probe.emit("theme: \(look.summary) (material \(prefs.panelMaterial?.rawValue ?? "unchosen")); weakest text "
                   + String(format: "%.2f:1, weakest mark %.2f:1; ", look.weakest.text, look.weakest.mark)
                   + (findings.isEmpty ? "every pairing passes" : "SHORT: \(findings.map(\.description).joined(separator: "; "))"))
        Probe.emit("copy (\(Localization.current)): \(L("Session")) · \(L("Weekly")) · \(L("%@ Settings", AppInfo.name)) · "
                   + "\(L("Resets in %@", ResetText.duration(4 * 3600 + 17 * 60))) · \(L("Open at login"))")
        let settingsPassed = await smokeSettings()
        if Oracle.shared.isActive {
            DistributedNotificationCenter.default().postNotificationName(Oracle.snapshotNotification, object: nil, userInfo: nil, deliverImmediately: true)
            try? await Task.sleep(for: .seconds(1))
            Probe.emit("oracle: \(Oracle.shared.count) lines written")
        }
        if let smokeRestoreEdge { prefs.edge = smokeRestoreEdge }
        if let smokeRestoreStyle { prefs.compactStyle = smokeRestoreStyle }
        if let smokeRestoreVisibility { prefs.visibility = smokeRestoreVisibility }
        if let smokeRestoreDisplay { prefs.display = smokeRestoreDisplay }
        if let smokeRestoreDetails { prefs.showDetails = smokeRestoreDetails }
        let checks: [(String, Bool)] = [("panel visible", presenter?.isVisible == true), ("hover", hoverPassed),
                                        ("sizing", sizingPassed), ("settings", settingsPassed), ("glance", glancePassed),
                                        ("click-to-key", keyPassed), ("menu", menuPassed), ("rebuild", rebuildPassed),
                                        ("cost card", costCardPassed), ("panel scroll", scrollPassed)]
        let failed = checks.filter { !$0.1 }.map(\.0)
        Probe.emit("self check: \(checks.count - failed.count)/\(checks.count) passed"
                   + (failed.isEmpty ? "" : "; failed: \(failed.joined(separator: ", "))"))
        exit(failed.isEmpty ? 0 : 1)
    }

    /// The open panel must fit where it is drawn: inside DynamicNotchKit's fixed window for the top layout, inside
    /// the screen's usable height for the edge layouts, which size their window to the content. Content taller than
    /// the cap scrolls instead of being clipped, so the natural height is printed but only the drawn one is a
    /// verdict. Both windows can now be transparent where nothing is drawn — the top one always was, and a side
    /// notch with the panel open beside it leaves the desktop showing between them — so a hit test at a sampled
    /// point confirms that a click landing where nothing is drawn still reaches whatever is under it.
    private func reportSizing(_ presenter: any PanelPresenting) async -> Bool {
        let screen = presenter.screen
        let content = presenter.expandedContentSize
        let natural = presenter.expandedIntrinsicContentSize
        let cap = NotchExpandedView.maxHeight(on: screen)
        let notchLayout = presenter is NotchController
        let room = notchLayout ? (presenter.window?.frame.height ?? 0) : screen.visibleFrame.height
        let roomName = notchLayout ? "window height" : "usable screen height"
        let fit = NotchExpandedView.Fit.of(drawn: content.height, natural: natural.height, room: room, cap: cap)
        var passed = fit.holds
        Probe.emit("panel sizing: \(roomName)=\(room) drawn content height=\(content.height) natural height=\(natural.height) width=\(content.width) "
                   + "(density=\(prefs.density.rawValue), panel width=\(prefs.panelWidth.rawValue)) max content height=\(cap) → \(fit == .clipped ? "CLIPPED" : fit.rawValue)")
        if notchLayout, let window = presenter.window {
            // The top layout's window is an invisible column the full height of the screen, and a click low in that
            // column has to reach whatever is under it. The verdict is unconditional: it was briefly weakened to
            // "drawn here, or clicks pass through", and since the sample is inside the published expanded region
            // whenever the Dock is hidden, that let the one automated guard on the invisible column go quiet
            // exactly on the machines it mattered most on. A swallowed click looks to a tester like a click on the
            // wallpaper that did nothing, so nothing but a hit test can catch it.
            let below = NSPoint(x: window.frame.midX, y: window.frame.minY + 20)
            let hit = NSWindow.windowNumber(at: below, belowWindowWithWindowNumber: 0)
            let clickThrough = hit != window.windowNumber
            passed = passed && clickThrough
            Probe.emit("panel window: opaque=\(window.isOpaque) click-through 20 pt above the foot of the column=\(clickThrough)")
        } else {
            passed = await reportEdgeGap(presenter) && passed
        }
        return passed
    }

    /// The desktop showing between a side notch and the panel open beside it. The window is the union of the two
    /// shapes, so that gap is inside the window and drawn by neither of them, and a click landing there has to
    /// reach whatever is under it — a swallowed click looks exactly like a click on the wallpaper that did nothing,
    /// which is why this cannot be left to a tester's eye.
    ///
    /// It opens the panel to sample it. The check shipped once with the panel shut, where the window is the notch
    /// alone and the gap does not exist yet: the sample landed inside the notch's own hover region every time and
    /// the assertion could not fail. A layout with no gap — the top and bottom edges, and a side edge on a screen
    /// too narrow to hold both shapes, where the panel stands in the notch's place — says so and returns a pass,
    /// because there is nothing there to click through.
    ///
    /// The panel is held open rather than opened and slept on. Under the shipping `onHover` visibility a pointer
    /// resting anywhere else closes it about three-quarters of a second in — `HoverIntent` ignores the pointer for
    /// `settleTimeout`, then `HoverDriver`'s 250 ms tick finds it outside and `collapseDwell` finishes the job —
    /// comfortably inside the wait below. The sample then landed on a window that had shrunk back to the notch, the
    /// check failed on the one clause that means "the panel never opened", and the line it printed said
    /// `click-through=true`: a healthy build reported red and pointed the reader at a click-through fault that did
    /// not exist. Always mode is what holds it: `HoverIntent.pointer` collapses only in `.onHover`, and
    /// `HoverDriver` runs no tick outside it, so the arrangement sampled is the one the check is about.
    ///
    /// It says plainly when the panel did not open, and claims nothing about the gap in that case. It also does not
    /// assert that the sample is undrawn: `gapPoint` returns a point strictly between the two rectangles, so
    /// neither can contain it and that conjunct could never have been false. It read as a third guard and was none.
    private func reportEdgeGap(_ presenter: any PanelPresenting) async -> Bool {
        let wasExpanded = presenter.hover.state == .expanded
        let mode = presenter.hover.mode
        presenter.hover.mode = .always
        presenter.expandNow(cause: .hotkey)
        try? await Task.sleep(for: .seconds(1.2))
        var passed = true
        if presenter.hover.state != .expanded {
            Probe.emit("panel gap: the panel did not open (\(presenter.hover.state)), so this run has nothing to say about the gap beside the notch")
            passed = false
        } else if let window = presenter.window, let sample = Self.gapPoint(edge: presenter.edge, regions: presenter.hover.regions) {
            let hit = NSWindow.windowNumber(at: sample, belowWindowWithWindowNumber: 0)
            let clickThrough = hit != window.windowNumber
            let inWindow = window.frame.contains(sample)
            passed = clickThrough && inWindow
            Probe.emit("panel gap: sampled (\(Int(sample.x)), \(Int(sample.y))) inside the window=\(inWindow) click-through=\(clickThrough)")
        } else {
            Probe.emit("panel gap: none in this layout — the panel does not stand beside the notch, so the window has no desktop showing through it")
        }
        presenter.hover.mode = mode
        // Conditional on where the panel actually is, not on where it was left: a toggle aimed at a panel that has
        // already closed itself re-opens it over everything the rest of the run looks at.
        if !wasExpanded, presenter.hover.state == .expanded {
            presenter.toggle(cause: .hotkey)
            try? await Task.sleep(for: .seconds(1))
        }
        return passed
    }

    /// The middle of the gap between the notch and the open panel, at the notch's own height, or nil where the two
    /// do not stand apart. Read off the published hover regions rather than off the arrangement, because those are
    /// the rectangles the pointer is actually tested against.
    private static func gapPoint(edge: PanelEdge, regions: HoverRegions) -> NSPoint? {
        let notch = regions.compact
        let panel = regions.expanded
        guard !notch.isNull, !notch.isEmpty, !panel.isNull, !panel.isEmpty else { return nil }
        let span: (from: CGFloat, to: CGFloat)
        switch edge {
        case .left: span = (notch.maxX, panel.minX)
        case .right: span = (panel.maxX, notch.minX)
        case .top, .bottom: return nil
        }
        guard span.to - span.from > 1 else { return nil }
        return NSPoint(x: (span.from + span.to) / 2, y: notch.midY)
    }

    /// The compact shape the hover machine uses, measured for each style, and once more with the reset countdown
    /// on; the run's own settings are restored after.
    private func reportCompactStyles() {
        guard let presenter else { return }
        let current = prefs.compactStyle
        let countdown = prefs.showResetCountdown
        let primary = prefs.compactPrimary
        for style in CompactStyle.allCases {
            prefs.compactStyle = style
            prefs.showResetCountdown = false
            prefs.compactPrimary = primary
            presenter.remeasure()
            let compact = presenter.hover.regions.compact
            Probe.emit("compact style \(style.rawValue): compact region \(Int(compact.width.rounded())) × \(Int(compact.height.rounded())) pt at (\(Int(compact.minX)), \(Int(compact.minY)))")
            if style.showsNumbers {
                prefs.showResetCountdown = true
                presenter.remeasure()
                let widened = presenter.hover.regions.compact
                Probe.emit("compact style \(style.rawValue) + countdown: compact region \(Int(widened.width.rounded())) × \(Int(widened.height.rounded())) pt")
            } else {
                // Plain rings carry the outer figure by default since 0.7.0 (Preferences.compactPrimary), so the
                // bare nest is measured as well: that is the footprint the fit falls back to, and the line that
                // reads the same as it did before the figure arrived.
                prefs.compactPrimary = !primary
                presenter.remeasure()
                let other = presenter.hover.regions.compact
                Probe.emit("compact style \(style.rawValue) \(primary ? "without" : "with") the main figure: compact region \(Int(other.width.rounded())) × \(Int(other.height.rounded())) pt")
            }
        }
        prefs.compactStyle = current
        prefs.showResetCountdown = countdown
        prefs.compactPrimary = primary
        presenter.remeasure()
    }

    /// Two rings against three. The hover region follows the compact view's fitting size, so a third window has to
    /// widen the strip rather than being drawn outside the area the pointer finds. Measured in the style that
    /// carries digits, which is where a third window costs width; every preference touched here is put back.
    private func reportRings() {
        guard let presenter else { return }
        let style = prefs.compactStyle
        let chosen = prefs.ringWindows
        let revealed = prefs.revealedWindows
        let hidden = prefs.hiddenWindows
        prefs.compactStyle = .ringsAndNumbers
        presenter.remeasure()
        let two = presenter.hover.regions.compact
        var applied: [String] = []
        for tool in store.visibleTools {
            guard let reading = store.status(tool).reading else { continue }
            for window in reading.windows where prefs.isHidden(window, of: tool) { prefs.setHidden(false, window: window, of: tool) }
            let ids = prefs.panelWindows(of: reading).prefix(RingSelection.maximum).map(\.id)
            guard ids.count == RingSelection.maximum else { continue }
            prefs.ringWindows[tool] = ids
            applied.append("\(tool.rawValue) \(ids.joined(separator: "+"))")
        }
        presenter.remeasure()
        let three = presenter.hover.regions.compact
        Probe.emit("three rings: \(applied.isEmpty ? "no tool published three windows to draw" : applied.joined(separator: ", "))"
                   + "; compact region \(Int(two.width.rounded())) → \(Int(three.width.rounded())) pt wide")
        prefs.compactStyle = style
        prefs.ringWindows = chosen
        prefs.revealedWindows = revealed
        prefs.hiddenWindows = hidden
        presenter.remeasure()
    }

    /// `--idle-sim`: the Hide when idle rule with the clock 31 minutes ahead, then restored.
    private func reportIdle() {
        guard CommandLine.arguments.contains("--idle-sim") else { return }
        let visibility = prefs.visibility
        prefs.visibility = .hideWhenIdle
        store.simulateIdle(minutes: 31)
        Probe.emit("idle-sim: 31 min idle under Hide when idle → presence \(store.presence)")
        store.simulateIdle(minutes: 0)
        Probe.emit("idle-sim: activity just now → presence \(store.presence)")
        store.simulateIdle(minutes: nil)
        prefs.visibility = visibility
        Probe.emit("idle-sim rule: quiet + 31 min idle → hidden=\(Presence.hides(level: .quiet, idleFor: 31 * 60, wokeAgo: nil)); quiet + activity now → hidden=\(Presence.hides(level: .quiet, idleFor: 0, wokeAgo: nil)); pointer rested → hidden=\(Presence.hides(level: .quiet, idleFor: 31 * 60, wokeAgo: 5))")
    }

    /// The glance rule on the pure machine every run, and with `--glance-sim` a real one through the presenter: the
    /// panel must be open half a second in and closed again after the glance has passed.
    private func reportGlance() async -> Bool {
        var intent = HoverIntent(mode: .onHover)
        let opened = intent.glance(at: 0) == .expand
        let stays = intent.pointer(inCompact: false, inExpanded: false, at: 1) == .none
        let settles = intent.pointer(inCompact: false, inExpanded: false, at: HoverIntent.glanceDuration + 0.1) == .collapse
        var kept = HoverIntent(mode: .onHover)
        _ = kept.glance(at: 0)
        _ = kept.pointer(inCompact: false, inExpanded: true, at: 1)
        let keeps = kept.pointer(inCompact: false, inExpanded: true, at: HoverIntent.glanceDuration + 1) == .none && !kept.isGlancing
        Probe.emit("glance rule: opens=\(opened) stays 1s in=\(stays) settles after \(Int(HoverIntent.glanceDuration))s=\(settles) pointer inside keeps it open=\(keeps)")
        var passed = opened && stays && settles && keeps
        guard CommandLine.arguments.contains("--glance-sim"), let presenter, prefs.visibility != .always else { return passed }
        presenter.glance()
        try? await Task.sleep(for: .seconds(0.6))
        let open = presenter.hover.state == .expanded
        try? await Task.sleep(for: .seconds(HoverIntent.glanceDuration + 1.5))
        let closed = presenter.hover.state == .compact
        Probe.emit("glance-sim: open after 0.6s=\(open) closed after \(Int(HoverIntent.glanceDuration) + 2)s=\(closed)")
        passed = passed && open && closed
        return passed
    }

    /// Under `--visibility onClick`, a simulated click on the rings must open the panel and make its window key,
    /// and the collapse must give the keyboard back.
    private func reportClickKey() async -> Bool {
        guard prefs.visibility == .onClick, let presenter else { return true }
        let compact = presenter.hover.regions.compact
        presenter.hover.clicked(at: CGPoint(x: compact.midX, y: compact.midY))
        try? await Task.sleep(for: .seconds(0.8))
        let opened = presenter.hover.state == .expanded
        let key = presenter.window?.isKeyWindow ?? false
        presenter.hover.escape()
        try? await Task.sleep(for: .seconds(0.8))
        let closed = presenter.hover.state == .compact
        let released = !(presenter.window?.isKeyWindow ?? false)
        Probe.emit("click key: opened=\(opened) key window after click=\(key) Escape closes=\(closed) key released=\(released)")
        return opened && key && closed && released
    }

    /// The Cost card's own order, which a tester cannot see: which assistants it carries, which one leads it (the
    /// detail block under the legend is that one's), and which carried assistants had nothing to show and why.
    /// The verdict is that the card follows the same order as the cards below it — reordering an assistant under
    /// Settings has to move it on the Cost card too, or the card and the panel disagree about who is first.
    private func reportCostCard() -> Bool {
        let carried = store.costSelection.providers.map(\.tool)
        let leads = carried.first
        let gaps = store.costGaps
        var remaining = store.visibleTools[...]
        let follows = carried.allSatisfy { tool in
            guard let index = remaining.firstIndex(of: tool) else { return false }
            remaining = remaining[remaining.index(after: index)...]
            return true
        }
        Probe.emit("cost card: leads \(leads?.rawValue ?? "nobody") · carries \(carried.map(\.rawValue).joined(separator: ", "))"
                   + " of \(prefs.costCardTools.map(\.rawValue).sorted().joined(separator: ", "))"
                   + "; panel order \(store.visibleTools.map(\.rawValue).joined(separator: ", ")) → follows=\(follows)"
                   + (gaps.isEmpty ? "" : "; nothing to show: \(gaps.map(\.text).joined(separator: " · "))"))
        return follows
    }

    /// Where a reopened panel is scrolled to, which nothing on the screen spells out. The panel is a readout and
    /// not a document, so every opening starts at the Cost card with its title clear of the notch rather than
    /// where the last look left it (NotchExpandedView's scroll anchor). The panel is opened, scrolled down,
    /// closed and opened again, and its position read from the live scroll view at each step. Where an opening
    /// lands is SwiftUI's to decide, so the verdicts compare readings rather than assume a number: the scroll has
    /// to move the panel off where it opened, the reopen has to put it back there, and the first card's title has
    /// to sit below the notch's bottom edge.
    private func reportScroll() async -> Bool {
        guard let presenter else { return false }
        let wasExpanded = presenter.hover.state == .expanded
        presenter.expandNow(cause: .hotkey)
        try? await Task.sleep(for: .seconds(1.2))
        guard let opened = presenter.scrollPosition else {
            Probe.emit("panel scroll: the open panel's window has no scroll view to read: \(presenter.scroll.hierarchy)")
            return false
        }
        var away: Bool?
        if opened.overflows {
            presenter.scroll.scrollDown(by: 200)
            // Read after a beat rather than at once: a position SwiftUI puts back on its next layout pass is no
            // scroll at all, and then the reopen has nothing to undo and its verdict is worth nothing.
            try? await Task.sleep(for: .seconds(0.4))
            away = presenter.scrollPosition.map { !$0.isAt(opened) }
        }
        presenter.toggle(cause: .hotkey)
        try? await Task.sleep(for: .seconds(1))
        let closed = presenter.scrollPosition
        presenter.expandNow(cause: .hotkey)
        try? await Task.sleep(for: .seconds(1.2))
        let reopened = presenter.scrollPosition
        let back = reopened?.isAt(opened) ?? false
        let clear = reopened?.clearsNotch ?? true
        Probe.emit("panel scroll: opened \(opened.text)"
                   + "; scrolled off it=\(away.map(String.init(describing:)) ?? "nothing to scroll")"
                   + "; while closed=\(closed.map(\.text) ?? "no scroll view in the window")"
                   + "; reopened \(reopened?.text ?? "no scroll view") → back where it opened=\(back)")
        if !wasExpanded { presenter.toggle(cause: .hotkey) }
        return back && clear && (away ?? true)
    }

    /// The Options menu a secondary click puts up, built and walked without a pointer: every command carries a
    /// target that implements its selector, the three settings groups carry one item per case with exactly one
    /// tick on the current one, and Settings… and Quit keep the key equivalents the menu-driven routes rely on.
    /// It cannot show the menu or dismiss it — NSMenu owns that — so it checks everything up to the point where
    /// AppKit takes over.
    private func reportMenu() -> Bool {
        // NSMenuItem.target is weak, as is NSMenu.delegate: the menu is only as alive as whoever holds the
        // OptionsMenu. The controllers hold theirs in a stored property; this one has to be held here.
        let options = OptionsMenu(prefs: prefs, actions: actions)
        defer { withExtendedLifetime(options) {} }
        let items = options.build().items.filter { !$0.isSeparatorItem }
        Probe.emit("menu: \(items.map { $0.submenu == nil ? $0.title : "\($0.title) ▸" }.joined(separator: " · "))")
        let dead = items.filter { $0.submenu == nil }.filter { item in
            guard let action = item.action, let target = item.target as? NSObject else { return true }
            return !target.responds(to: action)
        }
        let untitled = items.filter { $0.title.isEmpty }
        let deadNames = dead.isEmpty ? "" : ": " + dead.map(\.title).joined(separator: ", ")
        Probe.emit("menu wiring: \(items.count) items, \(untitled.count) untitled, "
                   + "\(dead.count) without a target that answers their selector\(deadNames)")

        func submenu(_ expected: [String]) -> [NSMenuItem] {
            items.compactMap(\.submenu).first { $0.items.compactMap { $0.representedObject as? String } == expected }?.items ?? []
        }
        func check(_ label: String, _ group: [NSMenuItem], _ expected: [String], current: String) -> Bool {
            let found = group.compactMap { $0.representedObject as? String }
            let ticked = group.filter { $0.state == .on }.compactMap { $0.representedObject as? String }
            let passed = found == expected && ticked == [current]
            Probe.emit("menu \(label): \(found.joined(separator: ", ")) ticked=\(ticked.joined(separator: ", ")) setting=\(current) → \(passed ? "OK" : "MISMATCH")")
            return passed
        }
        let visibilities = NotchVisibility.allCases.map(\.rawValue)
        let visibility = check("visibility", items.filter { ($0.representedObject as? String).map(visibilities.contains) == true },
                               visibilities, current: prefs.visibility.rawValue)
        let position = check("position", submenu(PanelEdge.allCases.map(\.rawValue)), PanelEdge.allCases.map(\.rawValue), current: prefs.edge.rawValue)
        let style = check("compact style", submenu(CompactStyle.allCases.map(\.rawValue)), CompactStyle.allCases.map(\.rawValue), current: prefs.compactStyle.rawValue)

        func shortcut(_ key: String) -> NSMenuItem? {
            items.first { $0.keyEquivalent == key && $0.keyEquivalentModifierMask == .command }
        }
        let settings = shortcut(",")
        let quit = shortcut("q")
        Probe.emit("menu shortcuts: ⌘, = \(settings?.title ?? "none"); ⌘Q = \(quit?.title ?? "none")")
        return dead.isEmpty && untitled.isEmpty && visibility && position && style && settings != nil && quit != nil
    }

    /// Two screen-change notifications back to back must leave exactly one presenter per chosen screen and no
    /// leaked pointer monitors (a leaked presenter would still answer with its own regions).
    private func reportRebuild() async -> Bool {
        let before = presenters.count
        NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: NSApp)
        NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: NSApp)
        screenKey = ""
        applyScreenChange()
        applyScreenChange()
        try? await Task.sleep(for: .seconds(2))
        let expected = chosenScreens().count
        let passed = presenters.count == expected && presenters.allSatisfy { $0.isVisible }
        Probe.emit("rebuild: presenters before=\(before) after two simulated screen changes=\(presenters.count) expected=\(expected) generation=\(rebuildGeneration) → \(passed ? "one per screen" : "MISMATCH")")
        return passed
    }

    /// Opens Settings the way the menu does and checks what the user reported: a non-activating window ordered
    /// above the panel's own level and clear of the collapsed panel, with someone else's app still frontmost;
    /// closing it puts the panel back the way the visibility preference wants it. The hook-install sheet is
    /// driven against a scratch file so the alert is seen to attach to the window without touching settings.json.
    private func smokeSettings() async -> Bool {
        showSettings()
        try? await Task.sleep(for: .seconds(1))
        guard let settings, let window = settings.window, let presenter else {
            Probe.emit("settings window: not created")
            return false
        }
        let ours = Bundle.main.bundleIdentifier ?? "com.amirhackett.notchmeter"
        let frontmost = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "none"
        let state = presenter.hover.state
        let shape = state == .expanded ? presenter.hover.regions.expanded : presenter.hover.regions.compact
        let intersects = window.frame.intersects(shape)
        let panelLevel = presenter.window?.level ?? .normal
        let ordered = window.level.rawValue > panelLevel.rawValue && window.level.rawValue >= NSWindow.Level.floating.rawValue
        Probe.emit("settings window: level=\(window.level.rawValue) panel level=\(panelLevel.rawValue) (above=\(ordered)) frame=\(window.frame) "
                   + "nonActivating=\(settings.isNonActivating) visible=\(window.isVisible) key=\(window.isKeyWindow) "
                   + "(key window: \(NSApp.keyWindow.map { $0.title.isEmpty ? "the panel" : $0.title } ?? "none"))")
        Probe.emit("settings: frontmost=\(frontmost) panel=\(state.rawValue) intersects=\(intersects)")
        var passed = ordered && settings.isNonActivating && window.isVisible && frontmost != ours
            && state == .compact && !intersects
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("notchmeter-smoke-\(UUID().uuidString)/settings.json")
        requests.hookSheetDryRun = scratch
        try? await Task.sleep(for: .seconds(2))
        Probe.emit("hook dry run: wrote \(FileManager.default.fileExists(atPath: scratch.path)) at a scratch path; settings.json untouched")
        try? FileManager.default.removeItem(at: scratch.deletingLastPathComponent())
        settings.close()
        try? await Task.sleep(for: .seconds(1))
        let wanted: HoverIntent.State = prefs.visibility == .always ? .expanded : .compact
        let restored = presenter.hover.state == wanted && !(settings.window?.isVisible ?? false)
        Probe.emit("settings closed: panel=\(presenter.hover.state.rawValue) visibility=\(prefs.visibility.rawValue) → \(restored ? "restored" : "NOT restored")")
        passed = passed && restored
        return passed
    }
}

/// Whether the launch-time hook repair may run: only for a copy outside a build folder (the developer's own
/// `build/Notchmeter.app` or `.build/` must never capture the installed hook) and never under `--smoke`.
enum HookRepair {
    static func mayRepair(executable: String, arguments: [String] = CommandLine.arguments) -> Bool {
        guard !arguments.contains("--smoke"), !arguments.contains("--render-assets"), !arguments.contains("--render-gallery"),
              !arguments.contains("--render-dashboard") else { return false }
        return !executable.contains("/build/") && !executable.contains("/.build/")
    }
}

/// Builds before the network session became ephemeral (2026-09-02) left a URL cache and cookie jar under the bundle
/// identifier; cleared once at launch, since nothing writes there any more.
enum LegacyCaches {
    static func paths(home: URL = Paths.home, bundleIdentifier: String = Bundle.main.bundleIdentifier ?? "com.amirhackett.notchmeter") -> [URL] {
        [home.appendingPathComponent("Library/Caches/\(bundleIdentifier)"),
         home.appendingPathComponent("Library/HTTPStorages/\(bundleIdentifier)"),
         home.appendingPathComponent("Library/HTTPStorages/\(bundleIdentifier).binarycookies")]
    }

    static func clean() {
        let fm = FileManager.default
        for url in paths() where fm.fileExists(atPath: url.path) {
            if (try? fm.removeItem(at: url)) != nil { log.notice("removed the legacy cache at \(url.lastPathComponent, privacy: .public)") }
        }
    }
}

/// A minimal main menu built in code: AppKit dispatches key equivalents through it, so ⌘, ⌘Q, ⌘W and the Edit
/// menu's Cut, Copy, Paste and Select All work in Settings and in the panel of an app that has no other menu.
@MainActor
enum MainMenu {
    static func install(actions: NotchActions) {
        let main = NSMenu()
        let appItem = NSMenuItem()
        let app = NSMenu(title: AppInfo.name)
        let settings = NSMenuItem(title: L("Settings…"), action: #selector(MenuTarget.openSettings), keyEquivalent: ",")
        settings.target = MenuTarget.shared
        app.addItem(settings)
        // ⌘U here as well as in the Options menu, which exists only while it is open: the shortcut it prints has to
        // work from Settings, from the dashboard and from the panel too.
        let dashboard = NSMenuItem(title: L("Usage Dashboard…"), action: #selector(MenuTarget.openDashboard), keyEquivalent: "u")
        dashboard.target = MenuTarget.shared
        app.addItem(dashboard)
        app.addItem(.separator())
        app.addItem(NSMenuItem(title: L("Quit %@", AppInfo.name), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        appItem.submenu = app
        main.addItem(appItem)

        let editItem = NSMenuItem()
        let edit = NSMenu(title: L("Edit"))
        edit.addItem(NSMenuItem(title: L("Undo"), action: Selector(("undo:")), keyEquivalent: "z"))
        edit.addItem(NSMenuItem(title: L("Redo"), action: Selector(("redo:")), keyEquivalent: "Z"))
        edit.addItem(.separator())
        edit.addItem(NSMenuItem(title: L("Cut"), action: #selector(NSText.cut(_:)), keyEquivalent: "x"))
        edit.addItem(NSMenuItem(title: L("Copy"), action: #selector(NSText.copy(_:)), keyEquivalent: "c"))
        edit.addItem(NSMenuItem(title: L("Paste"), action: #selector(NSText.paste(_:)), keyEquivalent: "v"))
        edit.addItem(NSMenuItem(title: L("Select All"), action: #selector(NSText.selectAll(_:)), keyEquivalent: "a"))
        editItem.submenu = edit
        main.addItem(editItem)

        let windowItem = NSMenuItem()
        let window = NSMenu(title: L("Window"))
        window.addItem(NSMenuItem(title: L("Close"), action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w"))
        windowItem.submenu = window
        main.addItem(windowItem)
        NSApp.mainMenu = main
        MenuTarget.shared.actions = actions
    }

    /// For `--smoke`: which key equivalents the main menu resolves.
    static func describe() -> String {
        guard let main = NSApp.mainMenu else { return "none" }
        let keys = main.items.flatMap { $0.submenu?.items ?? [] }.filter { !$0.keyEquivalent.isEmpty }
            .map { "⌘\($0.keyEquivalent.uppercased())=\($0.title)" }
        return keys.joined(separator: ", ")
    }
}

@MainActor
final class MenuTarget: NSObject {
    static let shared = MenuTarget()
    var actions: NotchActions?

    @objc func openSettings() {
        actions?.openSettings()
    }

    @objc func openDashboard() {
        actions?.openDashboard()
    }
}

/// `--probe`: read every provider once from the command line and print the parsed numbers, or with `--json` the
/// versioned object of UsageReport with a Claude-Code-Usage-Monitor-style exit code (`--history` adds the daily
/// rows). Tokens are never printed. `gather()` is the same read for the command-line tool and the MCP server.
enum Probe {
    static func run(json: Bool = false, history: Bool = false) {
        if !json { emit("\(AppInfo.name) probe: reads usage from tools signed in on this Mac; tokens are never printed.") }
        Task.detached {
            let report = await gather(verbose: !json, history: history)
            if json {
                FileHandle.standardOutput.write(report.json)
                FileHandle.standardOutput.write(Data("\n".utf8))
            } else {
                emit(describe(report))
                emit("exit code \(report.exitCode.rawValue) (0 ok, 10 near a limit, 11 limit hit, 20 nothing used, 30 no data)")
            }
            exit(report.exitCode.rawValue)
        }
        RunLoop.main.run()
    }

    /// Every tool's spend, scanned as the running app does it (`UsageStore.refreshCost`): each tool that reports cost
    /// from its own source, against the week and the 5-hour block the live Claude reading gives.
    static func cost(engine: CostEngine, statuses: [ToolID: ToolStatus], now: Date = Date(), calendar: Calendar = .current) async -> CostSummary {
        let claude = statuses[.claude]?.reading
        let weekly = claude?.windows.first { $0.id == "seven_day" }
        let session = claude?.windows.first { $0.id == "five_hour" }
        let tools = Set(ToolID.allCases.filter(\.reportsCost))
        let reads = tools.reduce(into: [ToolID: ProviderReadState]()) { reads, tool in
            reads[tool] = ProviderReadState(readAt: statuses[tool]?.reading?.fetchedAt, problem: statuses[tool]?.problem)
        }
        return await engine.scan(tools: tools, reads: reads, now: now, weeklyResetsAt: weekly?.resetsAt, weeklyUsed: weekly?.usedFraction,
                                 sessionResetsAt: session?.resetsAt, sessionUsed: session?.usedFraction, calendar: calendar)
    }

    /// One read per signed-in tool, the cost scan, the drain log and the advice, as a report.
    static func gather(verbose: Bool = false, history: Bool = false) async -> UsageReport {
        var readings: [UsageReading] = []
        var statuses: [ToolID: ToolStatus] = [:]
        let defaults = UserDefaults.standard
        for provider in ProviderRegistry.all(defaults: defaults) {
            let name = provider.tool.displayName
            guard provider.isInstalled() else {
                if verbose { emit("\(name): not installed") }
                statuses[provider.tool] = .notInstalled
                continue
            }
            if verbose { emit("\(name): reading…") }
            do {
                let reading = try await provider.fetch()
                readings.append(reading)
                statuses[provider.tool] = .ready(reading)
                if verbose { emit(describe(reading)) }
            } catch let error as ProviderError {
                // The same mapping the store applies, so a 429 reads `rateLimited` here as it does from the running
                // app's report, the local API and the MCP server, rather than `failed` with a fault to report.
                statuses[provider.tool] = ToolStatus(error, cached: nil)
                if verbose { emit("\(name): \(error.message)") }
            } catch {
                statuses[provider.tool] = .failed(error.localizedDescription, cached: nil)
                if verbose { emit("\(name): \(error.localizedDescription)") }
            }
        }
        var accounts: [UsageReport.Account] = []
        let accountSettings = Preferences.accountSettings(defaults: defaults)
        for account in ToolAccountFinder().find(accountSettings) where !accountSettings.off.contains(account.id) {
            guard let provider = ToolAccountFinder.provider(for: account, defaults: defaults) else { continue }
            let name = accountSettings.name(of: account)
            if verbose { emit("\(account.tool.displayName) \(name): reading…") }
            let status: ToolStatus
            do {
                status = .ready(try await provider.fetch())
            } catch let error as ProviderError {
                status = ToolStatus(error, cached: nil)
            } catch {
                status = .failed(error.localizedDescription, cached: nil)
            }
            accounts.append(UsageReport.Account(tool: account.tool, id: account.id, name: name, status: status))
            if verbose { emit("\(account.tool.displayName) \(name): \(describe(status))") }
        }
        if verbose { emit("Cost: pricing what each tool has written on this Mac…") }
        let claude = readings.first { $0.tool == .claude }
        let engine = CostEngine()
        let cost = await Self.cost(engine: engine, statuses: statuses)
        let now = Date()
        let samples = DrainLog().load(now: now)
        var drains: [DrainLog.Key: Drain] = [:]
        var runOuts: [DrainLog.Key: RunOutInterval] = [:]
        // The pace the running app gives each window of a day or longer (UsageStore.adopt), from the same log.
        readings = readings.map { RecentPace.apply($0, samples: samples, now: now) }
        for reading in readings { statuses[reading.tool] = .ready(reading) }
        for (key, rows) in samples {
            if let drain = DrainLog.drain(rows, now: now) { drains[key] = drain }
            if let window = readings.first(where: { $0.tool == key.tool })?.windows.first(where: { $0.id == key.window }), let used = window.usedFraction, let resetsAt = window.resetsAt,
               let interval = RunOutInterval.estimate(samples: rows, usedFraction: used, resetsAt: resetsAt, now: now, period: window.periodDuration) {
                runOuts[key] = interval
            }
        }
        let rates = drains.reduce(into: [String: Double]()) { if let rate = $1.value.perHour { $0["\($1.key.tool.rawValue)/\($1.key.window)"] = rate } }
        var context = Advisor.Context(readings: readings, cost: cost, drainRates: rates, now: now)
        context.runOuts = runOuts.reduce(into: [:]) { $0["\($1.key.tool.rawValue)/\($1.key.window)"] = $1.value }
        let budgets = Preferences.budgetsUSD(defaults: defaults, now: now)
        context.monthlyBudgetUSD = budgets.monthly
        context.weeklyBudgetUSD = budgets.weekly
        context.metering = cost.sessionMetering
        let advice = Advisor.advise(context)
        return UsageReport(tools: statuses, cost: cost, advice: advice, drains: drains, runOuts: runOuts, accounts: accounts,
                           history: history ? engine.claude.history?.load() : nil, now: now)
    }

    /// Unbuffered so lines survive even if the process is killed mid-way.
    static func emit(_ line: String) {
        FileHandle.standardOutput.write(Data((line + "\n").utf8))
    }

    static func describe(_ report: UsageReport) -> String {
        var lines: [String] = []
        for tool in report.order {
            guard let status = report.tools[tool] else { continue }
            if case .ready = status { continue }
            lines.append("\(tool.displayName): \(describe(status))")
        }
        if let cost = report.cost { lines.append(describe(cost)) }
        if let cache = report.promptCache { lines.append(describe(cache)) }
        for (key, drain) in report.drains.sorted(by: { "\($0.key.tool.rawValue)/\($0.key.window)" < "\($1.key.tool.rawValue)/\($1.key.window)" }) {
            var line = "drain \(key.tool.displayName) \(key.window): \(DrainLog.line(drain))"
            if let interval = report.runOuts[key] { line += " · runs out in \(ResetText.duration(interval.earliest))–\(ResetText.duration(interval.latest)) (\(interval.sampleCount) rates)" }
            lines.append(line)
        }
        lines.append(describe(report.advice))
        return lines.joined(separator: "\n")
    }

    static func describe(_ reading: UsageReading) -> String {
        var lines = ["\(reading.tool.displayName)\(reading.plan.map { " (\($0))" } ?? "")"]
        for window in reading.windows {
            var note = window.note.map { " [\($0)]" } ?? ""
            if let tag = window.source.tag { note += " <\(tag)>" }
            if let fraction = window.usedFraction {
                let resets = RelativeTime.resets(window.resetsAt, hasLimit: true)
                lines.append("  \(window.label): \(Int((fraction * 100).rounded()))%, \(resets)\(note)")
            } else {
                lines.append("  \(window.label): no limit published\(note)")
            }
        }
        if let observed = reading.observedAt {
            lines.append("  observed \(RelativeTime.ago(observed))")
        }
        return lines.joined(separator: "\n")
    }

    static func describe(_ cost: CostSummary) -> String {
        var line = "cost: today \(Money.dollars(cost.today)) yesterday \(Money.dollars(cost.yesterday)) 30d \(Money.dollars(cost.last30Days))"
        line += " 90d \(Money.dollars(cost.totals(.last90Days).cost)) month \(Money.dollars(cost.totals(.month).cost))"
        if let week = cost.week {
            line += " week \(Money.dollars(week.cost))" + (week.perPercent.map { " (\(Money.dollars($0)) per 1% of weekly)" } ?? "")
        }
        line += " last hour \(Money.dollars(cost.lastHour))"
        if let burn = cost.burnMultiple {
            line += " (\(Burn.multiple(burn)) the 30-day average \(Money.dollars(cost.typicalHourly)) per active hour)"
        }
        if let block = cost.block {
            line += " block \(Money.dollars(block.cost))" + (block.tokensPerMinute.map { " \(Int($0.rounded())) tok/min" } ?? "")
        }
        if let metering = cost.sessionMetering {
            line += " metering \(Money.tokens(Int(metering.tokensPerPercent.rounded()))) per 1% of session" + (metering.median.map { " (30-day median \(Money.tokens(Int($0.rounded()))))" } ?? "")
        }
        let today = cost.totals(.today).tokens
        if let share = CacheTTL.oneHourShare(today) { line += " cache writes \(Int((share * 100).rounded()))% 1-hour" }
        let projects = cost.totals(.today).projects.prefix(3).map { "\($0.name) \(Money.dollars($0.cost))" }
        if !projects.isEmpty { line += " projects today [\(projects.joined(separator: ", "))]" }
        let models = cost.totals(.today).models.prefix(3).map { "\($0.name) \(Money.dollars($0.cost))" }
        if !models.isEmpty { line += " models today [\(models.joined(separator: ", "))]" }
        for provider in cost.providers {
            line += " \(provider.tool.rawValue) today \(Money.dollars(provider.totals(.today).cost)) 30d \(Money.dollars(provider.totals(.last30Days).cost))"
            line += " (\(provider.source.rawValue))" + (provider.problem.map { " [\($0)]" } ?? "")
        }
        return line + " unpriced=\(cost.unpricedModels.sorted())"
    }

    /// "prompt cache today: 4 misses of 31 requests (13%), 310K tokens rewritten (~$0.93), last cause tools_changed, 2 sessions".
    static func describe(_ cache: PromptCacheSummary) -> String {
        var line = "prompt cache today: \(cache.misses) misses of \(cache.requests) requests"
        if let share = cache.missShare { line += " (\(Int((share * 100).rounded()))%)" }
        line += ", \(Money.tokens(cache.rewrittenTokens)) rewritten" + (cache.rewrittenUSD.map { " (~\(Money.dollars($0)))" } ?? "")
        if let cause = cache.lastCause { line += ", last cause \(cause)" }
        return line + ", \(cache.sessions) sessions"
    }

    static func describe(_ advice: [Advice]) -> String {
        guard !advice.isEmpty else { return "advice: nothing to say" }
        return "advice:\n" + advice.map { "  [\($0.priority)] \($0.text)\($0.url.map { " → \($0.absoluteString)" } ?? "")" }.joined(separator: "\n")
    }

    static func describe(_ status: ToolStatus) -> String {
        switch status {
        case .notInstalled: "not installed"
        case .off: "off"
        case .waiting: "waiting"
        case .idle(let message): "idle: \(message)"
        case .ready(let reading): describe(reading)
        case .needsAttention(let message, _): "needs attention: \(message)"
        case .failed(let message, _): "failed: \(message)"
        case .offline(let cached): "offline" + (cached.map { ", showing \(describe($0))" } ?? "")
        case .rateLimited(let message, let cached): "rate limited: \(message)" + (cached.map { ", showing \(describe($0))" } ?? "")
        case .loginIdle(let message, let cached): "login idle: \(message)" + (cached.map { ", showing \(describe($0))" } ?? "")
        }
    }
}

extension UsageReport {
    /// A report read back from its JSON (the report file or the local API), enough for the MCP server to serve it
    /// as-is: the object is kept verbatim.
    static func decode(_ data: Data) -> UsageReport? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any], root["schema"] as? String == schema else { return nil }
        return UsageReport(raw: root)
    }
}

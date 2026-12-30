import CryptoKit
import Foundation

/// A login of Claude Code or Codex beside the one the tool uses by itself: the folder a second account is kept in
/// (`CLAUDE_CONFIG_DIR=~/.claude-work`, `CODEX_HOME=~/.codex-work`).
///
/// It is not a tool of its own. `ToolID` names the vendor and its card, its rings and its hook, and all of those
/// are shared by every login of that vendor; what a login has of its own is a reading and the state that reading is
/// in. So the store keeps one `ToolStatus` per account beside the tool's (UsageStore.accountStatuses), read,
/// backed off and gone stale on its own, and only at the edges that are keyed by a window (the rings, the drain
/// log, the notices, the exports) do an account's windows travel under the tool, with an id nothing else can have
/// (`AccountWindows`). Merging them into the tool's one reading was the smaller design and could not be honest: a
/// reading has one status, so a work login that stopped answering would have looked live under a personal one that
/// did, and the other way round a good reading would have gone with a bad one.
struct ToolAccount: Identifiable, Equatable, Hashable, Sendable {
    let tool: ToolID
    /// The folder as the variable names it: absolute, no trailing slash, links left as they are, because Claude
    /// Code names its Keychain item after the text of the path and not after where it leads.
    let folder: String
    /// Added in Settings rather than found by its name in the home folder.
    let added: Bool
    let id: String

    init(tool: ToolID, folder: String, added: Bool = false) {
        self.tool = tool
        self.folder = Self.normalised(folder)
        self.added = added
        id = Self.id(tool, folder: self.folder)
    }

    /// The tools a second login can be read for: the two that keep the whole of a login in one folder a variable
    /// moves.
    static let tools: [ToolID] = [.claude, .codex]

    /// The variable that moves the tool's folder, for the hook and the status line to say which login they ran under.
    static func variable(of tool: ToolID) -> String? {
        switch tool {
        case .claude: "CLAUDE_CONFIG_DIR"
        case .codex: "CODEX_HOME"
        default: nil
        }
    }

    /// The start of a second login's folder name in the home folder: `~/.claude-work`, `~/.codex-work`.
    static func folderPrefix(of tool: ToolID) -> String? {
        switch tool {
        case .claude: ".claude-"
        case .codex: ".codex-"
        default: nil
        }
    }

    static func normalised(_ path: String) -> String {
        var path = (path as NSString).expandingTildeInPath
        while path.count > 1, path.hasSuffix("/") { path.removeLast() }
        return path
    }

    /// The first eight hex digits of the SHA-256 of a path, the way Claude Code tags the Keychain item of a login
    /// kept outside the default folder (docs/accuracy.md gives the source). The account's id here is made of it too
    /// (`id(_:folder:)`): it is the same on every launch, and it keeps the folder's name, which may be a client's, out of the drain log, the
    /// exports and the diagnostics.
    static func tag(of path: String) -> String {
        let digest = SHA256.hash(data: Data(path.precomposedStringWithCanonicalMapping.utf8))
        return digest.prefix(4).map { String(format: "%02x", $0) }.joined()
    }

    /// An account's id: for Claude Code its Keychain item's tag, and for another tool the tag of the path with the
    /// tool before it, so one folder that holds a login of each is two accounts.
    static func id(_ tool: ToolID, folder: String) -> String {
        tag(of: tool == .claude ? folder : "\(tool.rawValue):\(folder)")
    }

    /// The id of the login a command runs under, from its own environment; nil when the variable is not set, which
    /// is every session of the login the tool uses by itself.
    static func tag(for tool: ToolID, environment: [String: String]) -> String? {
        guard let variable = variable(of: tool), let folder = environment[variable], !folder.isEmpty else { return nil }
        return id(tool, folder: normalised(folder))
    }

    /// Whether a value off the socket can be a tag at all.
    static func isTag(_ value: String) -> Bool {
        value.count == 8 && value.allSatisfy { $0.isASCII && $0.isHexDigit }
    }

    /// Whether `url` is one of `others`, by its own path or through a link anywhere in it.
    static func isLink(_ url: URL, toOneOf others: [URL]) -> Bool {
        func resolved(_ url: URL) -> String { url.resolvingSymlinksInPath().standardizedFileURL.path }
        let path = resolved(url)
        return others.contains { resolved($0) == path }
    }

    /// What the account is called until the user names it: what follows the tool in the folder's name, with a
    /// capital ("~/.claude-work" is Work).
    var defaultName: String {
        var name = (folder as NSString).lastPathComponent
        while name.hasPrefix(".") { name.removeFirst() }
        for prefix in ["\(tool.rawValue)-", "\(tool.rawValue)_"] where name.lowercased().hasPrefix(prefix) && name.count > prefix.count {
            name.removeFirst(prefix.count)
        }
        guard !name.isEmpty else { return tool.displayName }
        return name.prefix(1).uppercased() + name.dropFirst()
    }
}

/// What the user has said about the other logins, kept as one value: the folders added by hand, the names given and
/// the ones switched off. Keyed by the account's id, so a folder that goes away and comes back finds its name.
struct AccountSettings: Codable, Equatable, Sendable {
    /// By tool (`ToolID.rawValue`).
    var folders: [String: [String]] = [:]
    var names: [String: String] = [:]
    var off: Set<String> = []

    func name(of account: ToolAccount) -> String {
        let given = names[account.id]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return given.isEmpty ? account.defaultName : given
    }
}

/// Finds the other logins. A folder counts only when it holds a login of its own: `~/.claude-anything` is also what
/// a backup or a test leaves behind, and a card of errors for one of those would be noise nobody asked for.
/// Nothing here opens a credential for its value beyond asking whether it is one, and the Keychain is asked only
/// whether an item exists, which reads no secret and can raise no dialog.
struct ToolAccountFinder: Sendable {
    var home: URL = Paths.home
    /// The folders the tools' own readings come from, which are never a second login.
    var own: [ToolID: URL] = [.claude: ClaudeProvider.defaultConfigDir(), .codex: CodexProvider.defaultHome()]
    var keychainHolds: @Sendable (_ service: String) -> Bool = { Keychain.exists(service: $0) }

    func find(_ settings: AccountSettings) -> [ToolAccount] {
        let entries = (try? FileManager.default.contentsOfDirectory(atPath: home.path)) ?? []
        return ToolAccount.tools.flatMap { tool -> [ToolAccount] in
            guard let prefix = ToolAccount.folderPrefix(of: tool) else { return [] }
            let found = entries.filter { $0.hasPrefix(prefix) }.sorted()
                .map { ToolAccount(tool: tool, folder: home.appendingPathComponent($0).path) }
                // One switched off is not looked into at all: it was found to hold a login before it had a switch,
                // and its row stays for as long as its folder does.
                .filter { settings.off.contains($0.id) ? isFolder($0) : holdsLogin($0) }
            // A folder the user added is kept whatever is in it, so that its row can say what is missing.
            let added = (settings.folders[tool.rawValue] ?? []).map { ToolAccount(tool: tool, folder: $0, added: true) }
            var seen: Set<String> = []
            return (added + found).filter { !isOwn($0) && seen.insert($0.id).inserted }
                .sorted { ($0.folder, $0.id) < ($1.folder, $1.id) }
        }
    }

    /// Whether the folder is the one the tool uses by itself, through a link or not.
    func isOwn(_ account: ToolAccount) -> Bool {
        ToolAccount.isLink(URL(fileURLWithPath: account.folder),
                           toOneOf: [own[account.tool], home.appendingPathComponent(".\(account.tool.rawValue)")].compactMap { $0 })
    }

    private func isFolder(_ account: ToolAccount) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: account.folder, isDirectory: &isDirectory) && isDirectory.boolValue
    }

    func holdsLogin(_ account: ToolAccount) -> Bool {
        let folder = URL(fileURLWithPath: account.folder)
        guard isFolder(account), !isOwn(account) else { return false }
        switch account.tool {
        case .claude:
            if let data = ownFile(".credentials.json", in: folder, of: .claude), (try? ClaudeProvider.parseCredentials(data)) != nil { return true }
            return ClaudeProvider.keychainServices(folder: account.folder).contains(where: keychainHolds)
        case .codex:
            guard let data = ownFile("auth.json", in: folder, of: .codex) else { return false }
            return (try? CodexProvider.parseAuth(data)) != nil
        default:
            return false
        }
    }

    /// A login file that is the folder's own: one linked to the tool's own login is the same account seen twice.
    private func ownFile(_ name: String, in folder: URL, of tool: ToolID) -> Data? {
        let file = folder.appendingPathComponent(name)
        let own = [self.own[tool], home.appendingPathComponent(".\(tool.rawValue)")].compactMap { $0 }
        guard !ToolAccount.isLink(file, toOneOf: own.map { $0.appendingPathComponent(name) }) else { return nil }
        return try? Data(contentsOf: file)
    }

    /// The provider that reads one account: the tool's own, pointed at the account's folder and at nothing else.
    static func provider(for account: ToolAccount, defaults: UserDefaults) -> (any UsageProvider)? {
        let folder = URL(fileURLWithPath: account.folder)
        switch account.tool {
        case .claude: return ClaudeProvider(account: account)
        case .codex: return CodexProvider(root: folder, defaults: defaults, secondLogin: true)
        default: return nil
        }
    }
}

/// An account's windows where they travel under the tool: the id carries the account ("acct.1f2e3d4c.five_hour"),
/// so the drain log, the notices' memory and a ring pick can hold two logins of one tool apart, and the label
/// carries its name ("Work Session").
enum AccountWindows {
    static let prefix = "acct."

    static func id(_ window: String, account: String) -> String { "\(prefix)\(account).\(window)" }

    static func account(of id: String) -> String? {
        guard id.hasPrefix(prefix) else { return nil }
        return id.dropFirst(prefix.count).split(separator: ".", maxSplits: 1).first.map(String.init)
    }

    /// The vendor's own id for a window, whichever login it is of.
    static func vendorID(_ id: String) -> String {
        guard id.hasPrefix(prefix) else { return id }
        let parts = id.dropFirst(prefix.count).split(separator: ".", maxSplits: 1)
        return parts.count == 2 ? String(parts[1]) : id
    }

    /// The reading with its windows marked as this account's. `name` nil keeps the labels plain, for a place that
    /// has already said whose they are. The model a window is scoped to stays in its label and leaves its field:
    /// that field is what "switch models" and the combined *All models* window pair windows by, and pairing one
    /// login's model with another's would be advice nobody could follow.
    static func tagged(_ reading: UsageReading, account: String, name: String?) -> UsageReading {
        reading.with(windows: reading.windows.map { window in
            LimitWindow(id: id(window.id, account: account), label: name.map { .scoped(model: $0, of: window.name) } ?? window.name,
                        usedFraction: window.usedFraction, resetsAt: window.resetsAt, note: window.note, periodDuration: window.periodDuration,
                        source: window.source, hiddenByDefault: window.hiddenByDefault, rawUsedPercent: window.rawUsedPercent,
                        amountUSD: window.amountUSD, recentRate: window.recentRate, comparison: window.isComparison)
        })
    }
}

extension LimitWindow {
    /// The window belongs to a login other than the one the tool uses by itself.
    var isAccount: Bool { id.hasPrefix(AccountWindows.prefix) }

    /// The same window with no figure: a ring picked for it draws empty rather than an old number as a live one.
    func withoutFigure() -> LimitWindow {
        LimitWindow(id: id, label: name, usedFraction: nil, resetsAt: nil, note: nil, periodDuration: periodDuration, model: model,
                    source: source, hiddenByDefault: hiddenByDefault, comparison: isComparison)
    }
}

/// The last good reading of each account, kept apart from `ReadingCache`, which holds one per tool and is read by
/// builds that know nothing of accounts.
struct AccountReadingCache {
    var defaults: UserDefaults = .standard
    private let key = "accountReadings"

    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    func load() -> [String: UsageReading] {
        guard let data = defaults.data(forKey: key) else { return [:] }
        return (try? JSONDecoder().decode([String: UsageReading].self, from: data)) ?? [:]
    }

    func store(_ reading: UsageReading?, for id: String) {
        var all = load()
        guard all[id] != reading else { return }
        all[id] = reading
        guard !all.isEmpty else { return defaults.removeObject(forKey: key) }
        if let data = try? JSONEncoder().encode(all) { defaults.set(data, forKey: key) }
    }
}

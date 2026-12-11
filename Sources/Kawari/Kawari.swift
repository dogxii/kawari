import Foundation

/// 全部状态：当前工具（Claude / Codex / AGY）、账号、当前账号、各账号额度、本地 token 用量。状态变化通过 `onChange` 通知界面。
@MainActor
final class Kawari {
    let paths: Paths
    private(set) var tool: Tool
    private(set) var accounts: [Account] = []
    private(set) var activeKey = Account.primaryKey
    private(set) var limits: [String: Limits] = [:]
    private(set) var totals = Ledger.Totals()
    private(set) var integrated = false
    private(set) var zshInstalled = false
    /// 正在终端里登录的新账号（与单一 loginPoll 严格对应，避免切工具导致状态卡死）
    private var pendingLogin: (tool: Tool, key: String)?
    var pending: String? { pendingLogin?.tool == tool ? pendingLogin?.key : nil }
    /// 正在退出登录、移走的账号（带工具前缀，Claude 为原 key）：目录还在，但不再列出，也不能切过去
    private var removing: Set<String> = []
    /// 各账号上次看到的邮箱（带工具前缀）：换了身份就丢掉旧身份的额度
    private var emails: [String: String] = [:]

    var onChange: () -> Void = {}
    private let effects: Effects
    private let clock: () -> Date
    private let ledger: Ledger
    private let codexLedger: CodexLedger
    private let agyLedger: AgyLedger
    private let maintain: Bool
    private var totalsByTool: [Tool: Ledger.Totals] = [:]
    private var loginPoll: Timer?
    private var lastCurrentStamp: [Tool: FileStamp] = [:]
    private var codexSwitchAt: Date?
    private var agyLoginBaseline: Data?
    private var agyLoginBaselineEmail: String?
    private let agyRefreshInterval: () -> TimeInterval?
    private var lastAgyUsageFetch: [String: Date] = [:]
    private var fetchingAgyUsage = false

    init(paths: Paths = Paths(), effects: Effects = SystemEffects(), clock: @escaping () -> Date = Date.init,
         maintain: Bool = true, tool: Tool = .claude,
         agyRefreshInterval: @escaping () -> TimeInterval? = { QuotaRefresh.current.interval }) {
        self.paths = paths
        self.effects = effects
        self.clock = clock
        self.maintain = maintain
        self.tool = tool
        self.agyRefreshInterval = agyRefreshInterval
        ledger = Ledger(root: paths.projects)
        codexLedger = CodexLedger(root: paths.codexSessions)
        agyLedger = AgyLedger(roots: paths.agyBrains)
        if maintain {
            Hook.upgrade(paths)
            Zsh.upgrade(paths)
        }
        reload()
    }

    /// launchctl 的环境变量重启后就没了，App 启动时补上（Claude 与 Codex 都恢复）；没选过账号就不碰
    func restoreEnvironment() {
        let fm = FileManager.default
        if fm.fileExists(atPath: paths.current.path) {
            let dir = Self.resolvedCurrentDir(file: paths.current, in: paths.accounts)
            effects.setEnvironment(dir?.path, variable: "CLAUDE_CONFIG_DIR")
        }
        if fm.fileExists(atPath: paths.codexCurrent.path) {
            let dir = Self.resolvedCurrentDir(file: paths.codexCurrent, in: paths.codexAccounts)
            effects.setEnvironment(dir?.path, variable: "CODEX_HOME")
        }
    }

    private static func resolvedCurrentDir(file: URL, in accountsDir: URL) -> URL? {
        guard let text = try? String(contentsOf: file, encoding: .utf8) else { return nil }
        let path = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !path.isEmpty else { return nil }
        let target = URL(filePath: path).standardizedFileURL.path
        return Sharing.secondaryDirs(in: accountsDir).first { $0.standardizedFileURL.path == target }
    }

    var active: Account { accounts.first { $0.key == activeKey } ?? accounts[0] }

    /// 面板是否需要展示顶部的「接入」横幅：AGY 靠钥匙串快照切换，无需终端接入
    var needsIntegrationBanner: Bool {
        switch tool {
        case .claude: !integrated
        case .codex: !zshInstalled
        case .agy: false
        }
    }

    // MARK: 切换工具

    func selectTool(_ newTool: Tool) {
        guard newTool != tool else { return }
        tool = newTool
        totals = totalsByTool[newTool] ?? Ledger.Totals()
        reload()
    }

    // MARK: 读取

    /// 打开面板时调用：账号可能在终端里登录、退出过
    func reload() {
        zshInstalled = Zsh.installed(paths)
        integrated = zshInstalled && Hook.installed(paths)
        switch tool {
        case .claude: reloadClaude()
        case .codex: reloadCodex()
        case .agy: reloadAgy()
        }
        if maintain {
            let unwanted = BrowserData.collect(paths, keeping: removing)
            if !unwanted.isEmpty { effects.discard(unwanted) }
        }
        reloadUsage()
    }

    private func reloadClaude() {
        let scanned = scanClaudeAccounts()
        accounts = scanned.map(\.account)
        activeKey = readActiveDirectory(file: paths.current, envVar: "CLAUDE_CONFIG_DIR")
        guard maintain else { return }
        // 主配置读不了（不存在、损坏）就不同步，免得把副账号的 MCP 清空
        let servers = scanned.first?.json.map { $0["mcpServers"] as? [String: Any] ?? [:] }
        for entry in scanned where !entry.account.isPrimary && entry.account.signedIn {
            if let dir = entry.account.dir { try? Sharing.link(dir, to: paths.primary) }
            if let servers, let json = entry.json, let stamp = entry.stamp {
                Sharing.syncMCP(servers, to: entry.account.config(paths), loaded: (json, stamp))
            }
        }
        syncEmailChanges(for: .claude)
    }

    private func reloadCodex() {
        accounts = scanCodexAccounts()
        activeKey = readActiveDirectory(file: paths.codexCurrent, envVar: "CODEX_HOME")
        guard maintain else { return }
        for account in accounts where !account.isPrimary && account.signedIn {
            if let dir = account.dir { try? CodexSharing.link(dir, to: paths.codexPrimary) }
        }
        syncEmailChanges(for: .codex)
    }

    private func reloadAgy() {
        let secondaryKeys = AgyVault.secondaryKeys(in: paths.agyAccounts, excluding: removingKeys(for: .agy))
        let allKeys = [Account.primaryKey] + secondaryKeys
        activeKey = readActiveAgy(validKeys: Set(allKeys))

        // 通过 /usr/bin/security 静默读取活跃钥匙串：
        // 1. 首次自动导入本地快照；
        // 2. 若外部进程（旧 agy 会话 / 桌面端 / 其他换号工具）顶掉了活跃账号，自动把 activeKey 对齐到真实活跃槽位，
        //    并把刷新后的 token 存回它原本对应的槽位，绝不覆盖其他账号的快照。
        let live = pendingLogin?.tool != .agy ? AgyVault.readLive(from: effects.keychain) : nil
        if let live {
            if let liveEmail = CredentialInspector.extractEmail(from: live.data),
               let matchedKey = AgyVault.findSlot(email: liveEmail, in: allKeys, paths: paths) {
                if matchedKey != activeKey {
                    activeKey = matchedKey
                    if maintain {
                        _ = writeCurrent(matchedKey == Account.primaryKey ? "" : matchedKey, for: .agy)
                    }
                }
                if maintain { AgyVault.snapshot(live, for: matchedKey, in: paths) }
            } else if maintain, !AgyVault.hasBackup(activeKey, in: paths) {
                AgyVault.snapshot(live, for: activeKey, in: paths)
            }
        }

        accounts = allKeys.map { key in
            var account = Account(key: key, dir: nil)
            var meta = AgyVault.readMeta(key, in: paths)
            let isLiveHere = key == activeKey && live != nil
            let hasBackup = AgyVault.hasBackup(key, in: paths)
            if hasBackup || isLiveHere {
                let fallback = AgyVault.fallbackLabel(for: key)
                if meta?.email == nil || meta?.email == fallback {
                    let extracted = (isLiveHere ? live.flatMap { CredentialInspector.extractEmail(from: $0.data) } : nil)
                        ?? (hasBackup ? AgyVault.readBackup(key, in: paths).flatMap(CredentialInspector.extractEmail) : nil)
                    if let extracted {
                        var updated = meta ?? AgyVault.SlotMeta(key: key)
                        updated.email = extracted
                        if maintain { try? AgyVault.writeMeta(updated, in: paths) }
                        meta = updated
                    }
                }
                account.email = meta?.email ?? fallback
                account.plan = meta?.plan
            }
            return account
        }
        if maintain { syncEmailChanges(for: .agy) }
    }

    private func syncEmailChanges(for targetTool: Tool) {
        let liveScoped = Set(accounts.map { targetTool.scopedKey($0.key) })
        emails = emails.filter { key, _ in
            Tool.parseScopedKey(key).tool != targetTool || liveScoped.contains(key)
        }
        for account in accounts {
            let scoped = targetTool.scopedKey(account.key)
            if let old = emails[scoped], old != account.email {
                try? FileManager.default.removeItem(at: paths.usageFile(for: targetTool, key: account.key))
            }
            emails[scoped] = account.email
        }
    }

    private func removingKeys(for targetTool: Tool) -> Set<String> {
        Set(removing.compactMap { scoped in
            let parsed = Tool.parseScopedKey(scoped)
            return parsed.tool == targetTool ? parsed.key : nil
        })
    }

    /// ~/.config/kawari 变动时由目录监听调用：只响应外部对当前工具 current 文件的改动
    func reloadIfCurrentChanged() {
        let current = paths.current(for: tool)
        guard FileStamp.of(current) != lastCurrentStamp[tool] else { return }
        reload()
    }

    /// status line 写入新的额度时调用
    func reloadUsage() {
        limits = accounts.reduce(into: [:]) { limits, account in
            let file = paths.usageFile(for: tool, key: account.key)
            limits[account.key] = (try? Data(contentsOf: file)).flatMap(Limits.parse)
        }
        onChange()
    }

    /// 在后台增量统计，完成后通知界面
    func refreshTotals() {
        switch tool {
        case .claude:
            ledger.refresh(now: clock()) { totals in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.totalsByTool[.claude] = totals
                    guard self.tool == .claude, self.totals != totals else { return }
                    self.totals = totals
                    onChange()
                }
            }
        case .codex:
            codexLedger.refresh(now: clock()) { snapshot in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.totalsByTool[.codex] = snapshot.totals
                    var changed = false
                    if self.tool == .codex, self.totals != snapshot.totals {
                        self.totals = snapshot.totals
                        changed = true
                    }
                    // 仅接受切换时间之后的最新 rollout 额度，绝不把旧账号的历史额度误安到新切过来的账号头上
                    if self.tool == .codex, let fresh = snapshot.latestLimits {
                        let stamp = snapshot.latestTimestamp ?? .distantPast
                        let afterSwitch = self.codexSwitchAt.map { stamp >= $0 } ?? true
                        if afterSwitch, self.limits[self.activeKey] != fresh {
                            self.cacheLimits(fresh, for: .codex, key: self.activeKey)
                            self.limits[self.activeKey] = fresh
                            changed = true
                        }
                    }
                    if changed { onChange() }
                }
            }
        case .agy:
            agyLedger.refresh(now: clock()) { totals in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.totalsByTool[.agy] = totals
                    guard self.tool == .agy, self.totals != totals else { return }
                    self.totals = totals
                    onChange()
                }
            }
            refreshAgyUsageIfNeeded()
        }
    }

    private func refreshAgyUsageIfNeeded(force: Bool = false) {
        guard maintain, active.signedIn, !fetchingAgyUsage else { return }
        let targetKey = activeKey
        let now = clock()
        if !force {
            guard let cooldown = agyRefreshInterval() else { return }
            if let last = lastAgyUsageFetch[targetKey], now.timeIntervalSince(last) < cooldown { return }
        }
        fetchingAgyUsage = true
        lastAgyUsageFetch[targetKey] = now
        effects.fetchAgyUsage { [weak self] data in
            guard let self else { return }
            fetchingAgyUsage = false
            guard let data, let parsed = Limits.parse(data) else { return }
            cacheLimits(parsed, for: .agy, key: targetKey)
            guard self.tool == .agy, self.activeKey == targetKey, self.limits[targetKey] != parsed else { return }
            self.limits[targetKey] = parsed
            onChange()
        }
    }

    /// 用户手动触发立即刷新当前工具的额度（AGY 绕过自动刷新间隔限制，Codex 立即扫本地会话）
    func forceRefreshQuota() {
        switch tool {
        case .agy: refreshAgyUsageIfNeeded(force: true)
        case .codex: refreshTotals()
        case .claude: reloadUsage()
        }
    }

    private func cacheLimits(_ fresh: Limits, for targetTool: Tool, key: String) {
        guard maintain, let data = fresh.encode() else { return }
        try? FileManager.default.createDirectory(at: paths.usage, withIntermediateDirectories: true)
        try? data.write(to: paths.usageFile(for: targetTool, key: key), options: .atomic)
    }

    /// 账号按顺序标 A、B、C…，比首字母好认，也不会撞
    nonisolated static func letter(at index: Int) -> String {
        index < 26 ? String(UnicodeScalar(UInt8(65 + index))) : "#"
    }

    func letter(_ account: Account) -> String {
        Self.letter(at: accounts.firstIndex { $0.key == account.key } ?? 0)
    }

    /// 5 小时窗口的已用比例（0–1）；没有数据为 nil
    func fiveHour(_ account: Account) -> Double? {
        guard let limits = limits[account.key] else { return nil }
        return (limits.fiveHour?.used(at: clock()) ?? 0) / 100
    }

    private func scanClaudeAccounts() -> [(account: Account, json: [String: Any]?, stamp: FileStamp?)] {
        func make(_ key: String, _ dir: URL?) -> (Account, [String: Any]?, FileStamp?) {
            var account = Account(key: key, dir: dir)
            let config = account.config(paths)
            let stamp = FileStamp.of(config)
            let json = JSONFile.read(config)
            if let profile = json.flatMap(Profile.parse) {
                account.email = profile.email
                account.plan = profile.plan
            }
            return (account, json, stamp)
        }
        return [make(Account.primaryKey, nil)] + Sharing.secondaryDirs(in: paths.accounts, excluding: removingKeys(for: .claude))
            .map { make($0.lastPathComponent, $0) }
    }

    private func scanCodexAccounts() -> [Account] {
        func make(_ key: String, _ dir: URL?) -> Account {
            var account = Account(key: key, dir: dir)
            if let profile = CodexProfile.read(account.codexAuth(paths)) {
                account.email = profile.email
                account.plan = profile.plan
            }
            return account
        }
        return [make(Account.primaryKey, nil)] + Sharing.secondaryDirs(in: paths.codexAccounts, excluding: removingKeys(for: .codex))
            .map { make($0.lastPathComponent, $0) }
    }

    /// 指向的目录已经不在了（比如在访达里手动删掉），就把终端和 launchctl 也一起切回主账号，
    /// 否则工具会在原处建出一个空的未登录目录
    private func readActiveDirectory(file: URL, envVar: String) -> String {
        lastCurrentStamp[tool] = FileStamp.of(file)
        guard let text = try? String(contentsOf: file, encoding: .utf8) else { return Account.primaryKey }
        let path = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !path.isEmpty else { return Account.primaryKey }
        let dir = URL(filePath: path).standardizedFileURL.path
        if let account = accounts.first(where: { $0.dir?.standardizedFileURL.path == dir }) { return account.key }
        if maintain, writeCurrent("", for: tool) {
            effects.setEnvironment(nil, variable: envVar)
        }
        return Account.primaryKey
    }

    private func readActiveAgy(validKeys: Set<String>) -> String {
        lastCurrentStamp[.agy] = FileStamp.of(paths.agyCurrent)
        guard let text = try? String(contentsOf: paths.agyCurrent, encoding: .utf8) else { return Account.primaryKey }
        let key = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !key.isEmpty, validKeys.contains(key) { return key }
        if maintain, !key.isEmpty { _ = writeCurrent("", for: .agy) }
        return Account.primaryKey
    }

    @discardableResult
    private func writeCurrent(_ value: String, for targetTool: Tool) -> Bool {
        let file = paths.current(for: targetTool)
        do {
            try FileManager.default.createDirectory(at: paths.support, withIntermediateDirectories: true)
            try Data(value.utf8).write(to: file, options: .atomic)
        } catch {
            return false
        }
        lastCurrentStamp[targetTool] = FileStamp.of(file)
        return true
    }

    // MARK: 操作

    /// 切换账号：已打开的终端在下一条命令生效，之后打开的 App 也会使用它（AGY 直接替换钥匙串凭证）。正在运行的会话不受影响
    @discardableResult
    func activate(_ account: Account) -> Bool {
        guard account.signedIn else { login(account); return false }
        return setActive(account)
    }

    @discardableResult
    private func setActive(_ account: Account) -> Bool {
        switch tool {
        case .claude, .codex:
            guard account.key != activeKey else { return true }
            guard writeCurrent(account.dir?.path ?? "", for: tool) else { return false }
            activeKey = account.key
            if tool == .codex { codexSwitchAt = clock() }
            if let envVar = tool.envVar { effects.setEnvironment(account.dir?.path, variable: envVar) }
            onChange()
            return true
        case .agy:
            let live = AgyVault.readLive(from: effects.keychain)
            let liveEmail = live.flatMap { CredentialInspector.extractEmail(from: $0.data) }
            let targetMeta = AgyVault.readMeta(account.key, in: paths)
            // 只有当选中的就是当前账号，且活跃钥匙串存在且邮箱匹配时才跳过；被外部顶号或清空时允许重新写回
            if account.key == activeKey, live != nil {
                let emailMatches = liveEmail == nil || targetMeta?.email == nil
                    || liveEmail!.caseInsensitiveCompare(targetMeta!.email!) == .orderedSame
                if emailMatches { return true }
            }
            if let live {
                // 按邮箱匹配把刷新后的 token 存回它真正属于的槽位，绝不误覆盖别的槽位
                let allKeys = accounts.map(\.key)
                if let liveEmail, let owner = AgyVault.findSlot(email: liveEmail, in: allKeys, paths: paths) {
                    AgyVault.snapshot(live, for: owner, in: paths)
                } else if account.key != activeKey {
                    AgyVault.snapshot(live, for: activeKey, in: paths)
                }
            }
            guard let targetData = AgyVault.readBackup(account.key, in: paths) else { return false }
            guard AgyVault.writeLive(targetData, to: effects.keychain,
                                     service: targetMeta?.liveService, account: targetMeta?.liveAccount)
            else { return false }
            let value = account.key == Account.primaryKey ? "" : account.key
            guard writeCurrent(value, for: .agy) else { return false }
            if pendingLogin?.tool == .agy { stopLoginPoll() }
            activeKey = account.key
            onChange()
            refreshAgyUsageIfNeeded()
            return true
        }
    }

    /// 建好共用数据的新账号位，然后在终端里走官方登录
    func addAccount() throws {
        let fm = FileManager.default
        switch tool {
        case .claude:
            let key = Sharing.nextKey(in: paths.accounts, reserved: removingKeys(for: .claude).union(BrowserData.keys(paths, for: .claude)))
            let dir = paths.accounts.appending(path: key)
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            do {
                try Sharing.seed(paths.primary)
                try Sharing.link(dir, to: paths.primary)
                let config = dir.appending(path: ".claude.json")
                try JSONFile.write(Sharing.inheritedConfig(JSONFile.read(paths.primaryConfig) ?? [:]), to: config, permissions: 0o600)
            } catch {
                try? fm.removeItem(at: dir)
                throw error
            }
            accounts = scanClaudeAccounts().map(\.account)
            if let account = accounts.first(where: { $0.key == key }) { login(account) }

        case .codex:
            let key = Sharing.nextKey(in: paths.codexAccounts, reserved: removingKeys(for: .codex).union(BrowserData.keys(paths, for: .codex)))
            let dir = paths.codexAccounts.appending(path: key)
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            do {
                try CodexSharing.seed(paths.codexPrimary)
                try CodexSharing.link(dir, to: paths.codexPrimary)
            } catch {
                try? fm.removeItem(at: dir)
                throw error
            }
            accounts = scanCodexAccounts()
            if let account = accounts.first(where: { $0.key == key }) { login(account) }

        case .agy:
            let key = AgyVault.nextKey(in: paths, reserved: removingKeys(for: .agy).union(BrowserData.keys(paths, for: .agy)))
            try AgyVault.writeMeta(AgyVault.SlotMeta(key: key), in: paths)
            let newAccount = Account(key: key, dir: nil)
            accounts.append(newAccount)
            login(newAccount)
        }
    }

    func login(_ account: Account) {
        let currentTool = tool
        let scoped = currentTool.scopedKey(account.key)
        let file = paths.loginScript(for: currentTool, key: account.key)
        do {
            let fm = FileManager.default
            try fm.createDirectory(at: paths.support, withIntermediateDirectories: true)
            let opener = try effects.loginBrowser.map { try BrowserData.prepare($0, scoped, paths) }
            let script: String
            switch currentTool {
            case .claude:
                script = LoginScript.render(claude: ToolBinary.path(for: .claude) ?? "claude", dir: account.dir, email: account.email, opener: opener)
            case .codex:
                script = LoginScript.renderCodex(codex: ToolBinary.path(for: .codex) ?? "codex", dir: account.dir, opener: opener)
            case .agy:
                // 备份当前活跃凭证后清空活跃条目，让 agy 走官方 OAuth 登录新账号
                let live = AgyVault.readLive(from: effects.keychain)
                if let live {
                    let owner = CredentialInspector.extractEmail(from: live.data)
                        .flatMap { AgyVault.findSlot(email: $0, in: accounts.map(\.key), paths: paths) } ?? activeKey
                    AgyVault.snapshot(live, for: owner, in: paths)
                }
                agyLoginBaseline = live?.data
                agyLoginBaselineEmail = live.flatMap { CredentialInspector.extractEmail(from: $0.data) }
                AgyVault.clearLive(in: effects.keychain)
                script = LoginScript.renderAgy(agy: ToolBinary.path(for: .agy) ?? "agy", opener: opener)
            }
            try Data(script.utf8).write(to: file, options: .atomic)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        } catch {
            return
        }
        effects.open(file)
        guard !account.signedIn || currentTool == .agy else { return }
        stopLoginPoll()
        pendingLogin = (currentTool, account.key)
        onChange()
        watchLogin(account, tool: currentTool)
    }

    /// 取消正在等待终端完成的登录；若是 AGY 则立即把原账号恢复回活跃钥匙串
    func cancelLogin() {
        guard let pending = pendingLogin else { return }
        stopLoginPoll()
        if pending.tool == .agy { restoreAgyLiveIfEmpty() }
        reload()
    }

    private func stopLoginPoll() {
        loginPoll?.invalidate()
        loginPoll = nil
        pendingLogin = nil
        agyLoginBaseline = nil
        agyLoginBaselineEmail = nil
    }

    /// 若 AGY 登录被取消或超时且活跃钥匙串仍为空，把当前 activeKey 的备份写回，免得用户被意外登出
    private func restoreAgyLiveIfEmpty() {
        guard AgyVault.readLive(from: effects.keychain) == nil,
              let backup = AgyVault.readBackup(activeKey, in: paths)
        else { return }
        let meta = AgyVault.readMeta(activeKey, in: paths)
        _ = AgyVault.writeLive(backup, to: effects.keychain, service: meta?.liveService, account: meta?.liveAccount)
    }

    /// 等新账号在终端里登录完成，最多 10 分钟
    private func watchLogin(_ account: Account, tool targetTool: Tool) {
        let deadline = clock() + 600
        loginPoll = .onMain(after: 2, every: 2, tolerance: 0.5) { [weak self] in
            guard let self else { return }
            let done: Bool
            switch targetTool {
            case .claude:
                done = Profile.read(account.config(paths)) != nil
            case .codex:
                done = CodexProfile.read(account.codexAuth(paths)) != nil
            case .agy:
                if let live = AgyVault.readLive(from: effects.keychain), live.data != agyLoginBaseline {
                    let liveEmail = CredentialInspector.extractEmail(from: live.data)
                    // 新增空槽位等待登录时，若旧活跃账号的后台进程顺手刷新了 token，忽略它免得误认成新账号
                    let isStaleRefresh = !account.signedIn
                        && liveEmail != nil
                        && agyLoginBaselineEmail != nil
                        && liveEmail!.caseInsensitiveCompare(agyLoginBaselineEmail!) == .orderedSame
                    if !isStaleRefresh {
                        AgyVault.snapshot(live, for: account.key, in: paths, allowEmailChange: true)
                        _ = writeCurrent(account.key == Account.primaryKey ? "" : account.key, for: .agy)
                        done = true
                    } else {
                        done = false
                    }
                } else {
                    done = false
                }
            }
            guard done || clock() > deadline else { return }
            if targetTool == .agy, !done { restoreAgyLiveIfEmpty() }
            stopLoginPoll()
            reload()
            if targetTool == .agy, done, self.tool == .agy {
                lastAgyUsageFetch.removeValue(forKey: account.key)
                refreshAgyUsageIfNeeded(force: true)
            }
        }
    }

    /// 退出登录并把目录移到废纸篓（AGY 则删除本地凭证快照与元信息）。
    /// 退出登录失败时保留目录（否则钥匙串里会留下凭证），回调 false；force 跳过退出登录
    func remove(_ account: Account, force: Bool = false, then done: @escaping @MainActor (Bool) -> Void = { _ in }) {
        let currentTool = tool
        let scoped = currentTool.scopedKey(account.key)
        guard !removing.contains(scoped) else { return }

        if currentTool == .agy {
            guard account.key != Account.primaryKey else { return }
            if activeKey == account.key {
                if let primary = accounts.first, !setActive(primary) {
                    AgyVault.clearLive(in: effects.keychain)
                    _ = writeCurrent("", for: .agy)
                    activeKey = Account.primaryKey
                }
            }
            if pendingLogin?.tool == .agy, pendingLogin?.key == account.key {
                stopLoginPoll()
                restoreAgyLiveIfEmpty()
            }
            lastAgyUsageFetch.removeValue(forKey: account.key)
            AgyVault.deleteBackup(account.key, in: paths)
            try? FileManager.default.removeItem(at: AgyVault.metaURL(account.key, in: paths))
            try? FileManager.default.removeItem(at: paths.usageFile(for: .agy, key: account.key))
            try? FileManager.default.removeItem(at: paths.loginScript(for: .agy, key: account.key))
            try? FileManager.default.removeItem(at: paths.browserOpener(for: .agy, key: account.key))
            reload()
            done(true)
            return
        }

        let parentDir = currentTool == .claude ? paths.accounts : paths.codexAccounts
        guard let dir = account.dir,
              dir.deletingLastPathComponent().standardizedFileURL == parentDir.standardizedFileURL
        else { return }
        removing.insert(scoped)
        accounts.removeAll { $0.key == account.key }
        if pendingLogin?.tool == currentTool, pendingLogin?.key == account.key {
            stopLoginPoll()
        }
        onChange()
        let usage = paths.usageFile(for: currentTool, key: account.key)
        let script = paths.loginScript(for: currentTool, key: account.key)
        let opener = paths.browserOpener(for: currentTool, key: account.key)
        let completion: @MainActor @Sendable (Bool) -> Void = { [weak self] removed in
            guard let self else { return done(removed) }
            removing.remove(scoped)
            if removed {
                if self.tool == currentTool, activeKey == account.key {
                    setActive(accounts[0])
                } else if self.tool != currentTool {
                    // 后台移除期间用户切到了别的工具：若被删的是原工具的当前账号，清掉它的 current 指针
                    let file = paths.current(for: currentTool)
                    if let current = try? String(contentsOf: file, encoding: .utf8),
                       URL(filePath: current.trimmingCharacters(in: .whitespacesAndNewlines)).standardizedFileURL == dir.standardizedFileURL {
                        _ = writeCurrent("", for: currentTool)
                        if let envVar = currentTool.envVar { effects.setEnvironment(nil, variable: envVar) }
                    }
                }
                try? FileManager.default.removeItem(at: usage)
                try? FileManager.default.removeItem(at: script)
                try? FileManager.default.removeItem(at: opener)
            }
            reload()
            done(removed)
        }
        if currentTool == .claude {
            effects.remove(dir, logout: !force, then: completion)
        } else {
            effects.removeCodex(dir, logout: !force, then: completion)
        }
    }

    func setIntegrated(_ on: Bool) throws {
        defer {
            zshInstalled = Zsh.installed(paths)
            integrated = zshInstalled && Hook.installed(paths)
            onChange()
        }
        if on { try Integration.install(paths) } else { try Integration.uninstall(paths) }
    }

    /// 当前账号下一次有窗口重置的时间
    func nextReset() -> Date? { limits[activeKey]?.nextReset(after: clock()) }

    var now: Date { clock() }
}

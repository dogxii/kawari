import AppKit
import Foundation
import SQLite3
import Testing
@testable import Kawari

/// 一个临时的家目录，测试结束即删
final class Sandbox {
    let home: URL
    var paths: Paths { Paths(home: home) }

    init() {
        home = FileManager.default.temporaryDirectory
            .appending(path: "kawari-\(UUID().uuidString)").resolvingSymlinksInPath()
        try! FileManager.default.createDirectory(at: home.appending(path: ".claude/projects"), withIntermediateDirectories: true)
    }

    deinit { try? FileManager.default.removeItem(at: home) }

    func write(_ text: String, _ path: String) {
        let url = home.appending(path: path)
        try! FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try! Data(text.utf8).write(to: url)
    }

    func read(_ path: String) -> String? { try? String(contentsOf: home.appending(path: path), encoding: .utf8) }

    func signIn(_ config: String, _ email: String, type: String = "claude_max", tier: String = "default_claude_max_20x") {
        write(#"{"oauthAccount":{"emailAddress":"\#(email)","organizationType":"\#(type)","organizationRateLimitTier":"\#(tier)"},"theme":"dark","mcpServers":{"a":{"command":"x"}}}"#, config)
    }

    /// 运行 shell 命令，HOME 指向沙盒
    @discardableResult
    func sh(_ command: String, input: String = "", env: [String: String] = [:]) -> String {
        let process = Process()
        process.executableURL = URL(filePath: "/bin/sh")
        process.arguments = ["-c", command]
        process.environment = ["HOME": home.path, "PATH": "/usr/bin:/bin"].merging(env) { $1 }
        let stdin = Pipe(), stdout = Pipe()
        process.standardInput = stdin
        process.standardOutput = stdout
        try! process.run()
        stdin.fileHandleForWriting.write(Data(input.utf8))
        try! stdin.fileHandleForWriting.close()
        process.waitUntilExit()
        return String(data: stdout.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)!
    }
}

/// 内存钥匙串替身：测试中完全隔离，绝不读写系统钥匙串
final class MemoryKeychain: KeychainStore, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String: Data] = [:]
    private var _reads = 0
    private var _writes = 0
    var readCount: Int { lock.withLock { _reads } }
    var writeCount: Int { lock.withLock { _writes } }

    private func id(_ service: String, _ account: String) -> String { "\(service)::\(account)" }

    func read(service: String, account: String) -> Data? {
        lock.withLock {
            _reads += 1
            return storage[id(service, account)]
        }
    }

    func write(_ data: Data, service: String, account: String) -> Bool {
        lock.withLock {
            storage[id(service, account)] = data
            _writes += 1
        }
        return true
    }

    func delete(service: String, account: String) -> Bool {
        lock.withLock { _ = storage.removeValue(forKey: id(service, account)) }
        return true
    }
}

@MainActor
final class RecordingEffects: Effects {
    var environment: [String?] = []
    var envWrites: [(variable: String, value: String?)] = []
    var opened: [URL] = []
    var removed: [URL] = []
    /// 模拟退出登录失败（比如找不到 claude）
    var logoutFails = false
    var loginBrowser: String?
    var agyUsageData: Data?
    var agyUsageFetches = 0
    let memoryKeychain = MemoryKeychain()
    var keychain: KeychainStore { memoryKeychain }
    /// 模拟后台移除还没结束：回调留到测试手动调用
    var holdRemoval = false
    var heldRemoval: (@MainActor @Sendable (Bool) -> Void)?

    func fetchAgyUsage(_ done: @escaping @MainActor @Sendable (Data?) -> Void) {
        agyUsageFetches += 1
        done(agyUsageData)
    }

    func setEnvironment(_ dir: String?, variable: String) {
        envWrites.append((variable, dir))
        if variable == "CLAUDE_CONFIG_DIR" { environment.append(dir) }
    }
    func open(_ script: URL) { opened.append(script) }
    /// 模拟后台删除排着队：先记下，由测试决定何时执行
    var holdDiscard = false
    var heldDiscards: [URL] = []
    func discard(_ items: [URL]) {
        if holdDiscard { return heldDiscards += items }
        for item in items { try? FileManager.default.removeItem(at: item) }
    }
    func remove(_ dir: URL, logout: Bool, then done: @escaping @MainActor @Sendable (Bool) -> Void) {
        if logout && logoutFails { return done(false) }
        if holdRemoval {
            removed.append(dir)
            heldRemoval = done
            return
        }
        removed.append(dir)
        done(true)
    }
}

// MARK: - 账号

@MainActor
struct AccountTests {
    let box = Sandbox()
    let effects = RecordingEffects()

    @Test func planLabels() {
        #expect(Profile.plan(["organizationType": "claude_max", "userRateLimitTier": "default_claude_max_5x"]) == "Max 5x")
        #expect(Profile.plan(["organizationType": "claude_max", "organizationRateLimitTier": "default_claude_max_20x"]) == "Max 20x")
        #expect(Profile.plan(["organizationType": "claude_pro"]) == "Pro")
        #expect(Profile.plan(["organizationType": "something_new"]) == nil)
    }

    @Test func primaryAlwaysFirst() {
        box.signIn(".claude.json", "me@home.com", type: "claude_pro")
        let kawari = Kawari(paths: box.paths, effects: effects)
        #expect(kawari.accounts.count == 1)
        #expect(kawari.active.email == "me@home.com")
        #expect(kawari.active.plan == "Pro")
        kawari.restoreEnvironment()
        #expect(effects.environment.isEmpty)  // 没选过账号，不碰 launchctl
        box.write("", ".config/kawari/current")
        let reopened = Kawari(paths: box.paths, effects: effects)
        #expect(reopened.activeKey == "default" && effects.environment.isEmpty)  // 命令行也会创建 Kawari：只读不碰 launchctl
        reopened.restoreEnvironment()
        #expect(effects.environment == [nil])  // 选过之后，App 启动时补上
    }

    @Test func addAccountSharesEverythingButIdentity() throws {
        box.signIn(".claude.json", "me@home.com")
        box.write("{}", ".claude/settings.json")
        box.write("secret", ".claude/.credentials.json")
        let kawari = Kawari(paths: box.paths, effects: effects)
        try kawari.addAccount()

        let dir = box.home.appending(path: ".claude-accounts/2")
        let fm = FileManager.default
        #expect(try fm.destinationOfSymbolicLink(atPath: dir.appending(path: "projects").path)
            == box.home.appending(path: ".claude/projects").path)
        #expect((try? fm.destinationOfSymbolicLink(atPath: dir.appending(path: "settings.json").path)) != nil)
        #expect((try? fm.destinationOfSymbolicLink(atPath: dir.appending(path: "history.jsonl").path)) != nil)
        #expect(!fm.fileExists(atPath: dir.appending(path: ".credentials.json").path))

        // 继承引导状态与 MCP，但不带登录身份
        let config = try #require(JSONFile.read(dir.appending(path: ".claude.json")))
        #expect(config["oauthAccount"] == nil)
        #expect(config["theme"] as? String == "dark")
        #expect(config["mcpServers"] != nil)

        // 在终端里登录这个目录
        let script = try #require(box.read(".config/kawari/login-2.command"))
        #expect(script.contains("export CLAUDE_CONFIG_DIR='") && script.contains("/.claude-accounts/2'"))
        #expect(script.contains("auth login"))
        #expect(effects.opened.count == 1)
        #expect(kawari.pending == "2")

        // 第二个账号编号顺延
        try kawari.addAccount()
        #expect(kawari.accounts.map(\.key) == ["default", "2", "3"])
    }

    @Test func linkingNeverOverwrites() throws {
        box.write("{}", ".claude/settings.json")
        box.write("mine", ".claude-accounts/2/settings.json")
        try Sharing.link(box.home.appending(path: ".claude-accounts/2"), to: box.paths.primary)
        #expect(box.read(".claude-accounts/2/settings.json") == "mine")
    }

    @Test func switchingWritesPointerAndEnvironment() {
        box.signIn(".claude.json", "me@home.com")
        box.signIn(".claude-accounts/2/.claude.json", "me@work.com")
        let kawari = Kawari(paths: box.paths, effects: effects)
        let work = kawari.accounts[1]
        var changes = 0
        kawari.onChange = { changes += 1 }

        kawari.activate(work)
        #expect(kawari.activeKey == "2")
        #expect(box.read(".config/kawari/current") == work.dir!.path)
        #expect(effects.environment.last == work.dir!.path)
        #expect(changes == 1)

        // 重新读取后仍是它；切回主账号写空，表示不设 CLAUDE_CONFIG_DIR
        let reopened = Kawari(paths: box.paths, effects: effects)
        #expect(reopened.activeKey == "2")
        reopened.activate(reopened.accounts[0])
        #expect(box.read(".config/kawari/current") == "")
        #expect(effects.environment.last == .some(nil))
    }

    @Test func signedOutAccountOpensLoginInsteadOfSwitching() {
        box.write("{}", ".claude-accounts/2/.claude.json")
        let kawari = Kawari(paths: box.paths, effects: effects)
        kawari.activate(kawari.accounts[1])
        #expect(kawari.activeKey == "default")
        #expect(effects.opened.count == 1)
    }

    @Test func removeOnlyTouchesAccountDirectories() {
        box.signIn(".claude-accounts/2/.claude.json", "me@work.com")
        let kawari = Kawari(paths: box.paths, effects: effects)
        kawari.activate(kawari.accounts[1])
        kawari.remove(kawari.accounts[0])  // 主账号不能移除
        #expect(effects.removed.isEmpty)
        kawari.remove(kawari.accounts[1])
        #expect(effects.removed.map { $0.resolvingSymlinksInPath().path } == [box.home.appending(path: ".claude-accounts/2").path])
        #expect(kawari.activeKey == "default")
    }

    @Test func failedLogoutKeepsAccount() {
        box.signIn(".claude-accounts/2/.claude.json", "me@work.com")
        effects.logoutFails = true
        let kawari = Kawari(paths: box.paths, effects: effects)
        var result: Bool?
        kawari.remove(kawari.accounts[1]) { result = $0 }
        #expect(result == false)
        #expect(effects.removed.isEmpty)
        #expect(kawari.accounts.map(\.key) == ["default", "2"])
        kawari.remove(kawari.accounts[1], force: true) { result = $0 }
        #expect(result == true && effects.removed.count == 1)
    }

    @Test func deletedActiveDirectoryResetsPointer() throws {
        box.signIn(".claude-accounts/2/.claude.json", "me@work.com")
        let kawari = Kawari(paths: box.paths, effects: effects)
        kawari.activate(kawari.accounts[1])
        try FileManager.default.removeItem(at: box.home.appending(path: ".claude-accounts/2"))  // 在访达里手动删掉
        kawari.reload()
        #expect(kawari.activeKey == "default")
        #expect(box.read(".config/kawari/current") == "")  // 终端不再指向已删除的目录
        #expect(effects.environment.last == .some(nil))
    }

    @Test func reservedDirectoryNameIsIgnored() {
        box.signIn(".claude-accounts/default/.claude.json", "me@work.com")
        let kawari = Kawari(paths: box.paths, effects: effects)
        #expect(kawari.accounts.map(\.key) == ["default"])
    }

    @Test func unreadablePrimaryConfigKeepsMCP() {
        box.write("{ broken", ".claude.json")
        box.write(#"{"oauthAccount":{"emailAddress":"me@work.com"},"mcpServers":{"b":{"command":"y"}}}"#, ".claude-accounts/2/.claude.json")
        _ = Kawari(paths: box.paths, effects: effects)
        let config = JSONFile.read(box.home.appending(path: ".claude-accounts/2/.claude.json"))
        #expect((config?["mcpServers"] as? [String: Any])?["b"] != nil)
    }

    @Test func newIdentityDropsOldUsage() {
        box.signIn(".claude-accounts/2/.claude.json", "me@work.com")
        box.write("{}", ".config/kawari/usage/2.json")
        let kawari = Kawari(paths: box.paths, effects: effects)
        kawari.reload()
        #expect(box.read(".config/kawari/usage/2.json") == "{}")  // 同一身份：保留
        box.signIn(".claude-accounts/2/.claude.json", "other@work.com")
        kawari.reload()
        #expect(box.read(".config/kawari/usage/2.json") == nil)
    }

    @Test func mcpServersFollowPrimary() {
        box.signIn(".claude.json", "me@home.com")
        box.write(#"{"oauthAccount":{"emailAddress":"me@work.com"},"mcpServers":{}}"#, ".claude-accounts/2/.claude.json")
        _ = Kawari(paths: box.paths, effects: effects)
        let config = JSONFile.read(box.home.appending(path: ".claude-accounts/2/.claude.json"))
        #expect((config?["mcpServers"] as? [String: Any])?["a"] != nil)
        #expect((config?["oauthAccount"] as? [String: Any])?["emailAddress"] as? String == "me@work.com")
    }

    @Test func syncMCPSkipsWhenFileChangedConcurrently() throws {
        let config = box.home.appending(path: ".claude-accounts/2/.claude.json")
        box.write(#"{"oauthAccount":{"emailAddress":"me@work.com"},"mcpServers":{}}"#, ".claude-accounts/2/.claude.json")
        let before = try #require(FileStamp.of(config))
        let loaded = try #require(JSONFile.read(config))
        // 模拟 Claude Code 在同步前原子重写了该文件
        try Data(#"{"oauthAccount":{"emailAddress":"me@work.com"},"mcpServers":{"fresh":{"command":"z"}}}"#.utf8)
            .write(to: config, options: .atomic)
        Sharing.syncMCP(["a": ["command": "x"]], to: config, loaded: (loaded, before))
        let after = try #require(JSONFile.read(config)?["mcpServers"] as? [String: Any])
        #expect(after["fresh"] != nil && after["a"] == nil)
    }

    @Test func failedLogoutOfActiveAccountKeepsActiveSelection() {
        box.signIn(".claude.json", "me@home.com")
        box.signIn(".claude-accounts/2/.claude.json", "me@work.com")
        effects.logoutFails = true
        let kawari = Kawari(paths: box.paths, effects: effects)
        kawari.activate(kawari.accounts[1])
        #expect(kawari.activeKey == "2")
        var result: Bool?
        kawari.remove(kawari.accounts[1]) { result = $0 }
        #expect(result == false)
        #expect(kawari.activeKey == "2")
        #expect(box.read(".config/kawari/current") == kawari.accounts[1].dir!.path)
    }

    @Test func readOnlyModeHasNoSideEffects() throws {
        box.signIn(".claude.json", "me@home.com")
        box.write(#"{"oauthAccount":{"emailAddress":"me@work.com"},"mcpServers":{}}"#, ".claude-accounts/2/.claude.json")
        box.write("#!/bin/sh\nold\n", ".config/kawari/statusline.sh")
        let orphan = box.paths.browserData("com.google.Chrome", "9")
        try FileManager.default.createDirectory(at: orphan, withIntermediateDirectories: true)

        let kawari = Kawari(paths: box.paths, effects: effects, maintain: false)
        #expect(kawari.accounts.count == 2)
        #expect(box.read(".config/kawari/statusline.sh") == "#!/bin/sh\nold\n")
        #expect((JSONFile.read(box.home.appending(path: ".claude-accounts/2/.claude.json"))?["mcpServers"] as? [String: Any])?.isEmpty == true)
        #expect(FileManager.default.fileExists(atPath: orphan.path))
    }

    @Test func reloadIfCurrentChangedIgnoresSelfWrites() {
        box.signIn(".claude.json", "me@home.com")
        box.signIn(".claude-accounts/2/.claude.json", "me@work.com")
        let kawari = Kawari(paths: box.paths, effects: effects)
        kawari.activate(kawari.accounts[1])
        var changes = 0
        kawari.onChange = { changes += 1 }
        // 自己写入的 current 不应再触发一次全量重载
        kawari.reloadIfCurrentChanged()
        #expect(changes == 0)
        // 外部改写 current 后应立即重载
        try! Data().write(to: box.paths.current, options: .atomic)
        kawari.reloadIfCurrentChanged()
        #expect(changes == 1 && kawari.activeKey == "default")
    }
}

// MARK: - 命令行

@MainActor
struct CLITests {
    let box = Sandbox()
    let effects = RecordingEffects()

    func run(_ args: String..., kawari: Kawari) -> (code: Int32, out: [String], err: [String]) {
        var out: [String] = [], err: [String] = []
        let code = CLI.run(args, kawari, out: { out.append($0) }, err: { err.append($0) })
        return (code, out, err)
    }

    func scene() -> Kawari {
        box.signIn(".claude.json", "me@home.com")
        box.signIn(".claude-accounts/2/.claude.json", "work@co.com", type: "claude_pro")
        box.write("{}", ".claude-accounts/3/.claude.json")
        let reset = Int(Date().timeIntervalSince1970) + 4800
        box.write(#"{"rate_limits":{"five_hour":{"used_percentage":62,"resets_at":\#(reset)},"seven_day":{"used_percentage":23,"resets_at":\#(reset)}}}"#,
                  ".config/kawari/usage/default.json")
        return Kawari(paths: box.paths, effects: effects)
    }

    @Test func listsAccountsWithLimits() {
        let result = run(kawari: scene())
        #expect(result.code == 0 && result.out.count == 3)
        #expect(result.out[0].hasPrefix("* A  me@home.com ") && result.out[0].contains("5h  62%  7d  23%"))
        #expect(result.out[1].hasPrefix("  B  work@co.com ") && result.out[1].contains("Pro") && result.out[1].contains("—"))
        #expect(result.out[2].hasPrefix("  C  "))
    }

    @Test func switchesByLetterNumberOrEmail() {
        let kawari = scene()
        #expect(run("use", "b", kawari: kawari).code == 0 && kawari.activeKey == "2")
        #expect(box.read(".config/kawari/current") == kawari.accounts[1].dir!.path)
        #expect(run("use", "1", kawari: kawari).code == 0 && kawari.activeKey == "default")
        #expect(run("use", "WORK", kawari: kawari).code == 0 && kawari.activeKey == "2")
        #expect(run("status", kawari: kawari).out == ["B"])  // 没有额度数据时只有字母
    }

    @Test func runLaunchesClaudeWithoutSwitching() {
        let kawari = scene()
        var launched: [(dir: URL?, args: [String])] = []
        func run(_ args: String...) -> Int32 {
            CLI.run(args, kawari, out: { _ in }, err: { _ in }) { launched.append(($0, $1)); return EACCES }
        }
        #expect(run("run", "b", "--resume") == 126)  // 启动失败如实报告
        _ = run("run", "a", "--", "-p", "hi")  // 主账号不设 CLAUDE_CONFIG_DIR；-- 之后原样交给 claude
        #expect(launched.map(\.dir) == [kawari.accounts[1].dir, nil])
        #expect(launched.map(\.args) == [["--resume"], ["-p", "hi"]])
        #expect(kawari.activeKey == "default" && box.read(".config/kawari/current") == nil)
        #expect(run("run", "c") == 1 && run("run") == 64 && launched.count == 2)  // 未登录或没给账号：不启动
    }

    @Test func fullEmailWinsAndAmbiguousPrefixIsRefused() {
        box.signIn(".claude.json", "me@co.com.cn")
        box.signIn(".claude-accounts/2/.claude.json", "me@co.com")
        let kawari = Kawari(paths: box.paths, effects: effects)
        #expect(run("use", "me@co.com", kawari: kawari).code == 0 && kawari.activeKey == "2")
        #expect(run("use", "me@co", kawari: kawari).code == 1 && kawari.activeKey == "2")
    }

    @Test func refusesUnknownOrSignedOut() {
        let kawari = scene()
        #expect(run("use", "z", kawari: kawari).code == 1)
        #expect(run("use", "c", kawari: kawari).code == 1)  // 未登录：不切换，也不打开终端
        #expect(kawari.activeKey == "default" && effects.opened.isEmpty)
        #expect(run("use", kawari: kawari).code == 64)
        #expect(run("nope", kawari: kawari).code == 64)
        #expect(run("status", kawari: kawari).out == ["A 62%"])
    }

    @Test func quickStatusWorksWithoutParsingConfigs() {
        box.write("{ broken", ".claude.json")
        box.write("{ broken", ".claude-accounts/2/.claude.json")
        let now = Date(timeIntervalSince1970: 1_900_000_000)
        let reset = Int(now.timeIntervalSince1970) + 3600
        box.write(#"{"rate_limits":{"five_hour":{"used_percentage":42,"resets_at":\#(reset)}}}"#,
                  ".config/kawari/usage/2.json")
        #expect(CLI.quickStatus(paths: box.paths, clock: { now }) == "A")
        box.write(box.home.appending(path: ".claude-accounts/2").path, ".config/kawari/current")
        #expect(CLI.quickStatus(paths: box.paths, clock: { now }) == "B 42%")
        #expect(CLI.quickStatus(paths: box.paths, clock: { now + 3601 }) == "B 0%")
    }
}

// MARK: - 接入

@MainActor
struct IntegrationTests {
    let box = Sandbox()

    @Test func hookKeepsAndRestoresOriginalStatusLine() throws {
        box.write(#"{"model":"opus","statusLine":{"type":"command","command":"echo hi","padding":2}}"#, ".claude/settings.json")
        try Hook.install(box.paths)
        #expect(Hook.installed(box.paths))
        var line = try #require(JSONFile.read(box.paths.settings)?["statusLine"] as? [String: Any])
        #expect(line["command"] as? String == Hook.command)
        #expect(line["padding"] as? Int == 2)
        #expect(box.read(".config/kawari/statusline-original.sh") == "echo hi")

        try Hook.install(box.paths)  // 再装一次不会把自己当成原来的
        #expect(box.read(".config/kawari/statusline-original.sh") == "echo hi")

        try Hook.uninstall(box.paths)
        line = try #require(JSONFile.read(box.paths.settings)?["statusLine"] as? [String: Any])
        #expect(line["command"] as? String == "echo hi")
        #expect(JSONFile.read(box.paths.settings)?["model"] as? String == "opus")
    }

    @Test func hookWithoutOriginalRemovesStatusLine() throws {
        try Hook.install(box.paths)
        try Hook.uninstall(box.paths)
        #expect(JSONFile.read(box.paths.settings)?["statusLine"] == nil)
    }

    @Test func reinstallForgetsStaleOriginal() throws {
        box.write(#"{"statusLine":{"type":"command","command":"echo hi"}}"#, ".claude/settings.json")
        try Hook.install(box.paths)
        try Hook.uninstall(box.paths)
        box.write("{}", ".claude/settings.json")  // 用户自己去掉了 status line
        box.write("echo hi", ".config/kawari/statusline-original.sh")  // 假设旧备份还在
        try Hook.install(box.paths)
        try Hook.uninstall(box.paths)
        #expect(JSONFile.read(box.paths.settings)?["statusLine"] == nil)
    }

    @Test func installCreatesClaudeDirectory() throws {
        try FileManager.default.removeItem(at: box.paths.primary)
        try Integration.install(box.paths)
        #expect(Integration.installed(box.paths))
    }

    @Test func unreadableZshrcIsLeftAlone() throws {
        let bytes = Data([0x65, 0x63, 0x68, 0x6F, 0x20, 0xFF, 0xFE, 0x0A])  // 不是 UTF-8
        try bytes.write(to: box.paths.zshrc)
        #expect(throws: (any Error).self) { try Integration.install(box.paths) }
        #expect(try Data(contentsOf: box.paths.zshrc) == bytes)
        #expect(!Hook.installed(box.paths))  // 已装上的 status line 被撤回
    }

    @Test func oldZshSnippetIsUpgraded() throws {
        box.write("export A=1\n\n" + Zsh.snippet.replacingOccurrences(of: "preexec", with: "precmd") + "export B=2\n", ".zshrc")
        Zsh.upgrade(box.paths)
        #expect(box.read(".zshrc") == "export A=1\n\n" + Zsh.snippet + "export B=2\n")
    }

    @Test func invalidSettingsAreLeftAlone() {
        box.write("{ not json", ".claude/settings.json")
        #expect(throws: (any Error).self) { try Hook.install(box.paths) }
        #expect(box.read(".claude/settings.json") == "{ not json")
    }

    @Test func hookRecordsUsagePerAccountAndForwards() throws {
        try Hook.install(box.paths)
        box.write(#"printf 'orig:'; cat"#, ".config/kawari/statusline-original.sh")
        let input = #"{"session_id":"abc-123","rate_limits":{"five_hour":{"used_percentage":42.5,"resets_at":1900000000}}}"#
        let hook = box.paths.hook.path

        let out = box.sh(hook.shellQuoted, input: input, env: ["CLAUDE_CONFIG_DIR": box.home.path + "/.claude-accounts/2/"])
        #expect(out == "orig:" + input)
        #expect(box.read(".config/kawari/usage/2.json") == input)

        // 主账号；没有 rate_limits（如 API key 登录）时不写文件，原来的 status line 照常显示
        let plain = #"{"session_id":"def"}"#
        #expect(box.sh(hook.shellQuoted, input: plain) == "orig:" + plain)
        #expect(box.read(".config/kawari/usage/default.json") == nil)
        box.sh(hook.shellQuoted, input: input)
        #expect(box.read(".config/kawari/usage/default.json") == input)

        // 字节原样转发：依赖末尾换行的 `read` 也能读到
        box.write(#"read -r line && printf 'got:%s' "$line""#, ".config/kawari/statusline-original.sh")
        #expect(box.sh(hook.shellQuoted, input: plain + "\n") == "got:" + plain)
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: box.paths.usage.path).filter { $0.hasPrefix(".") }
        #expect(leftovers.isEmpty)
    }

    @Test func oldHookIsUpgraded() throws {
        try Hook.install(box.paths)
        box.write("#!/bin/sh\nold\n", ".config/kawari/statusline.sh")
        box.write("", ".config/kawari/usage/default/session-mark")
        box.write("{}", ".config/kawari/usage/default.json")
        Hook.upgrade(box.paths)
        #expect(box.read(".config/kawari/statusline.sh") == Hook.script)
        #expect(box.read(".config/kawari/usage/default/session-mark") == nil)
        #expect(box.read(".config/kawari/usage/default.json") == "{}")
    }

    @Test func usageFlowsIntoKawari() throws {
        box.signIn(".claude.json", "me@home.com")
        try Hook.install(box.paths)
        let now = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded())
        let reset = Int(now.timeIntervalSince1970) + 3600
        let input = #"{"session_id":"s1","rate_limits":{"five_hour":{"used_percentage":62,"resets_at":\#(reset)},"seven_day":{"used_percentage":23,"resets_at":\#(reset + 86400)}}}"#
        box.sh(box.paths.hook.path.shellQuoted, input: input)

        var clock = now
        let kawari = Kawari(paths: box.paths, effects: RecordingEffects(), clock: { clock })
        let limits = try #require(kawari.limits["default"])
        #expect(limits.fiveHour?.used == 62)
        #expect(kawari.fiveHour(kawari.active) == 0.62)
        #expect(kawari.nextReset() == now + 3600)

        clock = now + 3601  // 过了重置时间，不用新数据也知道已经清零
        #expect(kawari.fiveHour(kawari.active) == 0)
        #expect(limits.sevenDay?.used(at: clock) == 23)
    }

    @Test func zshSnippetIsIdempotentAndRemovable() throws {
        box.write("export A=1\n", ".zshrc")
        try Zsh.install(box.paths)
        try Zsh.install(box.paths)
        let text = try #require(box.read(".zshrc"))
        #expect(text.components(separatedBy: Zsh.begin).count == 2)
        #expect(text.hasPrefix("export A=1\n\n"))
        try Zsh.uninstall(box.paths)
        #expect(box.read(".zshrc") == "export A=1\n")
    }

    @Test func zshFollowsCurrentAccount() throws {
        try Zsh.install(box.paths)
        let zsh = #"/bin/zsh -fc 'source ~/.zshrc; print -r -- "[${CLAUDE_CONFIG_DIR-unset}]"; '"#
        #expect(box.sh(zsh, env: ["CLAUDE_CONFIG_DIR": "/keep"]) == "[/keep]\n")  // 还没选过账号：不动
        box.write("/tmp/acct 2\n", ".config/kawari/current")
        #expect(box.sh(zsh) == "[/tmp/acct 2]\n")
        box.write("", ".config/kawari/current")
        #expect(box.sh(zsh, env: ["CLAUDE_CONFIG_DIR": "/old"]) == "[unset]\n")

        // 重复 source ~/.zshrc 不应把 _kawari 重复塞进 preexec_functions
        let count = box.sh(#"/bin/zsh -fc 'source ~/.zshrc; source ~/.zshrc; print -r -- ${#${(M)preexec_functions:#_kawari}}'"#)
        #expect(count == "1\n")
    }

    @Test func hookIgnoresNullRateLimitsAndNonManagedDirs() throws {
        try Hook.install(box.paths)
        box.write(#"printf 'ok'"#, ".config/kawari/statusline-original.sh")
        let valid = #"{"rate_limits":{"five_hour":{"used_percentage":42,"resets_at":1900000000}}}"#
        let hook = box.paths.hook.path

        box.sh(hook.shellQuoted, input: valid, env: ["CLAUDE_CONFIG_DIR": box.home.path + "/.claude//"])
        #expect(box.read(".config/kawari/usage/default.json") == valid)

        // rate_limits 为 null 时不能覆盖之前记下的有效额度
        #expect(box.sh(hook.shellQuoted, input: #"{"rate_limits":null}"#) == "ok")
        #expect(box.read(".config/kawari/usage/default.json") == valid)

        // 非 kawari 管理的目录：照常转发，但不写入 usage
        #expect(box.sh(hook.shellQuoted, input: valid, env: ["CLAUDE_CONFIG_DIR": "/tmp/other/2"]) == "ok")
        #expect(box.read(".config/kawari/usage/2.json") == nil)
    }

    @Test func brokenZshMarkersAreNotReportedAsInstalled() throws {
        box.write("\(Zsh.begin)\n_kawari\n", ".zshrc")
        #expect(!Zsh.installed(box.paths))
    }
}

// MARK: - 用量

struct UsageTests {
    @Test func parseLimits() throws {
        let data = Data(#"{"rate_limits":{"five_hour":{"used_percentage":120,"resets_at":100}}}"#.utf8)
        let limits = try #require(Limits.parse(data))
        #expect(limits.fiveHour == Window(used: 100, resets: Date(timeIntervalSince1970: 100)))
        #expect(limits.sevenDay == nil)
        #expect(Limits.parse(Data(#"{"model":{}}"#.utf8)) == nil)
    }

    @Test func formats() {
        #expect(Format.tokens(999) == "999")
        #expect(Format.tokens(1234) == "1.2K")
        #expect(Format.tokens(9949) == "9.9K")
        #expect(Format.tokens(9950) == "10K")
        #expect(Format.tokens(999_499) == "999K")
        #expect(Format.tokens(999_500) == "1.0M")
        #expect(Format.tokens(12_345_678) == "12M")
        #expect(Format.tokens(999_500_000) == "1.0B")
        #expect(Format.tokens(2_100_000_000) == "2.1B")
        let now = Date(timeIntervalSince1970: 0)
        #expect(Format.until(now + 45 * 60, now: now) == "45m")
        #expect(Format.until(now + 80 * 60, now: now) == "1h 20m")
        #expect(Format.until(now + 2 * 3600, now: now) == "2h")
        #expect(Format.until(now + 76 * 3600, now: now) == "3d 4h")
    }

    @Test func ledgerCountsEachMessageOnceAndReadsIncrementally() throws {
        let box = Sandbox()
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let now = Date(timeIntervalSince1970: 1_800_000_000)  // 2027-01-15 08:00 UTC
        func line(_ id: String, _ day: String, _ usage: String) -> String {
            #"{"type":"assistant","timestamp":"\#(day)T07:00:00.000Z","message":{"id":"\#(id)","usage":\#(usage)}}"#
        }
        let today = "2027-01-15", yesterday = "2027-01-14"
        let lines = [
            #"{"type":"user","message":{"content":"hi"}}"#,
            // 同一条消息按内容块写了两行
            line("m1", today, #"{"input_tokens":10,"output_tokens":5,"cache_read_input_tokens":100}"#),
            line("m1", today, #"{"input_tokens":10,"output_tokens":5,"cache_read_input_tokens":100}"#),
            // 顶层为 0，数字在 iterations 里
            line("m2", yesterday, #"{"input_tokens":0,"output_tokens":0,"iterations":[{"input_tokens":2,"output_tokens":8}]}"#),
            // 超过 14 天
            line("m3", "2026-12-01", #"{"input_tokens":1000}"#),
        ]
        box.write(lines.joined(separator: "\n") + "\n", ".claude/projects/p/s1.jsonl")
        box.write(line("m4", today, #"{"output_tokens":7}"#) + "\n", ".claude/projects/p/s1/subagents/agent-a.jsonl")

        let touch = { (path: String) in
            try FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: box.home.appending(path: path).path)
        }
        try touch(".claude/projects/p/s1.jsonl")
        try touch(".claude/projects/p/s1/subagents/agent-a.jsonl")
        let ledger = Ledger(root: box.paths.projects, calendar: calendar)
        var totals = ledger.totals(now: now)
        #expect(totals.today == 115 + 7)
        #expect(totals.daily[Ledger.days - 2] == 10)
        #expect(totals.week == 132)

        // 追加：一行完整，一行还没写完
        let handle = try FileHandle(forWritingTo: box.home.appending(path: ".claude/projects/p/s1.jsonl"))
        try handle.seekToEnd()
        handle.write(Data((line("m5", today, #"{"output_tokens":3}"#) + "\n" + #"{"type":"assis"#).utf8))
        try handle.close()
        try touch(".claude/projects/p/s1.jsonl")
        totals = ledger.totals(now: now)
        #expect(totals.today == 125)

        // 整个替换（比如被裁剪后重写）且比原来长：从头再读，新消息在开头也不会漏，旧消息不重复计
        let filler = String(repeating: #"{"type":"user","message":{"content":"x"}}"# + "\n", count: 20)
        let replaced = [line("m6", today, #"{"output_tokens":4}"#), line("m5", today, #"{"output_tokens":3}"#)]
        try Data((replaced.joined(separator: "\n") + "\n" + filler).utf8)
            .write(to: box.home.appending(path: ".claude/projects/p/s1.jsonl"), options: .atomic)
        try touch(".claude/projects/p/s1.jsonl")
        totals = ledger.totals(now: now)
        #expect(totals.today == 129)
    }

    @Test func ledgerUpdatesStreamingTokensAndHandlesNoFractionTimestamps() throws {
        let box = Sandbox()
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let now = Date(timeIntervalSince1970: 1_800_000_000)  // 2027-01-15 08:00 UTC
        let lines = [
            // 首块已有 input_tokens，但 output_tokens 还是初始值
            #"{"type":"assistant","timestamp":"2027-01-15T07:00:00Z","message":{"id":"m1","usage":{"input_tokens":100,"output_tokens":2}}}"#,
            // 后续同 id 块带最终 output_tokens
            #"{"type":"assistant","timestamp":"2027-01-15T07:00:01Z","message":{"id":"m1","usage":{"input_tokens":100,"output_tokens":50}}}"#,
            // 重复写一次不会重复计
            #"{"type":"assistant","timestamp":"2027-01-15T07:00:01Z","message":{"id":"m1","usage":{"input_tokens":100,"output_tokens":50}}}"#,
        ]
        let file = box.home.appending(path: ".claude/projects/p/s1.jsonl")
        box.write(lines.joined(separator: "\n") + "\n", ".claude/projects/p/s1.jsonl")
        try FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: file.path)
        let ledger = Ledger(root: box.paths.projects, calendar: calendar)
        #expect(ledger.totals(now: now).today == 150)
    }
}

// MARK: - 登录用的浏览器

@MainActor
struct BrowserTests {
    let box = Sandbox()
    let effects = RecordingEffects()
    let chrome = "com.google.Chrome"

    private func mode(_ url: URL) -> Int? {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.posixPermissions] as? Int
    }

    private func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

    /// 可执行的假 claude：auth login 按 loginExit 退出，auth status 输出 status
    private func fakeClaude(status: String, loginExit: Int = 0) -> String {
        box.write("""
        #!/bin/sh
        echo "$*" >> "$HOME/claude.log"
        if [ "$2" = login ]; then
          echo "browser=$BROWSER config=$CLAUDE_CONFIG_DIR" >> "$HOME/claude.log"
          exit \(loginExit)
        fi
        printf '%s' \(status.shellQuoted)
        """, "fake claude")
        let path = box.home.appending(path: "fake claude").path
        try! FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
        return path
    }

    private func run(_ script: String) -> String {
        box.write(script, "login.command")
        return box.sh("/bin/zsh -f \"$HOME/login.command\" 2>/dev/null")
    }

    @Test func defaultBrowserChangesNothing() throws {
        box.write("{}", ".claude-accounts/2/.claude.json")
        let kawari = Kawari(paths: box.paths, effects: effects)
        kawari.login(kawari.accounts[1])
        let script = try #require(box.read(".config/kawari/login-2.command"))
        #expect(!script.contains("BROWSER"))
        #expect(!script.contains("--email"))
        #expect(!exists(box.paths.browserOpener("2")))
        #expect(!exists(box.paths.browsers))
    }

    @Test func chosenBrowserGetsPrivateDirectoryPerAccount() throws {
        box.write("{}", ".claude-accounts/2/.claude.json")
        effects.loginBrowser = chrome
        let kawari = Kawari(paths: box.paths, effects: effects)
        kawari.login(kawari.accounts[1])
        let script = try #require(box.read(".config/kawari/login-2.command"))
        #expect(script.contains("export BROWSER=\(box.paths.browserOpener("2").path.shellQuoted)"))
        #expect(mode(box.paths.browserData(chrome, "2")) == 0o700)
        #expect(mode(box.paths.browserOpener("2")) == 0o755)
        #expect(box.paths.browserData(chrome, "2") != box.paths.browserData("com.microsoft.edgemac", "2"))
    }

    /// 真的跑一遍脚本（把 open 换成假的）：路径里的空格、引号和 $() 都要原样到达 open
    @Test func openerPassesArgumentsVerbatim() throws {
        let data = box.home.appending(path: "it's $(touch pwned) dir")
        let log = box.home.appending(path: "argv.log").path
        box.write("#!/bin/sh\nfor a in \"$@\"; do printf '%s\\n' \"$a\" >> \(log.shellQuoted); done\n", "open")
        let fake = box.home.appending(path: "open").path
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fake)
        box.write(BrowserData.opener(chrome, data).replacingOccurrences(of: "/usr/bin/open", with: fake), "opener")
        box.sh("/bin/sh \"$HOME/opener\" 'https://claude.com/login?a=1&b=2'")
        #expect(box.read("argv.log")?.split(separator: "\n").map(String.init) == [
            "-n", "-b", chrome, "--args", "--user-data-dir=\(data.path)",
            "--no-first-run", "--no-default-browser-check", "https://claude.com/login?a=1&b=2",
        ])
        #expect(!exists(box.home.appending(path: "pwned")))
    }

    @Test func newAccountJustSignsIn() {
        let claude = fakeClaude(status: "unused")
        let out = run(LoginScript.render(claude: claude, dir: box.home.appending(path: "acct"), email: nil, opener: nil))
        #expect(box.read("claude.log") == "auth login\nbrowser= config=\(box.home.path)/acct\n")
        #expect(out.contains("登录完成"))
    }

    @Test func signingInAgainPrefillsEmailAndStaysQuietWhenItMatches() {
        let claude = fakeClaude(status: #"{"email":"ME@work.com"}"#)
        let out = run(LoginScript.render(claude: claude, dir: box.home.appending(path: "acct"), email: "me@work.com",
                                         opener: URL(filePath: "/tmp/op en")))
        let log = box.read("claude.log") ?? ""
        #expect(log.contains("auth login --email me@work.com"))
        #expect(log.contains("browser=/tmp/op en config=\(box.home.path)/acct"))
        #expect(log.contains("auth status --json"))
        #expect(out.contains("登录完成"))
        #expect(!out.contains("注意"))
    }

    @Test func signingInAsSomeoneElseWarns() {
        let claude = fakeClaude(status: #"{"email":"other@work.com"}"#)
        let out = run(LoginScript.render(claude: claude, dir: nil, email: "me@work.com", opener: nil))
        #expect(out.contains("注意：这次登录的不是 me@work.com"))
        #expect(out.contains("other@work.com"))
    }

    @Test func unreadableStatusIsReportedNotAssumed() {
        let claude = fakeClaude(status: "not json")
        let out = run(LoginScript.render(claude: claude, dir: nil, email: "me@work.com", opener: nil))
        #expect(out.contains("没能确认"))
        #expect(!out.contains("注意"))
    }

    @Test func failedLoginClaimsNothing() {
        let claude = fakeClaude(status: #"{"email":"other@work.com"}"#, loginExit: 1)
        let out = run(LoginScript.render(claude: claude, dir: nil, email: "me@work.com", opener: nil))
        #expect(!out.contains("登录完成") && !out.contains("注意") && !out.contains("没能确认"))
        #expect(!(box.read("claude.log") ?? "").contains("auth status"))
    }

    @Test func removingAccountCleansBrowserData() {
        box.signIn(".claude-accounts/2/.claude.json", "me@work.com")
        effects.loginBrowser = chrome
        let kawari = Kawari(paths: box.paths, effects: effects)
        kawari.login(kawari.accounts[1])
        #expect(exists(box.paths.browserData(chrome, "2")))
        effects.logoutFails = true
        kawari.remove(kawari.accounts[1])
        #expect(exists(box.paths.browserData(chrome, "2")))  // 退出登录失败、账号还在，数据也要留着
        effects.logoutFails = false
        try! FileManager.default.removeItem(at: box.home.appending(path: ".claude-accounts/2"))  // 替身不会真的移走
        kawari.remove(kawari.accounts[1])
        #expect(!exists(box.paths.browserData(chrome, "2")))
        #expect(!exists(box.paths.browserOpener("2")))
    }

    /// 浏览器还开着：目录不能删，编号也不能给新账号；退出后才清理、才可复用
    @Test func runningBrowserKeepsDirectoryAndNumber() throws {
        box.write("{}", ".claude.json")
        let data = box.paths.browserData(chrome, "2")
        try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
        let lock = data.appending(path: "SingletonLock")
        try FileManager.default.createSymbolicLink(atPath: lock.path, withDestinationPath: "host-name-\(getpid())")
        let kawari = Kawari(paths: box.paths, effects: effects)
        #expect(exists(data))
        try kawari.addAccount()
        #expect(kawari.accounts.map(\.key) == ["default", "3"])

        // 崩溃或被杀后锁会留下：进程不在了就不算在用
        try FileManager.default.removeItem(at: lock)
        try FileManager.default.createSymbolicLink(atPath: lock.path, withDestinationPath: "host-name-99999999")
        kawari.reload()
        #expect(!exists(data))
        try kawari.addAccount()
        #expect(kawari.accounts.map(\.key) == ["default", "2", "3"])
    }

    @Test func unreadableLockCountsAsInUse() throws {
        let data = box.home.appending(path: "data")
        try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
        #expect(!BrowserData.inUse(data))
        try FileManager.default.createSymbolicLink(atPath: data.appending(path: "SingletonLock").path, withDestinationPath: "garbled")
        #expect(BrowserData.inUse(data))
    }

    @Test func dataOfLiveAccountsIsNeverAnOrphan() throws {
        box.write("{}", ".claude-accounts/2/.claude.json")
        for key in [Account.primaryKey, "2", "7", "8"] {
            try FileManager.default.createDirectory(at: box.paths.browserData(chrome, key), withIntermediateDirectories: true)
        }
        let orphans = BrowserData.orphans(box.paths, keeping: ["8"]).map(\.lastPathComponent)
        #expect(orphans == ["7"])  // 主账号、现存账号、正在移除的账号都留着
    }

    /// 删除还排着队时，同一编号又给了新账号：迟到的删除不能碰新账号的目录
    @Test func queuedDiscardNeverHitsNewAccount() throws {
        box.write("{}", ".claude.json")
        let old = box.paths.browserData(chrome, "2")
        try FileManager.default.createDirectory(at: old, withIntermediateDirectories: true)
        effects.holdDiscard = true
        effects.loginBrowser = chrome
        let kawari = Kawari(paths: box.paths, effects: effects)
        kawari.reload()
        #expect(!exists(old))  // 已隔离，编号立刻可用
        try kawari.addAccount()
        #expect(kawari.accounts.map(\.key) == ["default", "2"])
        #expect(exists(old))  // 新账号自己的目录
        kawari.reload()
        #expect(!effects.heldDiscards.isEmpty)
        for item in effects.heldDiscards {
            #expect(item.lastPathComponent.hasPrefix(".discard-"))
            try? FileManager.default.removeItem(at: item)
        }
        #expect(exists(old))
    }

    /// 目录已移走、回调还没回来时添加账号：不能拿到同一个编号，否则回调会删掉新账号的文件
    @Test func numberStaysReservedWhileRemovalFinishes() throws {
        box.signIn(".claude-accounts/2/.claude.json", "me@work.com")
        effects.holdRemoval = true
        let kawari = Kawari(paths: box.paths, effects: effects)
        kawari.remove(kawari.accounts[1])
        try FileManager.default.removeItem(at: box.home.appending(path: ".claude-accounts/2"))
        try kawari.addAccount()
        #expect(kawari.accounts.map(\.key) == ["default", "3"])
        effects.heldRemoval?(true)
        #expect(exists(box.paths.loginScript("3")))
    }
}

// MARK: - 面板

@MainActor
struct PanelTests {
    let box = Sandbox()
    let effects = RecordingEffects()
    let now = Date(timeIntervalSince1970: 1_900_000_000)

    /// 放进窗口的面板：tooltip 要到视图进了窗口才会注册
    private func panel() -> (NSWindow, PanelView) {
        _ = NSApplication.shared
        let kawari = Kawari(paths: box.paths, effects: effects, clock: { [now] in now })
        let panel = PanelView(kawari: kawari, menu: NSMenu()) { _ in NSMenu() }
        panel.sync()
        let window = NSWindow(contentRect: panel.bounds, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = panel
        return (window, panel)
    }

    private func rows(_ panel: PanelView) -> [NSView] {
        panel.subviews.filter { $0.frame.height == 30 }.sorted { $0.frame.minY < $1.frame.minY }
    }

    private func usage(_ five: String, _ seven: String, key: String = "default") {
        box.write(#"{"rate_limits":{\#(five)\#(five.isEmpty ? "" : ",")\#(seven)}}"#, ".config/kawari/usage/\(key).json")
    }

    private func window(_ name: String, used: Int, resetsIn seconds: Int) -> String {
        #""\#(name)":{"used_percentage":\#(used),"resets_at":\#(Int(now.timeIntervalSince1970) + seconds)}"#
    }

    private func hover(_ row: NSView, entering: Bool) {
        let event = NSEvent.enterExitEvent(with: entering ? .mouseEntered : .mouseExited, location: .zero, modifierFlags: [], timestamp: 0,
                                           windowNumber: 0, context: nil, eventNumber: 0, trackingNumber: 0, userData: nil)!
        if entering { row.mouseEntered(with: event) } else { row.mouseExited(with: event) }
    }

    private var card: NSWindow? { NSApp.windows.first { $0.ignoresMouseEvents && $0.isVisible } }

    /// 两个账号都有额度，主账号是当前账号
    private func twoAccounts() -> (NSWindow, PanelView) {
        box.signIn(".claude.json", "me@home.com", type: "claude_pro")
        box.signIn(".claude-accounts/2/.claude.json", "me@work.com", type: "claude_pro")
        for key in ["default", "2"] {
            usage(window("five_hour", used: 62, resetsIn: 4800), window("seven_day", used: 23, resetsIn: 3 * 86400), key: key)
        }
        let (window, panel) = panel()
        window.orderFront(nil)
        return (window, panel)
    }

    @Test func cardShowsForEveryAccountWithQuota() {
        let (window, panel) = twoAccounts()
        defer { panel.hide(); window.close() }
        for row in rows(panel) {
            hover(row, entering: true)
            #expect(card == nil)  // 路过不弹
            RunLoop.main.run(until: Date() + 0.3)
            #expect(card?.parent === window)
            hover(row, entering: false)
            #expect(card == nil)
        }
    }

    /// 鼠标先进下一行、后离开上一行时，卡片不能被晚到的离开关掉
    @Test func lateExitFromPreviousRowKeepsCard() {
        let (window, panel) = twoAccounts()
        defer { panel.hide(); window.close() }
        let rows = rows(panel)
        hover(rows[0], entering: true)
        RunLoop.main.run(until: Date() + 0.3)
        hover(rows[1], entering: true)
        hover(rows[0], entering: false)
        #expect(card != nil)
    }

    @Test func closingPanelDismissesCard() {
        let (window, panel) = twoAccounts()
        defer { window.close() }
        hover(rows(panel)[1], entering: true)
        RunLoop.main.run(until: Date() + 0.3)
        #expect(card != nil)
        panel.hide()
        #expect(card == nil)
    }

    @Test func cardWithoutQuotaDataStaysHidden() {
        box.signIn(".claude.json", "me@home.com", type: "claude_pro")
        box.signIn(".claude-accounts/2/.claude.json", "me@work.com", type: "claude_pro")
        let (window, panel) = panel()
        window.orderFront(nil)
        defer { panel.hide(); window.close() }
        hover(rows(panel)[1], entering: true)
        RunLoop.main.run(until: Date() + 0.3)
        #expect(card == nil)
    }

    @Test func cardSitsBesideThePanelAndStaysOnScreen() {
        let screen = CGRect(x: 0, y: 0, width: 1440, height: 875)
        let row = CGRect(x: 606, y: 500, width: 256, height: 30)
        let panel = CGRect(x: 600, y: 400, width: 268, height: 460)
        let size = HoverCard.size

        let right = HoverCard.frame(row: row, panel: panel, screen: screen)
        #expect(right.minX == panel.maxX + 10)
        #expect(right.maxY == row.maxY)

        // 图标靠屏幕右边，右侧放不下：换到面板左边
        let left = HoverCard.frame(row: row.offsetBy(dx: 500, dy: 0), panel: panel.offsetBy(dx: 500, dy: 0), screen: screen)
        #expect(left.maxX == panel.minX + 500 - 10)

        // 靠近屏幕底部：往上推，不超出屏幕
        let low = HoverCard.frame(row: CGRect(x: 1100, y: 20, width: 256, height: 30), panel: panel, screen: screen)
        #expect(low.minY == 8 && low.height == size.height)
    }

    /// 卡片是画出来的小窗，读屏读不到：内容要放进账号行的辅助说明
    @Test func rowExposesQuotaToAccessibility() {
        box.signIn(".claude.json", "me@home.com", type: "claude_pro")
        box.signIn(".claude-accounts/2/.claude.json", "me@work.com", type: "claude_pro")
        usage(window("five_hour", used: 62, resetsIn: 4800), window("seven_day", used: 23, resetsIn: -60))
        let (_, panel) = panel()
        #expect(rows(panel)[0].accessibilityHelp() == "5 小时 62%，1h 20m 后重置；7 天 0%，已重置，额度充足")
        #expect(rows(panel)[1].accessibilityHelp() == nil)
    }

    /// tooltip 也是一个 tracking area：刷新自己的区域时删了它，提示就再也不出现
    @Test func settingsButtonKeepsTooltip() throws {
        box.signIn(".claude.json", "me@home.com")
        let (window, panel) = panel()
        defer { window.close() }
        let button = try #require(panel.subviews.first { $0.frame.height == 40 }?.subviews.first { $0.toolTip != nil })
        button.updateTrackingAreas()
        #expect(button.trackingAreas.contains { $0.owner !== button })
    }

    @Test func modifierKeyDoesNotSwitchAccount() {
        box.signIn(".claude.json", "me@home.com", type: "claude_pro")
        box.signIn(".claude-accounts/2/.claude.json", "me@work.com", type: "claude_pro")
        _ = NSApplication.shared
        let kawari = Kawari(paths: box.paths, effects: effects, clock: { [now] in now })
        let panel = PanelView(kawari: kawari, menu: NSMenu()) { _ in NSMenu() }
        panel.sync()
        let cmdB = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command], timestamp: 0,
                                    windowNumber: 0, context: nil, characters: "b", charactersIgnoringModifiers: "b",
                                    isARepeat: false, keyCode: 11)!
        panel.keyDown(with: cmdB)
        #expect(kawari.activeKey == "default")
        let plainB = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                      windowNumber: 0, context: nil, characters: "b", charactersIgnoringModifiers: "b",
                                      isARepeat: false, keyCode: 11)!
        panel.keyDown(with: plainB)
        #expect(kawari.activeKey == "2")
    }

    @Test func topRightToolButtonCyclesClaudeCodexAgy() throws {
        box.signIn(".claude.json", "me@home.com", type: "claude_pro")
        let (window, panel) = panel()
        defer { panel.hide(); window.close() }
        panel.layoutSubtreeIfNeeded()
        // Summary 里的右上角工具按钮是 26×26 子视图
        let toolButton = try #require(panel.subviews.flatMap(\.subviews).first { $0.frame.size == CGSize(width: 26, height: 26) })
        let click = {
            panel.layoutSubtreeIfNeeded()
            let point = toolButton.convert(CGPoint(x: 13, y: 13), to: nil)
            let down = NSEvent.mouseEvent(with: .leftMouseDown, location: point, modifierFlags: [], timestamp: 0,
                                          windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
            let up = NSEvent.mouseEvent(with: .leftMouseUp, location: point, modifierFlags: [], timestamp: 0,
                                        windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 0)!
            toolButton.mouseDown(with: down)
            toolButton.mouseUp(with: up)
        }
        #expect(toolButton.accessibilityLabel() == "Claude Code")
        click()
        #expect(toolButton.accessibilityLabel() == "Codex")
        click()
        #expect(toolButton.accessibilityLabel() == "Antigravity")
        click()
        #expect(toolButton.accessibilityLabel() == "Claude Code")
    }
}

// MARK: - Codex 与 AGY 多工具支持

@MainActor
struct MultiToolTests {
    let box = Sandbox()
    let effects = RecordingEffects()

    private func makeJWT(email: String, plan: String? = nil) -> String {
        var payload: [String: Any] = ["email": email]
        if let plan { payload["https://api.openai.com/auth"] = ["chatgpt_plan_type": plan] }
        let header = Data(#"{"alg":"RS256"}"#.utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        let body = (try! JSONSerialization.data(withJSONObject: payload)).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        return "\(header).\(body).sig"
    }

    private func writeCodexAuth(_ path: String, email: String, plan: String = "plus") {
        let jwt = makeJWT(email: email, plan: plan)
        box.write(#"{"auth_mode":"chatgpt","tokens":{"id_token":"\#(jwt)","account_id":"acct-1"}}"#, path)
    }

    @Test func codexAddSwitchRemoveAndSharesSessions() throws {
        writeCodexAuth(".codex/auth.json", email: "personal@openai.test", plan: "plus")
        box.write("model = \"o3\"\n", ".codex/config.toml")
        let kawari = Kawari(paths: box.paths, effects: effects, tool: .codex)
        #expect(kawari.accounts.count == 1)
        #expect(kawari.active.email == "personal@openai.test")
        #expect(kawari.active.plan == "Plus")

        try kawari.addAccount()
        #expect(kawari.accounts.map(\.key) == ["default", "2"])
        let dir2 = box.home.appending(path: ".codex-accounts/2")
        let fm = FileManager.default
        #expect((try? fm.destinationOfSymbolicLink(atPath: dir2.appending(path: "config.toml").path)) != nil)
        #expect((try? fm.destinationOfSymbolicLink(atPath: dir2.appending(path: "sessions").path)) != nil)
        #expect(!fm.fileExists(atPath: dir2.appending(path: "auth.json").path))
        let script = try #require(box.read(".config/kawari/login-codex-2.command"))
        #expect(script.contains("export CODEX_HOME='") && script.contains("codex' login") || script.contains("codex login"))

        // 模拟账号 2 登录完成并切换过去
        writeCodexAuth(".codex-accounts/2/auth.json", email: "work@openai.test", plan: "pro")
        kawari.reload()
        let second = kawari.accounts[1]
        kawari.activate(second)
        #expect(kawari.activeKey == "2")
        #expect(kawari.active.plan == "Pro")
        #expect(box.read(".config/kawari/current-codex") == second.dir!.path)
        #expect(effects.envWrites.last?.variable == "CODEX_HOME")
        #expect(effects.envWrites.last?.value == second.dir!.path)

        // 移除账号 2 会切回主账号并清理 CODEX_HOME
        kawari.remove(kawari.accounts[1])
        #expect(kawari.activeKey == "default")
        #expect(box.read(".config/kawari/current-codex") == "")
        #expect(effects.envWrites.last?.variable == "CODEX_HOME")
        #expect(effects.envWrites.last?.value == nil)
    }

    @Test func codexLedgerReadsTokensAndRateLimits() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let now = Date(timeIntervalSince1970: 1_800_000_000)  // 2027-01-15 08:00 UTC
        let lines = [
            #"{"timestamp":"2027-01-15T07:00:00.000Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"total_tokens":1200}},"rate_limits":{"primary":{"used_percent":35.0,"resets_at":1800010000},"secondary":{"used_percent":12.0,"resets_at":1800500000}}}}"#,
            #"{"timestamp":"2027-01-15T07:05:00.000Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"total_tokens":2000}},"rate_limits":{"primary":{"used_percent":48.0,"resets_at":1800010000},"secondary":{"used_percent":15.0,"resets_at":1800500000}}}}"#,
        ]
        let file = box.home.appending(path: ".codex/sessions/2027/01/15/rollout-1.jsonl")
        box.write(lines.joined(separator: "\n") + "\n", ".codex/sessions/2027/01/15/rollout-1.jsonl")
        try FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: file.path)

        let ledger = CodexLedger(root: box.paths.codexSessions, calendar: calendar)
        let snap = ledger.snapshot(now: now)
        #expect(snap.totals.today == 2000)  // 累计值取差，不是 1200 + 2000
        #expect(snap.latestLimits?.fiveHour?.used == 48)
        #expect(snap.latestLimits?.sevenDay?.used == 15)
    }

    @Test func agyKeychainSnapshotSwitchingAndRemoval() throws {
        let credA = Data(#"{"email":"alpha@gmail.com","access_token":"tok-a"}"#.utf8)
        let credB = Data(#"{"email":"beta@gmail.com","access_token":"tok-b"}"#.utf8)
        #expect(AgyVault.writeLive(credA, to: effects.memoryKeychain))

        let kawari = Kawari(paths: box.paths, effects: effects, tool: .agy)
        #expect(kawari.accounts.count == 1)
        #expect(kawari.active.email == "alpha@gmail.com")
        #expect(AgyVault.readBackup("default", in: box.paths) == credA)
        // 验证本地快照目录 0700、文件 0600 权限
        let dirMode = (try? FileManager.default.attributesOfItem(atPath: box.paths.agyVault.path))?[.posixPermissions] as? Int
        let fileMode = (try? FileManager.default.attributesOfItem(atPath: AgyVault.backupURL("default", in: box.paths).path))?[.posixPermissions] as? Int
        #expect(dirMode == 0o700 && fileMode == 0o600)

        // 预设账号 2 的本地快照，模拟已完成一次新增登录
        #expect(AgyVault.writeBackup(credB, for: "2", in: box.paths))
        try AgyVault.writeMeta(AgyVault.SlotMeta(key: "2", email: "beta@gmail.com"), in: box.paths)
        kawari.reload()
        #expect(kawari.accounts.map(\.email) == ["alpha@gmail.com", "beta@gmail.com"])

        // 模拟账号 A 在使用中刷新了 token
        let credARefreshed = Data(#"{"email":"alpha@gmail.com","access_token":"tok-a-v2"}"#.utf8)
        #expect(AgyVault.writeLive(credARefreshed, to: effects.memoryKeychain))

        // 切到 B：先保存 A 刷新后的 token，再把 B 写入活跃钥匙串
        kawari.activate(kawari.accounts[1])
        #expect(kawari.activeKey == "2")
        #expect(AgyVault.readBackup("default", in: box.paths) == credARefreshed)
        #expect(AgyVault.readLive(from: effects.memoryKeychain)?.data == credB)
        #expect(box.read(".config/kawari/current-agy") == "2")

        // 移除当前活跃的 B：自动恢复 A 到活跃钥匙串并删除 B 的本地快照
        kawari.remove(kawari.accounts[1])
        #expect(kawari.activeKey == "default")
        #expect(AgyVault.readLive(from: effects.memoryKeychain)?.data == credARefreshed)
        #expect(AgyVault.readBackup("2", in: box.paths) == nil)
        #expect(kawari.accounts.count == 1)
    }

    @Test func agyUsageJsonParsesIntoLimits() throws {
        // 真实 agy usage --json 结构：包含 Gemini 分组与 3p 分组、window=5h/weekly 与 disabled
        let real = Data(#"{"command":{"name":"usage","data":{"groups":[{"name":"Gemini Models","buckets":[{"id":"gemini-weekly","window":"weekly","remaining_fraction":0.46,"reset_time":"2027-01-20T00:00:00Z"},{"id":"gemini-5h","window":"5h","remaining_fraction":0.66,"reset_time":"2027-01-15T12:00:00Z"}]},{"name":"Claude and GPT models","buckets":[{"id":"3p-weekly","window":"weekly","remaining_fraction":0,"reset_time":"2027-01-19T00:00:00Z"},{"id":"3p-5h","window":"5h","disabled":true,"remaining_fraction":1}]}]}}}"#.utf8)
        let limits = try #require(Limits.parse(real))
        #expect(Int((limits.fiveHour?.used ?? 0).rounded()) == 34)
        #expect(Int((limits.sevenDay?.used ?? 0).rounded()) == 54)
        #expect(Int((limits.extra?.used ?? 0).rounded()) == 100)
        // 编码后再解析应完整保留三组额度
        let roundTrip = try #require(limits.encode().flatMap(Limits.parse))
        #expect(roundTrip == limits)
    }

    @Test func agyDecodesGoKeyringEmailAndFetchesUsageWithCooldown() throws {
        let inner = Data(#"{"auth_method":"oauth","id_token_email":"real@gmail.com","token":{"access_token":"x"}}"#.utf8)
        let encoded = Data(("go-keyring-base64:" + inner.base64EncodedString()).utf8)
        #expect(AgyVault.writeLive(encoded, to: effects.memoryKeychain))
        effects.agyUsageData = Data(#"{"command":{"name":"usage","data":{"groups":[{"name":"Gemini Models","buckets":[{"id":"gemini-weekly","window":"weekly","remaining_fraction":0.5,"reset_time":"2027-01-20T00:00:00Z"},{"id":"gemini-5h","window":"5h","remaining_fraction":0.7,"reset_time":"2027-01-15T12:00:00Z"}]}]}}}"#.utf8)

        var now = Date(timeIntervalSince1970: 1_900_000_000)
        var refreshInterval: TimeInterval? = QuotaRefresh.twoMinutes.interval
        let kawari = Kawari(paths: box.paths, effects: effects, clock: { now }, tool: .agy,
                            agyRefreshInterval: { refreshInterval })
        #expect(kawari.active.email == "real@gmail.com")
        kawari.refreshTotals()
        #expect(effects.agyUsageFetches == 1)
        #expect(Int((kawari.limits["default"]?.fiveHour?.used ?? 0).rounded()) == 30)
        #expect(Int((kawari.limits["default"]?.sevenDay?.used ?? 0).rounded()) == 50)
        #expect(box.read(".config/kawari/usage/agy-default.json") != nil)

        // 90 秒后仍在 2 分钟冷却期内：不再重复请求
        now += 90
        kawari.refreshTotals()
        #expect(effects.agyUsageFetches == 1)

        // 手动刷新绕过冷却
        kawari.forceRefreshQuota()
        #expect(effects.agyUsageFetches == 2)

        // 切到较长间隔（15 分钟）：满 2 分钟但未满 15 分钟时不再自动刷新
        refreshInterval = QuotaRefresh.fifteenMinutes.interval
        now += 120
        kawari.refreshTotals()
        #expect(effects.agyUsageFetches == 2)

        // 满 15 分钟后允许再次自动刷新
        now += 780
        kawari.refreshTotals()
        #expect(effects.agyUsageFetches == 3)

        // 切到「仅手动」模式后，自动刷新不再触发，但手动刷新仍可用
        refreshInterval = QuotaRefresh.manual.interval
        now += 3600
        kawari.refreshTotals()
        #expect(effects.agyUsageFetches == 3)
        kawari.forceRefreshQuota()
        #expect(effects.agyUsageFetches == 4)

        // 按账号独立冷却：A → B → A 短时间内切回 A 不会重复请求 A
        #expect(AgyVault.writeBackup(Data(#"{"email":"second@gmail.com"}"#.utf8), for: "2", in: box.paths))
        try AgyVault.writeMeta(AgyVault.SlotMeta(key: "2", email: "second@gmail.com"), in: box.paths)
        kawari.reload()
        refreshInterval = QuotaRefresh.fiveMinutes.interval
        kawari.activate(kawari.accounts[1])  // 切到 B：B 没拉过，触发一次
        #expect(effects.agyUsageFetches == 5)
        now += 30
        kawari.activate(kawari.accounts[0])  // 切回 A：A 刚手动拉过 30 秒前，在 5 分钟冷却内不重复拉
        #expect(effects.agyUsageFetches == 5)
    }

    @Test func cliSupportsCodexAndAgySubcommands() throws {
        writeCodexAuth(".codex/auth.json", email: "a@codex.dev", plan: "plus")
        writeCodexAuth(".codex-accounts/2/auth.json", email: "b@codex.dev", plan: "pro")
        let codex = Kawari(paths: box.paths, effects: effects, tool: .codex)

        var out: [String] = [], err: [String] = []
        #expect(CLI.run(["codex", "use", "b"], codex, out: { out.append($0) }, err: { err.append($0) }) == 0)
        #expect(codex.activeKey == "2")
        #expect(CLI.quickStatus(paths: box.paths, tool: .codex) == "B")

        var launched: [(URL?, [String])] = []
        let runCode = CLI.run(["codex", "run", "a", "--", "exec", "hi"], codex, out: { _ in }, err: { _ in }) {
            launched.append(($0, $1)); return EACCES
        }
        #expect(runCode == 126 && launched.count == 1 && launched[0].0 == nil && launched[0].1 == ["exec", "hi"])

        // AGY CLI：支持 use / status / run（run 会先切钥匙串再启动 agy）
        #expect(AgyVault.writeLive(Data(#"{"email":"one@agy.dev"}"#.utf8), to: effects.memoryKeychain))
        #expect(AgyVault.writeBackup(Data(#"{"email":"two@agy.dev"}"#.utf8), for: "2", in: box.paths))
        try AgyVault.writeMeta(AgyVault.SlotMeta(key: "2", email: "two@agy.dev"), in: box.paths)
        let agy = Kawari(paths: box.paths, effects: effects, tool: .agy)
        #expect(CLI.run(["agy", "use", "b"], agy, out: { _ in }, err: { _ in }) == 0)
        #expect(agy.activeKey == "2")
        #expect(CLI.quickStatus(paths: box.paths, tool: .agy) == "B")

        var agyLaunched: [(URL?, [String])] = []
        let agyRun = CLI.run(["agy", "run", "a", "--", "-c"], agy, out: { _ in }, err: { _ in }) {
            agyLaunched.append(($0, $1)); return EACCES
        }
        #expect(agyRun == 126 && agy.activeKey == "default" && agyLaunched.count == 1 && agyLaunched[0].1 == ["-c"])
    }

    @Test func zshSnippetFollowsCodexHomeIndependently() throws {
        try Zsh.install(box.paths)
        let zsh = #"/bin/zsh -fc 'source ~/.zshrc; print -r -- "[${CLAUDE_CONFIG_DIR-unset}|${CODEX_HOME-unset}]"'"#
        box.write("/tmp/codex 2\n", ".config/kawari/current-codex")
        #expect(box.sh(zsh, env: ["CLAUDE_CONFIG_DIR": "/keep"]) == "[/keep|/tmp/codex 2]\n")
        box.write("", ".config/kawari/current-codex")
        #expect(box.sh(zsh, env: ["CODEX_HOME": "/old"]) == "[unset|unset]\n")
    }

    @Test func agyReloadSkipsUnchangedWritesAndRecoversFromCanceledLogin() throws {
        let credA = Data(#"{"email":"alpha@gmail.com","access_token":"tok-a"}"#.utf8)
        #expect(AgyVault.writeLive(credA, to: effects.memoryKeychain))
        let kawari = Kawari(paths: box.paths, effects: effects, tool: .agy)
        // 初始化和重载都不写钥匙串（备份存在本地文件）
        #expect(effects.memoryKeychain.writeCount == 1)
        kawari.reload()
        #expect(effects.memoryKeychain.writeCount == 1)

        // 添加新账号会清空活跃钥匙串并进入 pending；调用 cancelLogin 应立即恢复原账号并结束 pending
        try kawari.addAccount()
        #expect(kawari.pending == "2")
        #expect(AgyVault.readLive(from: effects.memoryKeychain) == nil)
        kawari.cancelLogin()
        #expect(AgyVault.readLive(from: effects.memoryKeychain)?.data == credA)
        #expect(kawari.pending == nil)
    }

    @Test func agyExternalOverwriteNeverCorruptsOtherSlotsAndSyncsActive() throws {
        let credA = Data(#"{"id_token_email":"doxibubu@gmail.com","token":{"access_token":"a1"}}"#.utf8)
        let credB = Data(#"{"id_token_email":"a227253007@gmail.com","token":{"access_token":"b1"}}"#.utf8)
        #expect(AgyVault.writeLive(credA, to: effects.memoryKeychain))
        let kawari = Kawari(paths: box.paths, effects: effects, tool: .agy)

        // 加入账号 2 并切过去
        #expect(AgyVault.writeBackup(credB, for: "2", in: box.paths))
        try AgyVault.writeMeta(AgyVault.SlotMeta(key: "2", email: "a227253007@gmail.com"), in: box.paths)
        kawari.reload()
        kawari.activate(kawari.accounts[1])
        #expect(kawari.activeKey == "2")

        // 模拟后台旧进程刷新了 doxibubu 的 token，把全局钥匙串顶回了 doxibubu
        let credARefreshed = Data(#"{"id_token_email":"doxibubu@gmail.com","token":{"access_token":"a2"}}"#.utf8)
        #expect(AgyVault.writeLive(credARefreshed, to: effects.memoryKeychain))

        // snapshot 严格校验邮箱：拒绝把 doxibubu 写进槽位 2
        #expect(!AgyVault.snapshot((credARefreshed, "gemini", "antigravity"), for: "2", in: box.paths))
        #expect(AgyVault.readBackup("2", in: box.paths) == credB)

        // reload 自动把 activeKey 对齐到真实活跃的 default，把刷新后的 token 存回 default，槽位 2 完好无损
        kawari.reload()
        #expect(kawari.activeKey == "default")
        #expect(AgyVault.readBackup("default", in: box.paths) == credARefreshed)
        #expect(AgyVault.readBackup("2", in: box.paths) == credB)

        // 一键切回账号 2
        kawari.activate(kawari.accounts[1])
        #expect(kawari.activeKey == "2")
        #expect(AgyVault.readLive(from: effects.memoryKeychain)?.data == credB)
    }

    @Test func loginScriptPrependsBinaryDirToPath() {
        let script = LoginScript.renderCodex(codex: "/Users/me/.local/share/fnm/aliases/default/bin/codex", dir: nil, opener: nil)
        #expect(script.contains("export PATH='/Users/me/.local/share/fnm/aliases/default/bin':\"$PATH\""))
    }

    @Test func quotaDisplaySupportsUsedAndRemaining() {
        #expect(QuotaDisplay.used.value(forUsed: 34) == 34)
        #expect(QuotaDisplay.remaining.value(forUsed: 34) == 66)
        #expect(QuotaDisplay.remaining.value(forUsed: 0) == 100)
        #expect(QuotaDisplay.remaining.value(forUsed: 100) == 0)

        box.signIn(".claude.json", "me@home.com", type: "claude_pro")
        let reset = Int(Date().timeIntervalSince1970) + 3600
        box.write(#"{"rate_limits":{"five_hour":{"used_percentage":34,"resets_at":\#(reset)},"seven_day":{"used_percentage":54,"resets_at":\#(reset)}}}"#,
                  ".config/kawari/usage/default.json")
        let kawari = Kawari(paths: box.paths, effects: effects)
        #expect(CLI.status(kawari, display: .used) == "A 34%")
        #expect(CLI.status(kawari, display: .remaining) == "A 66%")
        #expect(CLI.quickStatus(paths: box.paths, display: .remaining) == "A 66%")
        #expect(CLI.list(kawari, display: .remaining)[0].contains("5h  66%  7d  46%"))
    }

    @Test func codexSwitchDoesNotLeakOldRolloutLimitsToNewAccount() async throws {
        writeCodexAuth(".codex/auth.json", email: "a@openai.test", plan: "plus")
        writeCodexAuth(".codex-accounts/2/auth.json", email: "b@openai.test", plan: "pro")
        let oldTime = Date(timeIntervalSince1970: 1_800_000_000)
        let switchTime = oldTime + 3600
        let line = #"{"timestamp":"2027-01-15T08:00:00Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"total_tokens":500}},"rate_limits":{"primary":{"used_percent":82.0,"resets_at":1800018000}}}}"#
        let file = box.home.appending(path: ".codex/sessions/2027/01/15/rollout-old.jsonl")
        box.write(line + "\n", ".codex/sessions/2027/01/15/rollout-old.jsonl")
        try FileManager.default.setAttributes([.modificationDate: oldTime], ofItemAtPath: file.path)

        let kawari = Kawari(paths: box.paths, effects: effects, clock: { switchTime }, tool: .codex)
        kawari.activate(kawari.accounts[1])
        kawari.refreshTotals()
        let deadline = Date() + 3
        while !kawari.totals.loaded, Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
        #expect(kawari.totals.loaded)
        #expect(kawari.limits["2"] == nil)  // 切换前的旧会话额度不能错安到新切过来的账号 2 上
    }
}

// MARK: - 更新检查

@MainActor
struct UpdaterTests {
    private func freshDefaults() -> (UserDefaults, String) {
        let suite = "kawari.test.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        return (defaults, suite)
    }

    @Test func semVerParsesAndCompares() {
        #expect(SemVer.parse("v0.3.2") == SemVer(major: 0, minor: 3, patch: 2))
        #expect(SemVer.parse("0.10.0")! > SemVer.parse("0.9.9")!)
        #expect(SemVer.parse("1.0") == SemVer(major: 1, minor: 0, patch: 0))
        #expect(SemVer.parse("v0.4.0-beta.1") == nil)  // 预发布版本不推给正式用户
        #expect(SemVer.parse("invalid") == nil)
    }

    @Test func extractsTagFromGitHubLocation() {
        #expect(Updater.extractTag(from: "https://github.com/dogxii/kawari/releases/tag/v0.4.0") == "v0.4.0")
        #expect(Updater.extractTag(from: "/dogxii/kawari/releases/tag/0.4.1?foo=1") == "0.4.1")
        #expect(Updater.extractTag(from: "https://github.com/dogxii/kawari/releases") == nil)
    }

    @Test func autoCheckRespectsWeeklyIntervalAndFailureBackoff() async throws {
        let (defaults, suite) = freshDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        var now = Date(timeIntervalSince1970: 1_900_000_000)
        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            var calls = 0
            var nextRelease: Updater.Release?
            func hit() -> Updater.Release? { lock.withLock { calls += 1; return nextRelease } }
        }
        let counter = Counter()
        let v04 = try #require(Updater.release(fromTag: "v0.4.0"))
        counter.nextRelease = nil  // 首次离线失败

        let updater = Updater(currentVersion: "0.3.1", defaults: defaults, clock: { now }, fetch: { counter.hit() })
        updater.checkIfDue()
        try await Task.sleep(for: .milliseconds(30))
        #expect(counter.calls == 1 && updater.available == nil)

        // 1 小时后仍在 12 小时失败退避期内：不重试
        now += 3600
        updater.checkIfDue()
        try await Task.sleep(for: .milliseconds(30))
        #expect(counter.calls == 1)

        // 满 12 小时后恢复在线并检测到新版本
        counter.nextRelease = v04
        now += Updater.retryCooldown
        updater.checkIfDue()
        try await Task.sleep(for: .milliseconds(30))
        #expect(counter.calls == 2 && updater.available == v04)

        // 6 天后仍在 7 天冷却期内：不再请求
        now += 6 * 86400
        updater.checkIfDue()
        try await Task.sleep(for: .milliseconds(30))
        #expect(counter.calls == 2)

        // 满 7 天后才再次检查
        now += 86400
        updater.checkIfDue()
        try await Task.sleep(for: .milliseconds(30))
        #expect(counter.calls == 3)

        // 重启后若版本已升级到 0.4.0，旧缓存提示自动清除
        let upgraded = Updater(currentVersion: "0.4.0", defaults: defaults, clock: { now }, fetch: { v04 })
        #expect(upgraded.available == nil)
    }

    @Test func manualCheckReportsUpdateUpToDateAndFailure() async throws {
        let (defaults, suite) = freshDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let v04 = try #require(Updater.release(fromTag: "v0.4.0"))
        let updater = Updater(currentVersion: "0.3.1", defaults: defaults, fetch: { v04 })
        let res1: Updater.CheckResult = await withCheckedContinuation { cont in
            updater.checkNow { cont.resume(returning: $0) }
        }
        #expect(res1 == .updateAvailable(v04))

        let latest = Updater(currentVersion: "0.4.0", defaults: defaults, fetch: { v04 })
        let res2: Updater.CheckResult = await withCheckedContinuation { cont in
            latest.checkNow { cont.resume(returning: $0) }
        }
        #expect(res2 == .upToDate("0.4.0"))

        let offline = Updater(currentVersion: "0.4.0", defaults: defaults, fetch: { nil })
        let res3: Updater.CheckResult = await withCheckedContinuation { cont in
            offline.checkNow { cont.resume(returning: $0) }
        }
        #expect(res3 == .failed)
    }
}

// MARK: - 请求速度与统计窗口

struct StatsTests {
    let box = Sandbox()

    private func encodeVarint(_ value: UInt64) -> Data {
        var v = value
        var out = Data()
        repeat {
            var byte = UInt8(v & 0x7F)
            v >>= 7
            if v != 0 { byte |= 0x80 }
            out.append(byte)
        } while v != 0
        return out
    }

    private func protoField(_ field: Int, varint: UInt64) -> Data {
        encodeVarint(UInt64(field << 3)) + encodeVarint(varint)
    }

    private func protoField(_ field: Int, bytes: Data) -> Data {
        encodeVarint(UInt64((field << 3) | 2)) + encodeVarint(UInt64(bytes.count)) + bytes
    }

    @Test func claudeParserExtractsTokensSpeedAndTTFT() throws {
        // 故意把 message.type:"message" 放在顶层 type:"assistant" 前面，验证顶层扫描不会被嵌套字段误导
        // user(t=0) -> attachment(t=5s, skipped) -> api-request(t=1s) -> thinking block(t=4s, thinkingDurationMs=2000 => firstOut=2s => TTFT=1s) -> final block(t=6s => latency=5s)
        let lines = [
            #"{"uuid":"u1","message":{"type":"message","content":"hi"},"type":"user","timestamp":"2027-01-15T10:00:00.000Z"}"#,
            #"{"type":"attachment","uuid":"a1","parentUuid":"u1","timestamp":"2027-01-15T10:00:05.000Z"}"#,
            #"{"type":"api-request","id":"req1","timestamp":"2027-01-15T10:00:01.000Z"}"#,
            #"{"parentUuid":"a1","requestRef":"req1","apiBlockIndex":0,"thinkingDurationMs":2000,"message":{"id":"msg_1","type":"message","model":"claude-sonnet-4-5-20250929","content":[{"type":"thinking"}],"usage":{"input_tokens":100,"output_tokens":50,"cache_read_input_tokens":900,"cache_creation_input_tokens":0}},"type":"assistant","uuid":"m1","timestamp":"2027-01-15T10:00:04.000Z"}"#,
            #"{"parentUuid":"m1","apiBlockIndex":1,"message":{"id":"msg_1","type":"message","model":"claude-sonnet-4-5-20250929","content":[{"type":"text"}],"usage":{"input_tokens":100,"output_tokens":400,"cache_read_input_tokens":900,"cache_creation_input_tokens":0}},"type":"assistant","uuid":"m2","timestamp":"2027-01-15T10:00:06.000Z"}"#,
        ].joined(separator: "\n") + "\n"
        box.write(lines, ".claude/projects/demo/s.jsonl")
        let cutoff = ISO8601.parse("2027-01-01T00:00:00Z")!
        let records = ClaudeRequestParser.parse(box.home.appending(path: ".claude/projects/demo/s.jsonl"), cutoff: cutoff)
        #expect(records.count == 1)
        let r = try #require(records.first)
        #expect(r.model == "claude-sonnet-4-5-20250929")
        #expect(r.inputTokens == 100 && r.outputTokens == 400 && r.cacheReadTokens == 900)
        #expect(r.latencyMs == 5000)
        #expect(r.firstTokenMs == 1000)
        #expect(Int((r.tokensPerSecond ?? 0).rounded()) == 80)  // 400 tok / 5s（含首字等待，与 cc-switch 一致）
        #expect(Int(((r.cacheHitRate ?? 0) * 100).rounded()) == 90)
    }

    @Test func codexParserExtractsDeltaTokensTimingAndTTFT() throws {
        let startMs = ISO8601.parseMillis("2027-01-15T10:00:00.000Z")!
        // 含 reasoning_output_tokens（为 output_tokens 的子集，不可双算）以及恢复会话时 total > last 的场景
        let lines = [
            #"{"type":"turn_context","timestamp":"2027-01-15T10:00:00.000Z","payload":{"model":"gpt-5.4"}}"#,
            #"{"type":"event_msg","timestamp":"2027-01-15T10:00:03.000Z","payload":{"type":"item_completed","started_at_ms":\#(startMs + 1500),"item":{"type":"AgentMessage"}}}"#,
            #"{"type":"response_item","timestamp":"2027-01-15T10:00:05.000Z","payload":{"type":"message","role":"assistant"}}"#,
            #"{"type":"event_msg","timestamp":"2027-01-15T10:00:05.000Z","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":5000,"cached_input_tokens":4000,"output_tokens":1300,"reasoning_output_tokens":900,"total_tokens":6300},"last_token_usage":{"input_tokens":1000,"cached_input_tokens":800,"output_tokens":300,"reasoning_output_tokens":200,"total_tokens":1300}}}}"#,
        ].joined(separator: "\n") + "\n"
        box.write(lines, ".codex/sessions/2027/01/15/rollout-1.jsonl")
        let cutoff = ISO8601.parse("2027-01-01T00:00:00Z")!
        let records = CodexRequestParser.parse(box.home.appending(path: ".codex/sessions/2027/01/15/rollout-1.jsonl"), cutoff: cutoff)
        #expect(records.count == 1)
        let r = try #require(records.first)
        #expect(r.model == "gpt-5.4")
        #expect(r.inputTokens == 200)       // 1000 last input - 800 cached（没把父会话 5000 算进来）
        #expect(r.cacheReadTokens == 800)
        #expect(r.outputTokens == 300)      // 未重复累加 reasoning_output_tokens
        #expect(r.latencyMs == 5000)
        #expect(r.firstTokenMs == 1500)
        #expect(Int((r.tokensPerSecond ?? 0).rounded()) == 60)  // 300 tok / 5s
    }

    @Test func agyLedgerAndNativeSQLiteProtobufTimingWorkEndToEnd() throws {
        let now = Date()
        let t1 = ISO8601.plain.format(now - 10)
        let t2 = ISO8601.plain.format(now - 5)
        let session = "sess-123"
        let transcriptRel = ".gemini/antigravity-cli/brain/\(session)/.system_generated/logs/transcript_full.jsonl"
        let lines = [
            #"{"step_index":1,"type":"USER_INPUT","content":"Model Selection changed to Gemini 3.8 Flash (High).","created_at":"\#(t1)"}"#,
            #"{"step_index":2,"type":"PLANNER_RESPONSE","status":"DONE","created_at":"\#(t2)","input_tokens":500,"output_tokens":320,"cache_read_tokens":1500,"cache_write_tokens":0}"#,
        ].joined(separator: "\n") + "\n"
        box.write(lines, transcriptRel)

        // 构造原生 conversations/<session>.db（含 protobuf 字段 20->3 与 1->(11,12,19,21)）
        let dbURL = box.home.appending(path: ".gemini/antigravity-cli/conversations/\(session).db")
        try FileManager.default.createDirectory(at: dbURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        var db: OpaquePointer?
        #expect(sqlite3_open(dbURL.path, &db) == SQLITE_OK)
        #expect(sqlite3_exec(db, "CREATE TABLE steps (idx INTEGER, step_type INTEGER, metadata BLOB); CREATE TABLE gen_metadata (idx INTEGER, data BLOB);", nil, nil, nil) == SQLITE_OK)

        let stepMeta = protoField(20, bytes: protoField(3, varint: 7))
        let durFirst = protoField(1, varint: 1) + protoField(2, varint: 200_000_000)  // 1200ms
        let durStream = protoField(1, varint: 2) + protoField(2, varint: 0)           // 2000ms
        let resp = protoField(11, bytes: durFirst)
            + protoField(12, bytes: durStream)
            + protoField(19, bytes: Data("gemini-pro-orchestrator".utf8))
            + protoField(21, bytes: Data("gemini-4-carbon-high".utf8))
        let genData = protoField(1, bytes: resp)

        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        var stmt: OpaquePointer?
        #expect(sqlite3_prepare_v2(db, "INSERT INTO steps VALUES (2, 15, ?1)", -1, &stmt, nil) == SQLITE_OK)
        stepMeta.withUnsafeBytes { _ = sqlite3_bind_blob(stmt, 1, $0.baseAddress, Int32($0.count), transient) }
        #expect(sqlite3_step(stmt) == SQLITE_DONE)
        sqlite3_finalize(stmt)

        #expect(sqlite3_prepare_v2(db, "INSERT INTO gen_metadata VALUES (7, ?1)", -1, &stmt, nil) == SQLITE_OK)
        genData.withUnsafeBytes { _ = sqlite3_bind_blob(stmt, 1, $0.baseAddress, Int32($0.count), transient) }
        #expect(sqlite3_step(stmt) == SQLITE_DONE)
        sqlite3_finalize(stmt)
        sqlite3_close(db)

        let ledger = AgyLedger(roots: box.paths.agyBrains)
        let totals = ledger.totals(now: now)
        #expect(totals.loaded)
        #expect(totals.today == 2320)

        let store = StatsStore(paths: box.paths)
        let records = store.records(now: now)
        #expect(records.count == 1)
        let r = try #require(records.first)
        #expect(r.tool == .agy)
        #expect(r.model == "gemini-4-carbon-high")
        #expect(r.firstTokenMs == 1200)
        #expect(r.latencyMs == 3200)
        #expect(Int((r.tokensPerSecond ?? 0).rounded()) == 100)  // 320 tok / 3.2s
    }

    @Test func statsSummaryUsesWeightedSpeedAndMedianTTFT() {
        let t = Date(timeIntervalSince1970: 1_900_000_000)
        let records = [
            // 100 tok in 1s (latency=1000ms), ttft=500ms
            RequestRecord(id: "1", tool: .claude, timestamp: t, model: "m", inputTokens: 100, outputTokens: 100,
                          cacheReadTokens: 900, cacheWriteTokens: 0, latencyMs: 1000, firstTokenMs: 500),
            // 900 tok in 19s (latency=19000ms), ttft=1500ms -> 加权总速度 = 1000 / 20 = 50 tok/s（若逐条平均会错成 73.7）
            RequestRecord(id: "2", tool: .codex, timestamp: t, model: "m", inputTokens: 100, outputTokens: 900,
                          cacheReadTokens: 900, cacheWriteTokens: 0, latencyMs: 19000, firstTokenMs: 1500),
            // 输出 < 20 token：不计入速度样本，但计入总请求与 TTFT
            RequestRecord(id: "3", tool: .agy, timestamp: t, model: "m", inputTokens: 50, outputTokens: 10,
                          cacheReadTokens: 0, cacheWriteTokens: 0, latencyMs: 1200, firstTokenMs: 1000),
        ]
        let summary = StatsSummary.aggregate(records)
        #expect(summary.requests == 3)
        #expect(summary.speedSampleCount == 2)
        #expect(Int((summary.tokensPerSecond ?? 0).rounded()) == 50)
        #expect(summary.medianFirstTokenMs == 1000)
        #expect(Format.speed(summary.tokensPerSecond) == "50 tok/s")
        #expect(Format.durationMs(summary.medianFirstTokenMs) == "1.0s")
        #expect(Format.hitRate(summary.cacheHitRate) == "87.8%")
        #expect(summary.topModels.count == 1)
        #expect(summary.topModels[0].tokens == summary.totalTokens)

        let hourly = StatsSummary.buckets(records, range: .today, now: t)
        #expect(hourly.count == 24)
        #expect(hourly.reduce(0) { $0 + $1.tokens } == summary.totalTokens)
        let weekly = StatsSummary.buckets(records, range: .sevenDays, now: t)
        #expect(weekly.count == 7 && weekly.last?.isCurrent == true && weekly.last?.tokens == summary.totalTokens)
    }
}

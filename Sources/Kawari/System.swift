import AppKit
import ServiceManagement
import UniformTypeIdentifiers

extension Bundle {
    /// 作为 .app 运行（swift run / 测试中为 false）。开机启动依赖它。
    var isApp: Bool { bundleURL.pathExtension == "app" }
}

extension Timer {
    /// 在主 run loop 的 common 模式（菜单打开时也会触发）上调度。
    /// - every: 首次触发后按此间隔重复；为 nil 时只触发一次
    @MainActor
    static func onMain(after delay: TimeInterval, every interval: TimeInterval? = nil, tolerance: TimeInterval = 0,
                       _ action: @escaping @MainActor () -> Void) -> Timer {
        let timer = Timer(fire: Date() + delay, interval: interval ?? 0, repeats: interval != nil) { _ in
            MainActor.assumeIsolated(action)
        }
        timer.tolerance = tolerance
        RunLoop.main.add(timer, forMode: .common)
        return timer
    }
}

/// 对系统的副作用。默认真的去做，测试中替换为记录用的替身。
@MainActor
protocol Effects: AnyObject {
    /// 设置任意环境变量（如 CLAUDE_CONFIG_DIR、CODEX_HOME）；nil 表示主账号
    func setEnvironment(_ dir: String?, variable: String)
    /// 用默认终端运行 .command 脚本
    func open(_ script: URL)
    /// 登录用哪个浏览器（bundle id）；nil 表示系统默认浏览器
    var loginBrowser: String? { get }
    /// AGY 钥匙串存储
    var keychain: KeychainStore { get }
    /// 在后台删掉已经没有主人的文件
    func discard(_ items: [URL])
    /// 先退出该目录的登录（Claude Code 会删掉对应的钥匙串条目），成功了再把目录移到废纸篓。
    /// logout 为 false 时直接移走；回调目录是否已移走
    func remove(_ dir: URL, logout: Bool, then done: @escaping @MainActor @Sendable (Bool) -> Void)
    /// 退出 Codex 登录并把目录移到废纸篓
    func removeCodex(_ dir: URL, logout: Bool, then done: @escaping @MainActor @Sendable (Bool) -> Void)
    /// 调用官方 `agy usage --json` 获取当前 AGY 账号的额度
    func fetchAgyUsage(_ done: @escaping @MainActor @Sendable (Data?) -> Void)
}

extension Effects {
    var keychain: KeychainStore { SystemKeychain() }

    func removeCodex(_ dir: URL, logout: Bool, then done: @escaping @MainActor @Sendable (Bool) -> Void) {
        remove(dir, logout: logout, then: done)
    }

    func fetchAgyUsage(_ done: @escaping @MainActor @Sendable (Data?) -> Void) {
        done(nil)
    }
}

@MainActor
final class SystemEffects: Effects {
    /// 按顺序执行，快速连切时最后一次选择一定最后生效
    private let launchctl = DispatchQueue(label: "kawari.launchctl")

    func setEnvironment(_ dir: String?, variable: String) {
        let arguments = dir.map { ["setenv", variable, $0] } ?? ["unsetenv", variable]
        launchctl.async { Self.run("/bin/launchctl", arguments) }
    }

    /// 等排队中的 launchctl 执行完；命令行在退出前调用
    func wait() { launchctl.sync {} }

    func open(_ script: URL) {
        guard let app = Terminal.selected else {
            NSWorkspace.shared.open(script)
            return
        }
        NSWorkspace.shared.open([script], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration())
    }

    var loginBrowser: String? { LoginBrowser.selectedID }

    func discard(_ items: [URL]) {
        Task.detached { for item in items { try? FileManager.default.removeItem(at: item) } }
    }

    func remove(_ dir: URL, logout: Bool, then done: @escaping @MainActor @Sendable (Bool) -> Void) {
        removeToolDir(dir, binary: ToolBinary.path(for: .claude), args: ["auth", "logout"], envVar: "CLAUDE_CONFIG_DIR",
                      logout: logout, then: done)
    }

    func removeCodex(_ dir: URL, logout: Bool, then done: @escaping @MainActor @Sendable (Bool) -> Void) {
        removeToolDir(dir, binary: ToolBinary.path(for: .codex), args: ["logout"], envVar: "CODEX_HOME",
                      logout: logout, then: done)
    }

    func fetchAgyUsage(_ done: @escaping @MainActor @Sendable (Data?) -> Void) {
        let agy = ToolBinary.path(for: .agy)
        Task.detached(priority: .utility) {
            guard let agy else { return await done(nil) }
            let data = Self.capture(agy, ["usage", "--json"], timeout: 15)
            await done(data)
        }
    }

    nonisolated private static func capture(_ path: String, _ arguments: [String], timeout: TimeInterval) -> Data? {
        let process = Process()
        process.executableURL = URL(filePath: path)
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        let done = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in done.signal() }
        guard (try? process.run()) != nil else { return nil }
        // 在后台边读边等，避免输出大于管道缓冲区造成死锁
        final class Box: @unchecked Sendable { var data = Data() }
        let box = Box()
        let reader = DispatchQueue(label: "kawari.capture")
        let readDone = DispatchSemaphore(value: 0)
        reader.async {
            box.data = pipe.fileHandleForReading.readDataToEndOfFile()
            readDone.signal()
        }
        if done.wait(timeout: .now() + timeout) == .timedOut {
            process.terminate()
            _ = done.wait(timeout: .now() + 2)
            return nil
        }
        _ = readDone.wait(timeout: .now() + 2)
        guard process.terminationReason == .exit, process.terminationStatus == 0, !box.data.isEmpty else { return nil }
        return box.data
    }

    private func removeToolDir(_ dir: URL, binary: String?, args: [String], envVar: String, logout: Bool,
                               then done: @escaping @MainActor @Sendable (Bool) -> Void) {
        Task.detached {
            if logout {
                guard let binary else { return await done(false) }
                // npm 装的工具需要同目录的 node；从访达打开的 App 的 PATH 里没有它
                let bin = URL(filePath: binary).resolvingSymlinksInPath().deletingLastPathComponent().path
                let path = [URL(filePath: binary).deletingLastPathComponent().path, bin, "/opt/homebrew/bin", "/usr/local/bin",
                            ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin"].joined(separator: ":")
                let ok = Self.run(binary, args, environment: [envVar: dir.path, "PATH": path], timeout: 30)
                guard ok else { return await done(false) }
            }
            let recycled = (try? await NSWorkspace.shared.recycle([dir])) != nil
            await done(recycled)
        }
    }

    /// 运行并等待结束，返回是否成功退出
    @discardableResult
    nonisolated private static func run(_ path: String, _ arguments: [String], environment: [String: String] = [:],
                                        timeout: TimeInterval? = nil) -> Bool {
        let process = Process()
        process.executableURL = URL(filePath: path)
        process.arguments = arguments
        process.environment = ProcessInfo.processInfo.environment.merging(environment) { $1 }
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let done = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in done.signal() }
        guard (try? process.run()) != nil else { return false }
        if let timeout {
            if done.wait(timeout: .now() + timeout) == .timedOut {
                process.terminate()
                _ = done.wait(timeout: .now() + 2)
                return false
            }
        } else {
            done.wait()
        }
        return process.terminationReason == .exit && process.terminationStatus == 0
    }
}

enum ToolBinary {
    /// 从访达打开的 App 拿不到 shell 的 PATH，每次按 PATH 与常见安装位置现查
    static func path(for tool: Tool) -> String? {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser.path
        let name = tool.commandName
        let fromEnv = (ProcessInfo.processInfo.environment["PATH"] ?? "")
            .split(separator: ":").map { "\($0)/\(name)" }
        var candidates = fromEnv + [
            "\(home)/.local/bin/\(name)",
            "/opt/homebrew/bin/\(name)",
            "/usr/local/bin/\(name)",
            "\(home)/.npm-global/bin/\(name)",
            "\(home)/.bun/bin/\(name)",
            "\(home)/.volta/bin/\(name)",
            "\(home)/.local/share/mise/shims/\(name)",
            "\(home)/.asdf/shims/\(name)",
            "\(home)/Library/pnpm/\(name)",
            "\(home)/Library/Application Support/fnm/aliases/default/bin/\(name)",
            "\(home)/.local/share/fnm/aliases/default/bin/\(name)",
        ]
        // nvm 按版本号降序找最新安装目录
        let nvmRoot = URL(filePath: "\(home)/.nvm/versions/node")
        if let versions = try? fm.contentsOfDirectory(atPath: nvmRoot.path) {
            for version in versions.sorted(by: { $0.localizedStandardCompare($1) == .orderedDescending }) {
                candidates.append("\(nvmRoot.path)/\(version)/bin/\(name)")
            }
        }
        if tool == .claude {
            candidates.insert("\(home)/.claude/local/claude", at: fromEnv.count + 1)
        }
        return candidates.first { fm.isExecutableFile(atPath: $0) }
    }

    /// 命令行用：设好账号目录后按 PATH 换成目标工具进程；成功时不返回，失败返回 errno
    static func exec(_ tool: Tool, dir: URL?, arguments: [String]) -> Int32 {
        if let envVar = tool.envVar {
            if let dir { setenv(envVar, dir.path, 1) } else { unsetenv(envVar) }
        }
        let name = tool.commandName
        execvp(name, ([name] + arguments).map { strdup($0) } + [nil])
        return errno
    }
}

/// 目录里有文件新增、改名或删除时回调（status line 写完用量会改名替换）；
/// 目录本身被删除或改名时自动失效，调用方按 `isAlive` 重建监听
@MainActor
final class DirectoryWatch {
    private var source: DispatchSourceFileSystemObject?
    var isAlive: Bool { source != nil }

    init?(_ url: URL, _ action: @escaping @MainActor () -> Void) {
        let fd = open(url.path, O_EVTONLY)
        guard fd >= 0 else { return nil }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd, eventMask: [.write, .delete, .rename], queue: .main)
        self.source = source
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self, let source = self.source else { return }
                if !source.data.intersection([.delete, .rename]).isEmpty {
                    source.cancel()
                    self.source = nil
                }
                action()
            }
        }
        source.setCancelHandler { close(fd) }
        source.resume()
    }

    deinit { source?.cancel() }
}

@MainActor
enum LoginItem {
    static var enabled: Bool { SMAppService.mainApp.status == .enabled }

    static func toggle() {
        do {
            if enabled { try SMAppService.mainApp.unregister() }
            else { try SMAppService.mainApp.register() }
        } catch {
            NSSound.beep()
        }
    }
}

/// 命令行工具：在 ~/.local/bin 放指向 App 的 kawari 与 kwr 软链接
enum CommandLineTool {
    static var link: URL { dir.appending(path: "kawari") }

    /// 短名，和 kawari 完全一样；被别的程序占了就只装 kawari
    static var short: URL { dir.appending(path: "kwr") }

    private static var dir: URL { FileManager.default.homeDirectoryForCurrentUser.appending(path: ".local/bin") }

    /// 官方安装器把 claude 放在 ~/.local/bin 并加进 PATH；用别的方式装的，这个目录未必在 PATH 里
    static var likelyOnPath: Bool { FileManager.default.isExecutableFile(atPath: dir.appending(path: "claude").path) }

    static var installed: Bool { ours(link) }

    static func ours(_ url: URL) -> Bool { destination(url) == Bundle.main.executablePath }

    private static func destination(_ url: URL) -> String? {
        try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)
    }

    /// 已装就移除，没装就装上；那里若是别人的文件则不动，报错
    static func toggle() throws {
        if installed {
            if ours(short) { try? FileManager.default.removeItem(at: short) }
            return try FileManager.default.removeItem(at: link)
        }
        try place(link)
        try? place(short)
    }

    private static func place(_ url: URL) throws {
        let fm = FileManager.default
        if let destination = destination(url) {
            // 指向别处的旧版 kawari（App 换过位置）可以替换，其他东西不碰
            guard destination.hasSuffix("/Contents/MacOS/Kawari") else { throw CocoaError(.fileWriteFileExists) }
            try fm.removeItem(at: url)
        } else if fm.fileExists(atPath: url.path) {
            throw CocoaError(.fileWriteFileExists)
        }
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.createSymbolicLink(atPath: url.path, withDestinationPath: Bundle.main.executablePath!)
    }
}

/// 登录用哪个终端打开。macOS 没有「默认终端」的设置，默认跟随 .command 文件的打开方式
@MainActor
enum Terminal {
    /// 常见终端；只列出装了、并且能打开 .command 的
    private static let known = [
        "com.apple.Terminal", "com.mitchellh.ghostty", "com.googlecode.iterm2", "dev.warp.Warp-Stable",
        "com.github.wez.wezterm", "net.kovidgoyal.kitty", "co.zeit.hyper",
    ]
    private static let key = "terminal"

    static var installed: [URL] {
        guard let command = UTType(filenameExtension: "command") else { return [] }
        let apps = NSWorkspace.shared.urlsForApplications(toOpen: command)
        return known.compactMap { id in apps.first { Bundle(url: $0)?.bundleIdentifier == id } }
    }

    /// 系统里 .command 默认用的 App
    static var systemDefault: URL? {
        UTType(filenameExtension: "command").flatMap { NSWorkspace.shared.urlForApplication(toOpen: $0) }
    }

    /// nil 表示跟随系统；选过的终端被卸载了也回到跟随系统
    static var selected: URL? {
        guard let id = UserDefaults.standard.string(forKey: key) else { return nil }
        return NSWorkspace.shared.urlForApplication(withBundleIdentifier: id)
    }

    static var selectedID: String? { selected == nil ? nil : UserDefaults.standard.string(forKey: key) }

    static func select(_ app: URL?) {
        UserDefaults.standard.set(app.flatMap { Bundle(url: $0)?.bundleIdentifier }, forKey: key)
    }
}

/// 登录用哪个浏览器。只列支持按目录隔离、并且实测过的；默认跟随系统
@MainActor
enum LoginBrowser {
    private static let known = ["com.google.Chrome", "com.microsoft.edgemac"]
    private static let key = "loginBrowser"

    static var installed: [URL] { known.compactMap(NSWorkspace.shared.urlForApplication(withBundleIdentifier:)) }

    static var systemDefault: URL? { URL(string: "https://claude.ai").flatMap { NSWorkspace.shared.urlForApplication(toOpen: $0) } }

    /// nil 表示跟随系统；选过的浏览器被卸载了也回到跟随系统
    static var selectedID: String? {
        guard let id = UserDefaults.standard.string(forKey: key),
              NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) != nil
        else { return nil }
        return id
    }

    static func select(_ app: URL?) {
        UserDefaults.standard.set(app.flatMap { Bundle(url: $0)?.bundleIdentifier }, forKey: key)
    }
}

/// 界面语言：写进 App 自己的 AppleLanguages，重启后生效。nil 表示跟随系统
@MainActor
enum Language {
    static let choices = [("zh-Hans", "中文"), ("en", "English")]

    static var selected: String? {
        (UserDefaults.standard.persistentDomain(forName: Bundle.main.bundleIdentifier ?? "")?["AppleLanguages"]
            as? [String])?.first
    }

    static func select(_ code: String?) {
        guard code != selected else { return }
        if let code { UserDefaults.standard.set([code], forKey: "AppleLanguages") }
        else { UserDefaults.standard.removeObject(forKey: "AppleLanguages") }
        relaunch()
    }

    /// 等当前进程退出后再打开自己，避免菜单栏里短暂出现两个图标
    private static func relaunch() {
        let task = Process()
        task.executableURL = URL(filePath: "/bin/sh")
        task.arguments = ["-c", "i=0; while kill -0 \(getpid()) 2>/dev/null && [ $i -lt 50 ]; do sleep 0.1; i=$((i+1)); done; /usr/bin/open \"$0\"",
                          Bundle.main.bundlePath]
        try? task.run()
        NSApp.terminate(nil)
    }
}

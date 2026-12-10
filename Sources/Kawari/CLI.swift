import Foundation

/// 命令行：和菜单栏共用同一份账号与额度，切换后菜单栏与已打开的终端都会跟上。
///   kawari [codex|agy]              列出账号与额度（默认 Claude）
///   kawari [codex|agy] use <账号>    按字母、序号或邮箱开头切换
///   kawari [codex|agy] run <账号>    用这个账号启动 claude / codex / agy
///   kawari [codex|agy] status       一行状态，适合放进提示符或 tmux
@MainActor
enum CLI {
    /// 带参数运行，或经由 kawari / kwr 软链接运行时走命令行；从访达打开时没有参数（旧系统可能带 -psn_）
    static var invoked: Bool {
        CommandLine.arguments.dropFirst().contains { !$0.hasPrefix("-psn_") }
            || ["kawari", "kwr"].contains(URL(filePath: CommandLine.arguments[0]).lastPathComponent)
    }

    static func main() -> Int32 {
        // 经由软链接运行时找不到 App 包，本地化和语言设置都失效：按真实路径重新执行，argv 不变
        if Bundle.main.bundleIdentifier == nil, let real = Bundle.main.executableURL?.resolvingSymlinksInPath(),
           real.path != Bundle.main.executablePath {
            execv(real.path, CommandLine.unsafeArgv)
        }
        let rawArgs = Array(CommandLine.arguments.dropFirst())
        let out: (String) -> Void = { print($0) }
        let err: (String) -> Void = { FileHandle.standardError.write(Data(($0 + "\n").utf8)) }
        guard let (tool, args) = parseTool(rawArgs, err: err) else { return 64 }
        let display = QuotaDisplay.current
        if args == ["status"] {
            out(quickStatus(paths: Paths(), tool: tool, display: display))
            return 0
        }
        let effects = SystemEffects()
        let code = runParsed(args, tool: tool, Kawari(effects: effects, maintain: false, tool: tool),
                             display: display, out: out, err: err,
                             launch: { dir, rest in ToolBinary.exec(tool, dir: dir, arguments: rest) })
        effects.wait()
        return code
    }

    /// 解析可选的工具前缀（claude / codex / agy 或 --tool / -t）；不指定时默认 Claude
    static func parseTool(_ args: [String], err: (String) -> Void) -> (tool: Tool, rest: [String])? {
        guard let first = args.first else { return (.claude, []) }
        if let tool = Tool(rawValue: first.lowercased()) {
            return (tool, Array(args.dropFirst()))
        }
        if first == "--tool" || first == "-t" {
            guard args.count >= 2, let tool = Tool(rawValue: args[1].lowercased()) else {
                err(String(localized: "未知工具：\(args.dropFirst().first ?? "")。支持 claude、codex、agy"))
                return nil
            }
            return (tool, Array(args.dropFirst(2)))
        }
        if first.hasPrefix("--tool=") {
            let name = String(first.dropFirst("--tool=".count)).lowercased()
            guard let tool = Tool(rawValue: name) else {
                err(String(localized: "未知工具：\(name)。支持 claude、codex、agy"))
                return nil
            }
            return (tool, Array(args.dropFirst()))
        }
        return (.claude, args)
    }

    /// 返回退出码；输出经由 out / err，测试里可以收集。kawari 用到时才创建（help、用法错误不必读账号）。
    /// launch 启动工具进程，成功时不返回，失败时返回 errno
    static func run(_ rawArgs: [String], _ kawari: @autoclosure () -> Kawari, display: QuotaDisplay = .used,
                    out: (String) -> Void, err: (String) -> Void,
                    launch: ((URL?, [String]) -> Int32)? = nil) -> Int32 {
        guard let (parsedTool, args) = parseTool(rawArgs, err: err) else { return 64 }
        let explicitTool = rawArgs.count != args.count
        return runParsed(args, tool: explicitTool ? parsedTool : nil, kawari(), display: display, out: out, err: err, launch: launch)
    }

    private static func runParsed(_ args: [String], tool explicitTool: Tool?, _ kawari: @autoclosure () -> Kawari,
                                  display: QuotaDisplay = .used,
                                  out: (String) -> Void, err: (String) -> Void,
                                  launch: ((URL?, [String]) -> Int32)? = nil) -> Int32 {
        var cached: Kawari?
        func loadKawari() -> Kawari {
            if let cached { return cached }
            let instance = kawari()
            if let explicitTool, instance.tool != explicitTool {
                instance.selectTool(explicitTool)
            }
            cached = instance
            return instance
        }
        switch args.first {
        case nil, "ls", "list":
            list(loadKawari(), display: display).forEach(out)
        case "use", "switch":
            guard args.count == 2 else {
                err(String(localized: "用法：kawari use <账号>（字母、序号或邮箱开头）"))
                return 64
            }
            return use(args[1], loadKawari(), out: out, err: err)
        case "run":
            let tool = explicitTool ?? loadKawari().tool
            guard args.count >= 2 else {
                if tool == .claude {
                    err(String(localized: "用法：kawari run <账号> [claude 的参数]"))
                } else {
                    err(String(localized: "用法：kawari \(tool.rawValue) run <账号> [\(tool.commandName) 的参数]"))
                }
                return 64
            }
            let instance = loadKawari()
            guard let target = signedIn(args[1], instance, err: err) else { return 1 }
            // AGY 无目录隔离环境变量：先切换全局钥匙串再启动 agy
            if tool == .agy, !instance.activate(target) {
                err(String(localized: "切换失败：无法读写系统钥匙串里的 AGY 凭证"))
                return 1
            }
            // 允许用 -- 隔开目标命令的参数
            let rest = args.dropFirst(2).first == "--" ? args.dropFirst(3) : args.dropFirst(2)
            let runner = launch ?? { dir, pass in ToolBinary.exec(tool, dir: dir, arguments: pass) }
            let error = runner(target.dir, Array(rest))
            guard error != ENOENT else {
                err(String(localized: "找不到 \(tool.commandName)，请确认它在 PATH 里"))
                return 127
            }
            err(String(localized: "无法启动 \(tool.commandName)：\(String(cString: strerror(error)))"))
            return 126
        case "status":
            out(status(loadKawari(), display: display))
        case "help", "-h", "--help":
            out(String(localized: """
            kawari [codex|agy]                 列出账号与额度（默认 Claude）
            kawari [codex|agy] use <账号>       切换账号：字母、序号或邮箱开头
            kawari [codex|agy] run <账号> [参数] 用这个账号启动 claude / codex / agy
            kawari [codex|agy] status          当前账号与 5 小时用量，适合放进提示符或 tmux
            """))
        default:
            err(String(localized: "未知命令：\(args[0])。运行 kawari help 查看用法"))
            return 64
        }
        return 0
    }

    /// 每个账号一行，当前账号前面标 *
    static func list(_ kawari: Kawari, display: QuotaDisplay = .used) -> [String] {
        let now = kawari.now
        let width = kawari.accounts.map { ($0.email ?? "").count }.max() ?? 0
        let planWidth = max(8, kawari.accounts.map { ($0.plan ?? "").count }.max() ?? 0)
        return kawari.accounts.map { account in
            let mark = account.key == kawari.activeKey ? "*" : " "
            let head = "\(mark) \(kawari.letter(account))  "
            guard let email = account.email else { return head + String(localized: "新账号 · 未登录") }
            var line = head + email.padding(toLength: width, withPad: " ", startingAt: 0)
                + "  " + (account.plan ?? "").padding(toLength: planWidth, withPad: " ", startingAt: 0)
            guard let limits = kawari.limits[account.key] else { return line + "  5h   —   7d   —" }
            func percent(_ window: Window?) -> String {
                let shown = display.value(forUsed: window?.used(at: now) ?? 0)
                let value = "\(Int(shown.rounded()))%"
                return String(repeating: " ", count: max(0, 4 - value.count)) + value
            }
            line += "  5h \(percent(limits.fiveHour))  7d \(percent(limits.sevenDay))"
            if let reset = limits.fiveHour?.resets, reset > now {
                line += "  " + String(localized: "\(Format.until(reset, now: now)) 后重置")
            }
            return line
        }
    }

    /// 例如「A 62%」；没有额度数据时只有字母
    static func status(_ kawari: Kawari, display: QuotaDisplay = .used) -> String {
        let active = kawari.active
        let letter = kawari.letter(active)
        return kawari.fiveHour(active).map { "\(letter) \(Int(display.value(forUsed: $0 * 100).rounded()))%" } ?? letter
    }

    /// 极简只读路径：只读 current、账号目录名和当前账号的 usage 文件，不解析 .claude.json 或 .zshrc，适合放进提示符或 tmux
    static func quickStatus(paths: Paths, tool: Tool = .claude, display: QuotaDisplay = .used, clock: () -> Date = Date.init) -> String {
        let current = (try? String(contentsOf: paths.current(for: tool), encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let index: Int
        let key: String
        switch tool {
        case .claude, .codex:
            let dirs = Sharing.secondaryDirs(in: tool == .claude ? paths.accounts : paths.codexAccounts)
            if !current.isEmpty,
               let match = dirs.firstIndex(where: { $0.standardizedFileURL.path == URL(filePath: current).standardizedFileURL.path }) {
                index = match + 1
                key = dirs[match].lastPathComponent
            } else {
                index = 0
                key = Account.primaryKey
            }
        case .agy:
            let keys = AgyVault.secondaryKeys(in: paths.agyAccounts)
            if !current.isEmpty, let match = keys.firstIndex(of: current) {
                index = match + 1
                key = keys[match]
            } else {
                index = 0
                key = Account.primaryKey
            }
        }
        let letter = Kawari.letter(at: index)
        let file = paths.usageFile(for: tool, key: key)
        guard let limits = (try? Data(contentsOf: file)).flatMap(Limits.parse) else { return letter }
        let shown = display.value(forUsed: limits.fiveHour?.used(at: clock()) ?? 0)
        return "\(letter) \(Int(shown.rounded()))%"
    }

    private static func use(_ query: String, _ kawari: Kawari, out: (String) -> Void, err: (String) -> Void) -> Int32 {
        guard let target = signedIn(query, kawari, err: err), let email = target.email else { return 1 }
        guard kawari.activate(target) else {
            if kawari.tool == .agy {
                err(String(localized: "切换失败：无法读写系统钥匙串里的 AGY 凭证"))
            } else {
                err(String(localized: "切换失败：写不进 ~/.config/kawari/current"))
            }
            return 1
        }
        out(String(localized: "已切换到 \(kawari.letter(target)) · \(email)"))
        if kawari.needsIntegrationBanner {
            out(String(localized: "还没接入 Claude Code：在菜单栏打开「接入 Claude Code」后，已打开的终端也会跟着切换"))
        }
        return 0
    }

    /// 按序号、字母、完整邮箱、邮箱开头依次找已登录的账号；找不到时报错并返回 nil
    private static func signedIn(_ query: String, _ kawari: Kawari, err: (String) -> Void) -> Account? {
        let accounts = kawari.accounts, lowered = query.lowercased()
        // 邮箱先找完全相同的；只给开头时必须只对上一个，免得切错
        let prefixed = accounts.filter { $0.email?.lowercased().hasPrefix(lowered) == true }
        let target = Int(query).flatMap { (1...accounts.count).contains($0) ? accounts[$0 - 1] : nil }
            ?? accounts.first { kawari.letter($0).lowercased() == lowered }
            ?? accounts.first { $0.email?.lowercased() == lowered }
            ?? (prefixed.count == 1 ? prefixed[0] : nil)
        guard let target else {
            err(prefixed.count > 1
                ? String(localized: "\(query) 对应不止一个账号，请写得更完整，或用字母")
                : String(localized: "没有找到账号：\(query)"))
            return nil
        }
        guard target.signedIn else {
            err(String(localized: "\(kawari.letter(target)) 还没登录，请在菜单栏里登录"))
            return nil
        }
        return target
    }
}

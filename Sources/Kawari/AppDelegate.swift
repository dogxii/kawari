import AppKit

/// 菜单栏入口。
/// 左键：账号面板 · 右键（或面板里的 ⋯）：菜单
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, NSPopoverDelegate {
    private let kawari = Kawari(tool: Tool.selected)
    private let updater = Updater()
    private var item: NSStatusItem!
    private var icons: [Ring: NSImage] = [:]
    private var nextRefresh: Timer?
    private var watch: DirectoryWatch?
    /// ~/.config/kawari：命令行切换账号时写 current，菜单栏随之更新
    private var supportWatch: DirectoryWatch?

    private lazy var menu: NSMenu = {
        let menu = NSMenu()
        menu.delegate = self
        menu.autoenablesItems = false
        return menu
    }()

    /// 面板在第一次打开时才创建
    private var panel: PanelView?
    private var popover: NSPopover?
    private var statsWindow: StatsWindowController?

    func applicationDidFinishLaunching(_ notification: Notification) {
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = item.button {
            button.target = self
            button.action = #selector(click)
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            button.setAccessibilityLabel("kawari")
        }
        kawari.onChange = { [weak self] in self?.refresh() }
        updater.onChange = { [weak self] in self?.refresh() }
        kawari.restoreEnvironment()
        refresh()
    }

    // MARK: 点击

    @objc private func click() {
        let event = NSApp.currentEvent
        if event?.type == .rightMouseUp || event?.modifierFlags.contains(.control) == true {
            item.menu = menu
            item.button?.performClick(nil)
            item.menu = nil
        } else {
            togglePanel()
        }
    }

    private func togglePanel() {
        if let popover, popover.isShown {
            popover.performClose(nil)
            return
        }
        guard let button = item.button else { return }
        let (panel, popover) = loadPanel()
        kawari.reload()
        kawari.refreshTotals()
        if Bundle.main.isApp { updater.checkIfDue() }
        panel.show()
        popover.contentSize = panel.frame.size
        NSApp.activate()
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        panel.window?.makeFirstResponder(panel)
    }

    private func loadPanel() -> (PanelView, NSPopover) {
        if let panel, let popover { return (panel, popover) }
        let popover = NSPopover()
        popover.behavior = .transient
        popover.delegate = self
        let panel = PanelView(kawari: kawari, menu: menu) { [unowned self] in rowMenu($0) }
        panel.quotaDisplay = QuotaDisplay.current
        panel.updateAvailable = updater.available != nil
        panel.onResize = { [weak popover] in popover?.contentSize = $0 }
        panel.onOpenStats = { [unowned self] in openStats() }
        popover.contentViewController = NSViewController()
        popover.contentViewController?.view = panel
        self.panel = panel
        self.popover = popover
        return (panel, popover)
    }

    func popoverDidClose(_ notification: Notification) {
        panel?.hide()
    }

    private func openStats() {
        popover?.performClose(nil)
        if statsWindow == nil {
            statsWindow = StatsWindowController(paths: kawari.paths)
        }
        statsWindow?.present(tool: kawari.tool)
    }

    // MARK: 菜单栏图标

    /// 当前账号 5 小时窗口的细圆环，中间是账号字母。按 24 档缓存
    private struct Ring: Hashable {
        var step: Int?  // nil：还没有额度数据
        var warn: Bool
        var initial: String
    }

    private func refresh() {
        if kawari.integrated || kawari.tool != .claude {
            if watch?.isAlive != true, FileManager.default.fileExists(atPath: kawari.paths.usage.path) {
                watch = DirectoryWatch(kawari.paths.usage) { [weak self] in self?.kawari.reloadUsage() }
            }
        } else {
            watch = nil
        }
        if supportWatch?.isAlive != true {
            try? FileManager.default.createDirectory(at: kawari.paths.support, withIntermediateDirectories: true)
            supportWatch = DirectoryWatch(kawari.paths.support) { [weak self] in self?.kawari.reloadIfCurrentChanged() }
        }
        let display = QuotaDisplay.current
        panel?.quotaDisplay = display
        panel?.updateAvailable = updater.available != nil
        if popover?.isShown == true { panel?.sync() }
        guard let button = item?.button else { return }

        let active = kawari.active
        let used = kawari.fiveHour(active)
        let shown = used.map { display.value(forUsed: $0 * 100) / 100 }
        let key = Ring(step: shown.map { Int(($0 * 24).rounded()) }, warn: (used ?? 0) >= 0.8,
                       initial: kawari.letter(active))
        if icons[key] == nil { icons[key] = Self.ring(key) }
        button.image = icons[key]
        button.setAccessibilityLabel("kawari · \(kawari.tool.shortName)")
        button.setAccessibilityValue([
            active.email,
            shown.map { value in
                let pct = Int((value * 100).rounded())
                return display == .remaining
                    ? String(localized: "5 小时额度剩余 \(pct)%")
                    : String(localized: "5 小时额度已用 \(pct)%")
            },
        ].compactMap { $0 }.joined(separator: "，"))

        // 到下一次窗口重置时刷新，平时不唤醒
        nextRefresh?.invalidate()
        nextRefresh = nil
        if let reset = kawari.nextReset() {
            nextRefresh = .onMain(after: reset.timeIntervalSinceNow + 1, tolerance: 10) { [weak self] in self?.refresh() }
        }
    }

    private static func ring(_ ring: Ring) -> NSImage {
        let image = NSImage(size: CGSize(width: 18, height: 18), flipped: false) { rect in
            let circle = rect.insetBy(dx: 1.5, dy: 1.5)
            let center = CGPoint(x: circle.midX, y: circle.midY), radius = circle.width / 2
            let track = NSBezierPath(ovalIn: circle)
            track.lineWidth = 1.5
            NSColor.labelColor.withAlphaComponent(0.3).setStroke()
            track.stroke()
            if let step = ring.step, step > 0 {
                let arc = NSBezierPath()
                arc.appendArc(withCenter: center, radius: radius, startAngle: 90,
                              endAngle: 90 - 360 * CGFloat(step) / 24, clockwise: true)
                arc.lineWidth = 2
                arc.lineCapStyle = .round
                (ring.warn ? NSColor.systemOrange : NSColor.labelColor).setStroke()
                arc.stroke()
            }
            let font = NSFont.systemFont(ofSize: 8.5, weight: .bold)
            let letter = NSAttributedString(string: ring.initial, attributes: [.font: font, .foregroundColor: NSColor.labelColor])
            let size = letter.size()
            letter.draw(at: CGPoint(x: center.x - size.width / 2, y: center.y - size.height / 2 + 0.5))
            return true
        }
        image.isTemplate = !ring.warn
        return image
    }

    // MARK: 菜单

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        menu.addItem(Item(String(localized: "添加 \(kawari.tool.shortName) 账号…")) { [unowned self] in
            do { try kawari.addAccount() } catch { NSSound.beep() }
        })
        let toolsMenu = NSMenu()
        for candidate in Tool.allCases {
            toolsMenu.addItem(Item(candidate.displayName, on: candidate == kawari.tool) { [unowned self] in
                kawari.selectTool(candidate)
                if Bundle.main.isApp { Tool.select(candidate) }
                kawari.refreshTotals()
            })
        }
        let toolItem = NSMenuItem(title: String(localized: "当前工具"), action: nil, keyEquivalent: "")
        toolItem.submenu = toolsMenu
        menu.addItem(toolItem)
        if kawari.tool != .claude, kawari.active.signedIn {
            menu.addItem(Item(String(localized: "刷新额度")) { [unowned self] in kawari.forceRefreshQuota() })
        }
        menu.addItem(Item(String(localized: "用量与请求统计…")) { [unowned self] in openStats() })
        menu.addItem(.separator())
        menu.addItem(Item(String(localized: "接入 Claude Code"), on: kawari.integrated) { [unowned self] in
            let enable = !kawari.integrated
            do {
                try kawari.setIntegrated(enable)
            } catch {
                let alert = NSAlert(error: error)
                if enable {
                    alert.messageText = String(localized: "无法接入 Claude Code")
                    alert.informativeText = error.localizedDescription + "\n\n" + String(localized: "kawari 已撤回这次的改动。")
                }
                NSApp.activate()
                alert.runModal()
            }
        })
        if Bundle.main.isApp {
            menu.addItem(Item(String(localized: "开机启动"), on: LoginItem.enabled) { LoginItem.toggle() })
            menu.addItem(Item(String(localized: "命令行工具"), on: CommandLineTool.installed) { [unowned self] in toggleCommandLineTool() })
            // 装了不止一个终端时，可以选登录用哪个
            let terminals = Terminal.installed
            if terminals.count > 1 {
                menu.addItem(appChooser(String(localized: "登录用的终端"), system: Terminal.systemDefault,
                                        current: Terminal.selectedID, apps: terminals, select: Terminal.select))
            }
            let browsers = LoginBrowser.installed
            if !browsers.isEmpty {
                menu.addItem(appChooser(String(localized: "登录用的浏览器"), system: LoginBrowser.systemDefault,
                                        current: LoginBrowser.selectedID, apps: browsers,
                                        note: String(localized: "选 Chrome 或 Edge 时，每个账号单独保存登录状态"),
                                        select: LoginBrowser.select))
            }
            let quotaMenu = NSMenu()
            let currentDisplay = QuotaDisplay.current
            quotaMenu.addItem(Item(String(localized: "已用额度"), on: currentDisplay == .used) { [unowned self] in
                QuotaDisplay.select(.used)
                refresh()
            })
            quotaMenu.addItem(Item(String(localized: "剩余额度"), on: currentDisplay == .remaining) { [unowned self] in
                QuotaDisplay.select(.remaining)
                refresh()
            })
            let quotaItem = NSMenuItem(title: String(localized: "额度显示"), action: nil, keyEquivalent: "")
            quotaItem.submenu = quotaMenu
            menu.addItem(quotaItem)
            let refreshMenu = NSMenu()
            let currentRefresh = QuotaRefresh.current
            for option in QuotaRefresh.allCases {
                if option == .manual { refreshMenu.addItem(.separator()) }
                refreshMenu.addItem(Item(option.title, on: currentRefresh == option) {
                    QuotaRefresh.select(option)
                })
            }
            refreshMenu.addItem(.separator())
            refreshMenu.addItem(NSMenuItem(title: String(localized: "打开面板或切换 AGY 账号时按此间隔刷新"), action: nil, keyEquivalent: ""))
            let refreshItem = NSMenuItem(title: String(localized: "自动刷新额度"), action: nil, keyEquivalent: "")
            refreshItem.submenu = refreshMenu
            menu.addItem(refreshItem)
            let languages = NSMenu()
            let selected = Language.selected
            languages.addItem(Item(String(localized: "跟随系统"), on: selected == nil) { Language.select(nil) })
            languages.addItem(.separator())
            for (code, name) in Language.choices {
                languages.addItem(Item(name, on: selected == code) { Language.select(code) })
            }
            let language = NSMenuItem(title: String(localized: "语言"), action: nil, keyEquivalent: "")
            language.submenu = languages
            menu.addItem(language)
        }
        menu.addItem(.separator())
        if let release = updater.available {
            menu.addItem(Item(String(localized: "发现新版本 \(release.tag)…")) {
                NSWorkspace.shared.open(release.url)
            })
        }
        let checkItem = Item(updater.checking ? String(localized: "正在检查更新…") : String(localized: "检查更新…")) {
            [unowned self] in checkForUpdates()
        }
        checkItem.isEnabled = !updater.checking
        menu.addItem(checkItem)
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        menu.addItem(Item(["kawari", version, "· GitHub"].compactMap { $0 }.joined(separator: " ")) {
            NSWorkspace.shared.open(Updater.repoURL)
        })
        menu.addItem(Item(String(localized: "退出 kawari"), key: "q") { NSApp.terminate(nil) })
    }

    private func checkForUpdates() {
        updater.checkNow { result in
            let alert = NSAlert()
            switch result {
            case .updateAvailable(let release):
                alert.messageText = String(localized: "发现新版本 \(release.tag)")
                alert.informativeText = String(localized: "当前版本 \(self.updater.currentVersionString)，可以前往 GitHub 下载最新版本。")
                alert.addButton(withTitle: String(localized: "前往下载"))
                alert.addButton(withTitle: String(localized: "稍后"))
                NSApp.activate()
                if alert.runModal() == .alertFirstButtonReturn {
                    NSWorkspace.shared.open(release.url)
                }
            case .upToDate(let current):
                alert.messageText = String(localized: "已是最新版本")
                alert.informativeText = String(localized: "kawari \(current) 已经是最新版本。")
                NSApp.activate()
                alert.runModal()
            case .failed:
                alert.messageText = String(localized: "无法检查更新")
                alert.informativeText = String(localized: "请检查网络连接，或直接前往 GitHub 查看新版本。")
                alert.addButton(withTitle: String(localized: "打开 GitHub"))
                alert.addButton(withTitle: String(localized: "好"))
                NSApp.activate()
                if alert.runModal() == .alertFirstButtonReturn {
                    NSWorkspace.shared.open(Updater.latestURL)
                }
            }
        }
    }

    /// 跟随系统，或者选一个装了的 App。note 没有动作，菜单会把它显示成灰色的说明
    private func appChooser(_ title: String, system: URL?, current: String?, apps: [URL], note: String? = nil,
                            select: @escaping @MainActor (URL?) -> Void) -> NSMenuItem {
        func name(_ app: URL) -> String {
            FileManager.default.displayName(atPath: app.path).replacingOccurrences(of: ".app", with: "")
        }
        let choices = NSMenu()
        let follow = system.map { String(localized: "跟随系统（\(name($0))）") } ?? String(localized: "跟随系统")
        choices.addItem(Item(follow, on: current == nil) { select(nil) })
        choices.addItem(.separator())
        for app in apps {
            choices.addItem(Item(name(app), on: Bundle(url: app)?.bundleIdentifier == current) { select(app) })
        }
        if let note {
            choices.addItem(.separator())
            choices.addItem(NSMenuItem(title: note, action: nil, keyEquivalent: ""))
        }
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.submenu = choices
        return item
    }

    private func toggleCommandLineTool() {
        let alert = NSAlert()
        do {
            try CommandLineTool.toggle()
            guard CommandLineTool.installed else { return }
            let dir = (CommandLineTool.link.deletingLastPathComponent().path as NSString).abbreviatingWithTildeInPath
            alert.messageText = String(localized: "已安装到 \(dir)")
            alert.informativeText = String(localized: "在终端里运行 kawari 查看账号与额度，kawari use B 切换账号。")
            if CommandLineTool.ours(CommandLineTool.short) {
                alert.informativeText += " " + String(localized: "也可以用短名 kwr，比如 kwr run B。")
            }
            if !CommandLineTool.likelyOnPath {
                alert.informativeText += "\n\n" + String(localized: "如果终端提示找不到 kawari，把 \(dir) 加进 PATH。")
            }
        } catch {
            alert.messageText = String(localized: "没能安装命令行工具")
            alert.informativeText = (error as? CocoaError)?.code == .fileWriteFileExists
                ? String(localized: "\(CommandLineTool.link.path) 已经存在，kawari 没有改动它。") : error.localizedDescription
        }
        NSApp.activate()
        alert.runModal()
    }

    /// 账号行的右键菜单
    private func rowMenu(_ account: Account) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        if kawari.pending == account.key {
            menu.addItem(Item(String(localized: "取消登录")) { [unowned self] in kawari.cancelLogin() })
        } else {
            menu.addItem(Item(account.signedIn ? String(localized: "重新登录…") : String(localized: "登录…")) {
                [unowned self] in kawari.login(account)
            })
        }
        let folder: URL = switch kawari.tool {
        case .claude: account.dir ?? kawari.paths.primary
        case .codex: account.dir ?? kawari.paths.codexPrimary
        case .agy: kawari.paths.agyHome
        }
        menu.addItem(Item(String(localized: "在访达中显示")) {
            NSWorkspace.shared.activateFileViewerSelecting([folder])
        })
        if !account.isPrimary {
            menu.addItem(.separator())
            menu.addItem(Item(String(localized: "移除账号…")) { [unowned self] in confirmRemove(account) })
        }
        return menu
    }

    private func confirmRemove(_ account: Account) {
        let alert = NSAlert()
        alert.messageText = String(localized: "移除 \(account.email ?? String(localized: "这个账号"))？")
        alert.informativeText = kawari.tool == .agy
            ? String(localized: "会删除 kawari 为它保存的登录快照与浏览器数据。会话记录与设置是共用的，不受影响。")
            : String(localized: "会退出它的登录，把它的目录移到废纸篓，并删除 kawari 为它保留的浏览器数据。会话记录与设置是共用的，不受影响。")
        alert.addButton(withTitle: String(localized: "移除"))
        alert.addButton(withTitle: String(localized: "取消"))
        alert.buttons[0].hasDestructiveAction = true
        NSApp.activate()
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        kawari.remove(account) { [weak self] removed in if !removed { self?.removeFailed(account) } }
    }

    /// 退出登录或移到废纸篓失败（比如找不到 claude）：目录还留着，让用户决定是否直接移走
    private func removeFailed(_ account: Account) {
        let alert = NSAlert()
        alert.messageText = String(localized: "没能移除 \(account.email ?? String(localized: "这个账号"))")
        alert.informativeText = String(localized: "退出登录时出错，目录已保留。仍然移除会跳过退出登录，它在钥匙串里的登录凭证可能会留下。")
        alert.addButton(withTitle: String(localized: "仍然移除"))
        alert.addButton(withTitle: String(localized: "取消"))
        alert.buttons[0].hasDestructiveAction = true
        NSApp.activate()
        if alert.runModal() == .alertFirstButtonReturn { kawari.remove(account, force: true) }
    }
}

@MainActor
final class Item: NSMenuItem {
    private let handler: @MainActor () -> Void

    init(_ title: String, on: Bool = false, key: String = "", _ handler: @escaping @MainActor () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(fire), keyEquivalent: key)
        target = self
        state = on ? .on : .off
    }

    required init(coder: NSCoder) { fatalError() }

    @objc private func fire() { handler() }
}

import AppKit

/// 面板，自上而下：
/// - 当前账号：身份与 5 小时 / 7 天两组额度（最常看的放最上面、最大）
/// - 账号：全部账号，点击或按字母键切换，右侧两个圆环是各自的 5 小时、7 天额度；
///   悬停时旁边弹出它的额度卡片，不用切过去也能看什么时候重置
/// - Token 用量：今天、7 天与近 14 天趋势
/// - 操作：添加账号、设置
///
/// 面板背景是半透明材质，文字只用一级、二级文字色，保证看得清。
@MainActor
final class PanelView: NSView {
    static let width: CGFloat = 268
    /// 内容边线：文字、图标都对齐到左右 14pt
    static let inset: CGFloat = 14
    /// 带底色的块（横幅、提示、行的悬停底色）比内容边线各宽出 8pt，里面的内容仍落在边线上
    static let bleed: CGFloat = 8
    /// 分隔线上下的留白
    private static let gap: CGFloat = 11

    private let kawari: Kawari
    private let more: NSMenu
    private let rowMenu: (Account) -> NSMenu
    private var banner: Banner?
    private let summary = Summary()
    private var rows: [AccountRow] = []
    private let usage = UsageView()
    private let footer = Footer()
    private var separators: [CGFloat] = []
    private var accountsTitle: CGFloat = 0
    private var ticker: Timer?
    private let card = HoverCard()
    private var hoveredKey: String?
    var quotaDisplay: QuotaDisplay = .used { didSet { if quotaDisplay != oldValue { sync() } } }
    var updateAvailable = false { didSet { if updateAvailable != oldValue { footer.updateAvailable = updateAvailable } } }
    var onResize: (NSSize) -> Void = { _ in }
    var onOpenStats: () -> Void = {}

    init(kawari: Kawari, menu: NSMenu, rowMenu: @escaping (Account) -> NSMenu) {
        self.kawari = kawari
        more = menu
        self.rowMenu = rowMenu
        super.init(frame: CGRect(x: 0, y: 0, width: Self.width, height: 100))
        self.menu = menu
        [summary, usage, footer].forEach(addSubview)
        summary.onCycleTool = { [unowned self] in switchTool(kawari.tool.next) }
        summary.onSelectTool = { [unowned self] in switchTool($0) }
        usage.onClick = { [unowned self] in onOpenStats() }
        footer.onAdd = { [unowned self] in add() }
        footer.onMore = { [unowned self] button in
            more.popUp(positioning: nil, at: CGPoint(x: 0, y: button.bounds.maxY + 4), in: button)
        }
    }

    private func switchTool(_ tool: Tool) {
        hoveredKey = nil
        updateCard()
        kawari.selectTool(tool)
        if Bundle.main.isApp { Tool.select(tool) }
        sync()
        kawari.refreshTotals()
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    /// 面板打开期间每 30 秒刷新倒计时，关闭即停
    func show() {
        sync()
        ticker?.invalidate()
        ticker = .onMain(after: 30, every: 30, tolerance: 5) { [weak self] in self?.sync() }
    }

    func hide() {
        ticker?.invalidate()
        ticker = nil
        hoveredKey = nil
        summary.resetHover()
        rows.forEach { $0.resetHover() }
        usage.resetHover()
        footer.resetHover()
        updateCard()
    }

    private func updateCard() {
        guard let key = hoveredKey, let limits = kawari.limits[key],
              let index = kawari.accounts.firstIndex(where: { $0.key == key }), index < rows.count
        else { return card.dismiss() }
        card.present(limits, display: quotaDisplay, now: kawari.now, beside: rows[index])
    }

    func sync() {
        let accounts = kawari.accounts, now = kawari.now
        let active = kawari.active
        summary.update(active, letter: kawari.letter(active), limits: kawari.limits[active.key],
                       integrated: !kawari.needsIntegrationBanner, tool: kawari.tool,
                       display: quotaDisplay, now: now)
        summary.contextMenu = { [unowned self] in rowMenu(active) }

        if rows.count != accounts.count {
            rows.forEach { $0.removeFromSuperview() }
            rows = accounts.map { _ in AccountRow() }
            rows.forEach(addSubview)
        }
        for (row, account) in zip(rows, accounts) {
            row.update(account, letter: kawari.letter(account), active: account.key == kawari.activeKey,
                       pending: kawari.pending == account.key, limits: kawari.limits[account.key],
                       display: quotaDisplay, now: now)
            row.onClick = { [unowned self] in
                if kawari.pending == account.key { kawari.cancelLogin() } else { kawari.activate(account) }
            }
            row.contextMenu = { [unowned self] in
                hoveredKey = nil
                updateCard()
                return rowMenu(account)
            }
            // 从一行移到下一行时，离开可能晚于进入：只有还停在这一行才清掉
            row.onHover = { [unowned self] inside in
                if inside { hoveredKey = account.key } else if hoveredKey == account.key { hoveredKey = nil }
                updateCard()
            }
        }

        if !kawari.needsIntegrationBanner {
            banner?.removeFromSuperview()
            banner = nil
        } else {
            if banner == nil {
                let banner = Banner()
                banner.onConnect = { [unowned self] in connect() }
                addSubview(banner)
                self.banner = banner
            }
            banner?.tool = kawari.tool
        }
        usage.update(kawari.totals)
        layoutPanel()
        updateCard()
        needsDisplay = true
    }

    /// 各块的高度都是内容的实际高度，块之间统一用分隔线加上下 gap 隔开
    private func layoutPanel() {
        let width = Self.width, outer = Self.inset - Self.bleed
        var y: CGFloat = 12
        separators = []
        func separate() {
            separators.append(y + Self.gap)
            y += Self.gap * 2 + 1
        }

        if let banner {
            banner.frame = CGRect(x: outer, y: y - 4, width: width - outer * 2, height: Banner.height)
            y += Banner.height + 8
        }
        summary.frame = CGRect(x: 0, y: y, width: width, height: summary.height)
        y += summary.height
        separate()

        accountsTitle = y
        y += 21 - AccountRow.padding  // 与「Token 用量」一样，标题下 21pt 开始内容
        for row in rows {
            row.frame = CGRect(x: outer, y: y, width: width - outer * 2, height: AccountRow.height)
            y += AccountRow.height
        }
        y -= AccountRow.padding
        separate()

        usage.frame = CGRect(x: outer, y: y - UsageView.padding, width: width - outer * 2,
                             height: UsageView.height + UsageView.padding * 2)
        y += UsageView.height
        separate()

        // 按钮在操作栏里垂直居中，操作栏上下各留出与 gap 相当的空白
        footer.frame = CGRect(x: 0, y: y - Self.gap + 2, width: width, height: Footer.height)
        let size = CGSize(width: width, height: footer.frame.maxY)
        if frame.size != size {
            setFrameSize(size)
            onResize(size)
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        let hairline = 1 / (window?.backingScaleFactor ?? 2)
        // 不用 separatorColor：面板半透明，它在深色背景前会显得发白；和进度条底槽同一种灰
        NSColor.labelColor.withAlphaComponent(0.1).setFill()
        for y in separators { CGRect(x: Self.inset, y: y, width: bounds.width - Self.inset * 2, height: hairline).fill() }
        Text.section(String(localized: "账号"), at: CGPoint(x: Self.inset, y: accountsTitle))
    }

    private func add() {
        do { try kawari.addAccount() } catch { NSSound.beep() }
    }

    private func connect() {
        do {
            try kawari.setIntegrated(true)
        } catch {
            let alert = NSAlert(error: error)
            alert.messageText = String(localized: "无法接入 Claude Code")
            alert.informativeText = error.localizedDescription + "\n\n" + String(localized: "kawari 已撤回这次的改动。")
            NSApp.activate()
            alert.runModal()
        }
    }

    /// 按账号字母（A、B、C…）或数字 1–9 直接切换
    override func keyDown(with event: NSEvent) {
        guard event.modifierFlags.intersection([.command, .control, .option]).isEmpty else {
            return super.keyDown(with: event)
        }
        let key = (event.charactersIgnoringModifiers ?? "").uppercased()
        let index = Int(key).map { $0 - 1 } ?? kawari.accounts.firstIndex { kawari.letter($0) == key }
        if let index, kawari.accounts.indices.contains(index) {
            kawari.activate(kawari.accounts[index])
        } else {
            super.keyDown(with: event)
        }
    }
}

/// 额度颜色：平时强调色，超过 80% 橙色，超过 95% 红色
@MainActor
private func meterColor(_ used: Double, calm: NSColor = .controlAccentColor) -> NSColor {
    used >= 95 ? .systemRed : used >= 80 ? .systemOrange : calm
}

/// 账号字母：当前账号实心强调色，其余浅底深字；未登录是虚线框
@MainActor
private func drawBadge(_ letter: String, in rect: CGRect, active: Bool, signedIn: Bool, font: NSFont) {
    let radius = rect.width * 0.28
    let shape = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
    let color: NSColor
    if !signedIn {
        shape.lineWidth = 1
        shape.setLineDash([2, 2], count: 2, phase: 0)
        NSColor.secondaryLabelColor.setStroke()
        shape.stroke()
        color = .secondaryLabelColor
    } else if active {
        NSColor.controlAccentColor.setFill()
        shape.fill()
        color = .white
    } else {
        NSColor.labelColor.withAlphaComponent(0.1).setFill()
        shape.fill()
        color = .labelColor
    }
    let size = (letter as NSString).size(withAttributes: [.font: font])
    (letter as NSString).draw(at: CGPoint(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2),
                              withAttributes: [.font: font, .foregroundColor: color])
}

/// 过了重置时间，或者 Claude Code 重置后去掉了这个窗口，都算已重置
private func resetCaption(_ window: Window?, now: Date) -> String {
    guard let window, window.resets > now else { return String(localized: "已重置，额度充足") }
    return String(localized: "\(Format.until(window.resets, now: now)) 后重置")
}

/// 标题与百分比一行，粗一点的进度条，下面一行写什么时候重置；共 45pt 高
@MainActor
private func drawMeter(_ title: String, _ window: Window?, y: CGFloat, left: CGFloat, right: CGFloat,
                       display: QuotaDisplay = .used, now: Date) {
    let used = window?.used(at: now) ?? 0
    let shown = display.value(forUsed: used)
    Text.draw(title, Text.label, .labelColor, in: CGRect(x: left, y: y, width: 120, height: 16))
    Text.draw("\(Int(shown.rounded()))%", Text.percent, used >= 80 ? meterColor(used) : .labelColor,
              in: CGRect(x: right - 70, y: y - 1, width: 70, height: 17), align: .right)

    let track = CGRect(x: left, y: y + 20, width: right - left, height: 6)
    NSColor.labelColor.withAlphaComponent(0.1).setFill()
    NSBezierPath(roundedRect: track, xRadius: 3, yRadius: 3).fill()
    if shown > 0 {
        meterColor(used).setFill()
        var fill = track
        fill.size.width = max(track.width * shown / 100, track.height)
        NSBezierPath(roundedRect: fill, xRadius: 3, yRadius: 3).fill()
    }
    Text.draw(resetCaption(window, now: now), Text.caption, .secondaryLabelColor,
              in: CGRect(x: left, y: y + 30, width: right - left, height: 15))
}

// MARK: - 当前账号

@MainActor
private final class Summary: NSView {
    private var account = Account(key: "", dir: nil)
    private var letter = "A"
    private var limits: Limits?
    private var integrated = false
    private var tool: Tool = .claude
    private var display: QuotaDisplay = .used
    private var now = Date()
    private let toolButton = ToolButton()
    var contextMenu: () -> NSMenu = { NSMenu() }
    var onCycleTool: () -> Void = {}
    var onSelectTool: (Tool) -> Void = { _ in }

    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        toolButton.onClick = { [unowned self] in onCycleTool() }
        toolButton.onSelect = { [unowned self] in onSelectTool($0) }
        addSubview(toolButton)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        let side: CGFloat = 26
        toolButton.frame = CGRect(x: bounds.width - PanelView.inset - side + 3, y: 0, width: side, height: side)
    }

    func resetHover() { toolButton.resetHover() }

    /// 有额度：身份 + 额度条（有第二组额度时增高）；接入后还没数据或未登录：身份 + 提示；未接入（顶部已有横幅）或 AGY 已登录无本地额度：只有身份
    var height: CGFloat {
        if account.signedIn, let limits { return limits.extra != nil ? 197 : 141 }
        if account.signedIn && (!integrated || tool == .agy) { return 26 }
        return 70
    }

    func update(_ account: Account, letter: String, limits: Limits?, integrated: Bool, tool: Tool,
                display: QuotaDisplay, now: Date) {
        self.account = account
        self.letter = letter
        self.limits = limits
        self.integrated = integrated
        self.tool = tool
        self.display = display
        self.now = now
        toolButton.tool = tool
        needsDisplay = true
    }

    override func menu(for event: NSEvent) -> NSMenu? { contextMenu() }

    override func draw(_ dirtyRect: NSRect) {
        let left = PanelView.inset, right = bounds.width - PanelView.inset
        drawBadge(letter, in: CGRect(x: left, y: 0, width: 26, height: 26), active: true,
                  signedIn: account.signedIn, font: Text.badgeLarge)
        let textWidth = right - left - 36 - 30  // 给右上角工具切换图标留出空间
        let title = account.email ?? String(localized: "未登录")
        Text.draw(title, Text.headline, .labelColor, in: CGRect(x: left + 36, y: -1, width: textWidth, height: 18))
        let detail = [account.plan, String(localized: "当前账号")].compactMap { $0 }.joined(separator: " · ")
        Text.draw(detail, Text.caption, .secondaryLabelColor, in: CGRect(x: left + 36, y: 16, width: textWidth, height: 15))

        guard account.signedIn, let limits else {
            guard !account.signedIn || (integrated && tool != .agy) else { return }
            let hint: String
            if !account.signedIn {
                hint = String(localized: "右键这里登录")
            } else if tool == .codex {
                hint = String(localized: "用这个账号运行一次 Codex 后显示额度")
            } else {
                hint = String(localized: "用这个账号运行一次 Claude Code 后显示额度")
            }
            let box = CGRect(x: left - PanelView.bleed, y: 40, width: right - left + PanelView.bleed * 2, height: 30)
            NSColor.labelColor.withAlphaComponent(0.05).setFill()
            NSBezierPath(roundedRect: box, xRadius: 7, yRadius: 7).fill()
            Text.draw(hint, Text.caption, .secondaryLabelColor, in: box.insetBy(dx: 10, dy: 8), align: .center)
            return
        }
        drawMeter(String(localized: "5 小时"), limits.fiveHour, y: 40, left: left, right: right, display: display, now: now)
        drawMeter(String(localized: "7 天"), limits.sevenDay, y: 96, left: left, right: right, display: display, now: now)
        if let extra = limits.extra {
            drawMeter("Claude / GPT", extra, y: 152, left: left, right: right, display: display, now: now)
        }
    }
}

/// 面板右上角的工具切换图标：左键在 Claude → Codex → AGY 间轮切，右键可直接选择
@MainActor
private final class ToolButton: NSView {
    var tool: Tool = .claude {
        didSet {
            toolTip = String(localized: "\(tool.displayName) · 点击切换到 \(tool.next.displayName)")
            setAccessibilityRole(.button)
            setAccessibilityLabel(tool.displayName)
            setAccessibilityHelp(toolTip)
            needsDisplay = true
        }
    }
    var onClick: () -> Void = {}
    var onSelect: (Tool) -> Void = { _ in }
    private var hovered = false { didSet { if hovered != oldValue { needsDisplay = true } } }
    private var pressed = false { didSet { if pressed != oldValue { needsDisplay = true } } }

    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        let current = tool
        tool = current
    }

    required init?(coder: NSCoder) { fatalError() }

    func resetHover() {
        hovered = false
        pressed = false
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.filter { $0.owner === self }.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }

    override func mouseEntered(with event: NSEvent) { hovered = true }
    override func mouseExited(with event: NSEvent) { hovered = false; pressed = false }
    override func mouseDown(with event: NSEvent) { pressed = true }
    override func mouseUp(with event: NSEvent) {
        let inside = bounds.contains(convert(event.locationInWindow, from: nil))
        pressed = false
        if inside { onClick() }
    }

    override func accessibilityPerformPress() -> Bool {
        onClick()
        return true
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = NSMenu()
        menu.autoenablesItems = false
        for candidate in Tool.allCases {
            menu.addItem(Item(candidate.displayName, on: candidate == tool) { [weak self] in
                self?.onSelect(candidate)
            })
        }
        return menu
    }

    override func draw(_ dirtyRect: NSRect) {
        if hovered || pressed {
            NSColor.labelColor.withAlphaComponent(pressed ? 0.14 : 0.08).setFill()
            NSBezierPath(roundedRect: bounds, xRadius: 7, yRadius: 7).fill()
        }
        ToolIcon.draw(tool, in: bounds.insetBy(dx: 5, dy: 5))
    }
}

/// Claude / Codex / Antigravity 官方 24×24 矢量标志与品牌色（面板与统计窗口共用）
@MainActor
enum ToolIcon {
    static func color(for tool: Tool) -> NSColor {
        switch tool {
        case .claude: NSColor(srgbRed: 0.851, green: 0.467, blue: 0.341, alpha: 1)  // #D97757
        case .codex: .labelColor
        case .agy: NSColor(srgbRed: 0.259, green: 0.522, blue: 0.957, alpha: 1)     // #4285F4
        }
    }

    static func draw(_ tool: Tool, in rect: CGRect, tint: NSColor? = nil) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let path: CGPath = switch tool {
        case .claude: claudePath
        case .codex: codexPath
        case .agy: agyPath
        }
        ctx.saveGState()
        ctx.translateBy(x: rect.minX, y: rect.minY)
        ctx.scaleBy(x: rect.width / 24, y: rect.height / 24)
        ctx.addPath(path)
        ctx.setFillColor((tint ?? color(for: tool)).cgColor)
        ctx.fillPath()
        ctx.restoreGState()
    }

    // 官方 24×24 矢量路径（Simple Icons / 官方品牌标志）
    private static let claudePath = SVGPath.parse(
        "m4.714 15.956l4.718-2.648l.079-.23l-.08-.128h-.23l-.79-.048l-2.695-.073l-2.337-.097l-2.265-.122l-.57-.121l-.535-.704l.055-.353l.48-.321l.685.06l1.518.104l2.277.157l1.651.098l2.447.255h.389l.054-.158l-.133-.097l-.103-.098l-2.356-1.596l-2.55-1.688l-1.336-.972l-.722-.491L2 6.223l-.158-1.008l.656-.722l.88.06l.224.061l.893.686l1.906 1.476l2.49 1.833l.364.304l.146-.104l.018-.072l-.164-.274l-1.354-2.446l-1.445-2.49l-.644-1.032l-.17-.619a3 3 0 0 1-.103-.729L6.287.133L6.7 0l.995.134l.42.364l.619 1.415L9.735 4.14l1.555 3.03l.455.898l.243.832l.09.255h.159V9.01l.127-1.706l.237-2.095l.23-2.695l.08-.76l.376-.91l.747-.492l.583.28l.48.685l-.067.444l-.286 1.851l-.558 2.903l-.365 1.942h.213l.243-.242l.983-1.306l1.652-2.064l.728-.82l.85-.904l.547-.431h1.032l.759 1.129l-.34 1.166l-1.063 1.347l-.88 1.142l-1.263 1.7l-.79 1.36l.074.11l.188-.02l2.853-.606l1.542-.28l1.84-.315l.832.388l.09.395l-.327.807l-1.967.486l-2.307.462l-3.436.813l-.043.03l.049.061l1.548.146l.662.036h1.62l3.018.225l.79.522l.473.638l-.08.485l-1.213.62l-1.64-.389l-3.825-.91l-1.31-.329h-.183v.11l1.093 1.068l2.003 1.81l2.508 2.33l.127.578l-.321.455l-.34-.049l-2.204-1.657l-.85-.747l-1.925-1.62h-.127v.17l.443.649l2.343 3.521l.122 1.08l-.17.353l-.607.213l-.668-.122l-1.372-1.924l-1.415-2.168l-1.141-1.943l-.14.08l-.674 7.254l-.316.37l-.728.28l-.607-.461l-.322-.747l.322-1.476l.388-1.924l.316-1.53l.285-1.9l.17-.632l-.012-.042l-.14.018l-1.432 1.967l-2.18 2.945l-1.724 1.845l-.413.164l-.716-.37l.066-.662l.401-.589l2.386-3.036l1.439-1.882l.929-1.086l-.006-.158h-.055L4.138 18.56l-1.13.146l-.485-.456l.06-.746l.231-.243l1.907-1.312Z"
    )
    private static let codexPath = SVGPath.parse(
        "M22.2819 9.8211a5.9847 5.9847 0 0 0-.5157-4.9108 6.0462 6.0462 0 0 0-6.5098-2.9A6.0651 6.0651 0 0 0 4.9807 4.1818a5.9847 5.9847 0 0 0-3.9977 2.9 6.0462 6.0462 0 0 0 .7427 7.0966 5.98 5.98 0 0 0 .511 4.9107 6.051 6.051 0 0 0 6.5146 2.9001A5.9847 5.9847 0 0 0 13.2599 24a6.0557 6.0557 0 0 0 5.7718-4.2058 5.9894 5.9894 0 0 0 3.9977-2.9001 6.0557 6.0557 0 0 0-.7475-7.0729zm-9.022 12.6081a4.4755 4.4755 0 0 1-2.8764-1.0408l.1419-.0804 4.7783-2.7582a.7948.7948 0 0 0 .3927-.6813v-6.7369l2.02 1.1686a.071.071 0 0 1 .038.052v5.5826a4.504 4.504 0 0 1-4.4945 4.4944zm-9.6607-4.1254a4.4708 4.4708 0 0 1-.5346-3.0137l.142.0852 4.783 2.7582a.7712.7712 0 0 0 .7806 0l5.8428-3.3685v2.3324a.0804.0804 0 0 1-.0332.0615L9.74 19.9502a4.4992 4.4992 0 0 1-6.1408-1.6464zM2.3408 7.8956a4.485 4.485 0 0 1 2.3655-1.9728V11.6a.7664.7664 0 0 0 .3879.6765l5.8144 3.3543-2.0201 1.1685a.0757.0757 0 0 1-.071 0l-4.8303-2.7865A4.504 4.504 0 0 1 2.3408 7.872zm16.5963 3.8558L13.1038 8.364 15.1192 7.2a.0757.0757 0 0 1 .071 0l4.8303 2.7913a4.4944 4.4944 0 0 1-.6765 8.1042v-5.6772a.79.79 0 0 0-.407-.667zm2.0107-3.0231l-.142-.0852-4.7735-2.7818a.7759.7759 0 0 0-.7854 0L9.409 9.2297V6.8974a.0662.0662 0 0 1 .0284-.0615l4.8303-2.7866a4.4992 4.4992 0 0 1 6.6802 4.66zM8.3065 12.863l-2.02-1.1638a.0804.0804 0 0 1-.038-.0567V6.0742a4.4992 4.4992 0 0 1 7.3757-3.4537l-.142.0805L8.704 5.459a.7948.7948 0 0 0-.3927.6813zm1.0976-2.3654l2.602-1.4998 2.6069 1.4998v2.9994l-2.5974 1.4997-2.6067-1.4997Z"
    )
    private static let agyPath = SVGPath.parse(
        "M19.94 20.59c1.09.82 2.73.27 1.23-1.23C16.67 15 17.62 3 12.03 3S7.39 15 2.89 19.36c-1.64 1.64.14 2.05 1.23 1.23c4.23-2.86 3.95-7.91 7.91-7.91s3.68 5.05 7.91 7.91Z"
    )
}

/// 极简 SVG path（d 属性）解析器：支持 M/L/H/V/C/S/A/Z 及相对命令，用于渲染官方矢量图标
private enum SVGPath {
    static func parse(_ d: String) -> CGPath {
        let chars = Array(d.utf8)
        var i = 0
        let count = chars.count
        let path = CGMutablePath()
        var current = CGPoint.zero
        var start = CGPoint.zero
        var lastControl = CGPoint.zero
        var lastCmd: UInt8 = 0

        func skipSep() {
            while i < count, chars[i] == 0x20 || chars[i] == 0x09 || chars[i] == 0x0A || chars[i] == 0x0D || chars[i] == 0x2C {
                i += 1
            }
        }

        func isLetter(_ c: UInt8) -> Bool { (c >= 65 && c <= 90) || (c >= 97 && c <= 122) }

        func readFlag() -> Bool {
            skipSep()
            guard i < count else { return false }
            let val = chars[i] == 0x31  // '1'
            i += 1
            return val
        }

        func readNumber() -> CGFloat {
            skipSep()
            let begin = i
            if i < count, chars[i] == 0x2B || chars[i] == 0x2D { i += 1 }
            var hasDot = false
            while i < count {
                let c = chars[i]
                if c >= 0x30 && c <= 0x39 { i += 1 }
                else if c == 0x2E && !hasDot { hasDot = true; i += 1 }
                else { break }
            }
            if i < count, chars[i] == 0x65 || chars[i] == 0x45 {
                i += 1
                if i < count, chars[i] == 0x2B || chars[i] == 0x2D { i += 1 }
                while i < count, chars[i] >= 0x30 && chars[i] <= 0x39 { i += 1 }
            }
            guard i > begin else { return 0 }
            return CGFloat(Double(String(decoding: chars[begin..<i], as: UTF8.self)) ?? 0)
        }

        /// W3C SVG 端点转圆心椭圆弧（F.6.5），用平滑三次贝塞尔段近似（每段 ≤ 90°）
        func addArc(rx inRx: CGFloat, ry inRy: CGFloat, rotationDeg: CGFloat, largeArc: Bool, sweep: Bool, to end: CGPoint) {
            var rx = abs(inRx), ry = abs(inRy)
            guard rx > 0, ry > 0, current != end else {
                path.addLine(to: end); current = end; return
            }
            let phi = rotationDeg * .pi / 180
            let cosP = cos(phi), sinP = sin(phi)
            let dx2 = (current.x - end.x) / 2, dy2 = (current.y - end.y) / 2
            let x1p = cosP * dx2 + sinP * dy2
            let y1p = -sinP * dx2 + cosP * dy2
            let lambda = (x1p * x1p) / (rx * rx) + (y1p * y1p) / (ry * ry)
            if lambda > 1 { let s = sqrt(lambda); rx *= s; ry *= s }
            let rx2 = rx * rx, ry2 = ry * ry, x1p2 = x1p * x1p, y1p2 = y1p * y1p
            let num = max(0, rx2 * ry2 - rx2 * y1p2 - ry2 * x1p2)
            let den = rx2 * y1p2 + ry2 * x1p2
            let coef = (largeArc == sweep ? -1.0 : 1.0) * sqrt(den == 0 ? 0 : num / den)
            let cxp = coef * (rx * y1p / ry), cyp = coef * (-ry * x1p / rx)
            let cx = cosP * cxp - sinP * cyp + (current.x + end.x) / 2
            let cy = sinP * cxp + cosP * cyp + (current.y + end.y) / 2

            func angle(_ ux: CGFloat, _ uy: CGFloat, _ vx: CGFloat, _ vy: CGFloat) -> CGFloat {
                let dot = ux * vx + uy * vy
                let mag = sqrt((ux * ux + uy * uy) * (vx * vx + vy * vy))
                let ratio = min(max(mag == 0 ? 1 : dot / mag, -1), 1)
                return (ux * vy - uy * vx < 0 ? -1 : 1) * acos(ratio)
            }
            let theta1 = angle(1, 0, (x1p - cxp) / rx, (y1p - cyp) / ry)
            var dTheta = angle((x1p - cxp) / rx, (y1p - cyp) / ry, (-x1p - cxp) / rx, (-y1p - cyp) / ry)
            if !sweep && dTheta > 0 { dTheta -= 2 * .pi }
            if sweep && dTheta < 0 { dTheta += 2 * .pi }

            let segments = max(1, Int(ceil(abs(dTheta) / (.pi / 2))))
            let delta = dTheta / CGFloat(segments)
            let alpha = (4.0 / 3.0) * tan(delta / 4.0)
            for s in 0..<segments {
                let t1 = theta1 + CGFloat(s) * delta
                let t2 = t1 + delta
                let c1 = cos(t1), s1 = sin(t1), c2 = cos(t2), s2 = sin(t2)
                func map(_ px: CGFloat, _ py: CGFloat) -> CGPoint {
                    CGPoint(x: cosP * rx * px - sinP * ry * py + cx, y: sinP * rx * px + cosP * ry * py + cy)
                }
                path.addCurve(to: map(c2, s2),
                              control1: map(c1 - alpha * s1, s1 + alpha * c1),
                              control2: map(c2 + alpha * s2, s2 - alpha * c2))
            }
            current = end
        }

        var cmd: UInt8 = 0
        while true {
            skipSep()
            guard i < count else { break }
            if isLetter(chars[i]) {
                cmd = chars[i]
                i += 1
            } else if cmd == 0 {
                break
            }
            let rel = cmd >= 97
            switch cmd {
            case 0x4D, 0x6D:  // M / m
                let x = readNumber(), y = readNumber()
                let p = rel ? CGPoint(x: current.x + x, y: current.y + y) : CGPoint(x: x, y: y)
                path.move(to: p)
                current = p; start = p; lastControl = p
                cmd = rel ? 0x6C : 0x4C  // 后续坐标对按 L/l 处理
            case 0x4C, 0x6C:  // L / l
                let x = readNumber(), y = readNumber()
                let p = rel ? CGPoint(x: current.x + x, y: current.y + y) : CGPoint(x: x, y: y)
                path.addLine(to: p)
                current = p; lastControl = p
            case 0x48, 0x68:  // H / h
                let x = readNumber()
                let p = CGPoint(x: rel ? current.x + x : x, y: current.y)
                path.addLine(to: p)
                current = p; lastControl = p
            case 0x56, 0x76:  // V / v
                let y = readNumber()
                let p = CGPoint(x: current.x, y: rel ? current.y + y : y)
                path.addLine(to: p)
                current = p; lastControl = p
            case 0x43, 0x63:  // C / c
                let x1 = readNumber(), y1 = readNumber(), x2 = readNumber(), y2 = readNumber(), x = readNumber(), y = readNumber()
                let c1 = rel ? CGPoint(x: current.x + x1, y: current.y + y1) : CGPoint(x: x1, y: y1)
                let c2 = rel ? CGPoint(x: current.x + x2, y: current.y + y2) : CGPoint(x: x2, y: y2)
                let p = rel ? CGPoint(x: current.x + x, y: current.y + y) : CGPoint(x: x, y: y)
                path.addCurve(to: p, control1: c1, control2: c2)
                current = p; lastControl = c2
            case 0x53, 0x73:  // S / s
                let x2 = readNumber(), y2 = readNumber(), x = readNumber(), y = readNumber()
                let isCurve = lastCmd == 0x43 || lastCmd == 0x63 || lastCmd == 0x53 || lastCmd == 0x73
                let c1 = isCurve ? CGPoint(x: 2 * current.x - lastControl.x, y: 2 * current.y - lastControl.y) : current
                let c2 = rel ? CGPoint(x: current.x + x2, y: current.y + y2) : CGPoint(x: x2, y: y2)
                let p = rel ? CGPoint(x: current.x + x, y: current.y + y) : CGPoint(x: x, y: y)
                path.addCurve(to: p, control1: c1, control2: c2)
                current = p; lastControl = c2
            case 0x41, 0x61:  // A / a
                let rx = readNumber(), ry = readNumber(), rot = readNumber()
                let large = readFlag(), sweep = readFlag()
                let x = readNumber(), y = readNumber()
                let p = rel ? CGPoint(x: current.x + x, y: current.y + y) : CGPoint(x: x, y: y)
                addArc(rx: rx, ry: ry, rotationDeg: rot, largeArc: large, sweep: sweep, to: p)
                lastControl = current
            case 0x5A, 0x7A:  // Z / z
                path.closeSubpath()
                current = start; lastControl = start
            default:
                break
            }
            lastCmd = cmd
        }
        return path
    }
}

// MARK: - 账号行

@MainActor
private final class AccountRow: NSView {
    static let height: CGFloat = 30
    /// 行的悬停底色在内容上下各多出的部分
    static let padding: CGFloat = 6
    private var account = Account(key: "", dir: nil)
    private var letter = "A"
    private var active = false
    private var pending = false
    private var limits: Limits?
    private var display: QuotaDisplay = .used
    private var now = Date()
    private var hovered = false { didSet { if hovered != oldValue { needsDisplay = true } } }
    private var overAction = false { didSet { if overAction != oldValue { needsDisplay = true } } }
    var onClick: () -> Void = {}
    var onHover: (Bool) -> Void = { _ in }
    var contextMenu: () -> NSMenu = { NSMenu() }

    override var isFlipped: Bool { true }

    /// 悬停时最右侧的操作：等待登录中是「取消」，未登录是「登录」，其他账号是「切换」，当前账号不需要操作
    private var action: String? {
        if pending { return String(localized: "取消") }
        if !account.signedIn { return String(localized: "登录") }
        return active ? nil : String(localized: "切换")
    }

    private var actionRect: CGRect {
        guard let action else { return .zero }
        let width = Text.width(action, Text.action) + 18
        return CGRect(x: bounds.width - PanelView.bleed - width + 4, y: 5, width: width, height: 20)  // 胶囊比文字边线多出 4pt
    }

    func update(_ account: Account, letter: String, active: Bool, pending: Bool, limits: Limits?,
                display: QuotaDisplay, now: Date) {
        self.account = account
        self.letter = letter
        self.active = active
        self.pending = pending
        self.limits = limits
        self.display = display
        self.now = now
        setAccessibilityRole(.button)
        setAccessibilityLabel([letter, account.email ?? String(localized: "未登录"), active ? String(localized: "当前账号") : nil]
            .compactMap { $0 }.joined(separator: "，"))
        setAccessibilityHelp(quotaHelp)
        needsDisplay = true
    }

    /// 额度卡片读屏读不到，同样的内容放进辅助说明
    private var quotaHelp: String? {
        guard account.signedIn, let limits else { return nil }
        return [(String(localized: "5 小时"), limits.fiveHour), (String(localized: "7 天"), limits.sevenDay)].map { title, window in
            let shown = Int(display.value(forUsed: window?.used(at: now) ?? 0).rounded())
            return "\(title) \(shown)%，\(resetCaption(window, now: now))"
        }.joined(separator: "；")
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.filter { $0.owner === self }.forEach(removeTrackingArea)  // tooltip 也是 tracking area，不能一起删
        addTrackingArea(NSTrackingArea(
            rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect], owner: self))
    }

    override func mouseEntered(with event: NSEvent) {
        hovered = true
        onHover(true)
    }
    override func mouseExited(with event: NSEvent) {
        hovered = false
        overAction = false
        onHover(false)
    }
    func resetHover() {
        hovered = false
        overAction = false
    }
    override func mouseMoved(with event: NSEvent) {
        overAction = actionRect.contains(convert(event.locationInWindow, from: nil))
    }
    override func mouseDown(with event: NSEvent) {}
    /// 只有点在「切换」「登录」上才生效，点行的其他地方不会误切
    override func mouseUp(with event: NSEvent) {
        if actionRect.contains(convert(event.locationInWindow, from: nil)) { onClick() }
    }
    override func accessibilityPerformPress() -> Bool {
        guard action != nil else { return false }
        onClick()
        return true
    }
    override func menu(for event: NSEvent) -> NSMenu? { contextMenu() }

    override func draw(_ dirtyRect: NSRect) {
        if hovered {
            NSColor.labelColor.withAlphaComponent(0.07).setFill()
            NSBezierPath(roundedRect: bounds, xRadius: 7, yRadius: 7).fill()
        }
        let left = PanelView.bleed, right = bounds.width - PanelView.bleed
        drawBadge(letter, in: CGRect(x: left, y: Self.padding, width: 18, height: 18), active: active,
                  signedIn: account.signedIn, font: Text.badge)
        let text = left + 26

        // 悬停时让出右侧：圆环隐藏，邮箱显示得更完整，最右侧是操作按钮（当前账号写「当前」）
        if hovered {
            var end = right
            if let action {
                let pill = actionRect
                NSColor.controlAccentColor.withAlphaComponent(overAction ? 0.28 : 0.16).setFill()
                NSBezierPath(roundedRect: pill, xRadius: pill.height / 2, yRadius: pill.height / 2).fill()
                Text.draw(action, Text.action, .controlAccentColor, in: pill.offsetBy(dx: 0, dy: 3), align: .center)
                end = pill.minX - 8
            } else if active {
                let label = String(localized: "当前")
                Text.draw(label, Text.caption, .secondaryLabelColor, in: CGRect(x: right - 60, y: 8, width: 60, height: 15), align: .right)
                end = right - Text.width(label, Text.caption) - 8
            }
            title(in: CGRect(x: text, y: 7, width: end - text, height: 16))
            return
        }
        title(in: CGRect(x: text, y: 7, width: right - text - (account.signedIn ? 86 : 0), height: 16))
        guard account.signedIn else { return }

        // 右侧：5 小时百分比 + 两个并排的小圆环（5 小时、7 天）
        let calm: NSColor = active ? .controlAccentColor : .secondaryLabelColor
        let five = limits.map { $0.fiveHour?.used(at: now) ?? 0 }
        let seven = limits.map { $0.sevenDay?.used(at: now) ?? 0 }
        let weekly = CGRect(x: right - 15, y: 7.5, width: 15, height: 15)
        let hourly = weekly.offsetBy(dx: -22, dy: 0)
        ring(hourly.insetBy(dx: 1, dy: 1), used: five, color: calm)
        ring(weekly.insetBy(dx: 1, dy: 1), used: seven, color: calm)
        Text.draw(five.map { "\(Int(display.value(forUsed: $0).rounded()))%" } ?? "—", Text.digits, .secondaryLabelColor,
                  in: CGRect(x: hourly.minX - 42, y: 8, width: 36, height: 15), align: .right)
    }

    private func title(in rect: CGRect) {
        if account.signedIn {
            Text.draw(account.email ?? "", active ? Text.bodyStrong : Text.body, .labelColor, in: rect)
        } else {
            let title = pending ? String(localized: "等待终端里完成登录…") : String(localized: "新账号 · 未登录")
            Text.draw(title, Text.body, .secondaryLabelColor, in: rect)
        }
    }

    private func ring(_ rect: CGRect, used: Double?, color: NSColor) {
        let track = NSBezierPath(ovalIn: rect)
        track.lineWidth = 2
        NSColor.labelColor.withAlphaComponent(0.12).setStroke()
        track.stroke()
        guard let used else { return }
        let shown = display.value(forUsed: used)
        guard shown > 0 else { return }
        let arc = NSBezierPath()
        arc.appendArc(withCenter: CGPoint(x: rect.midX, y: rect.midY), radius: rect.width / 2,
                      startAngle: -90, endAngle: -90 + 360 * shown / 100)  // 视图是翻转的，顺时针
        arc.lineWidth = 2
        arc.lineCapStyle = .round
        meterColor(used, calm: color).setStroke()
        arc.stroke()
    }
}

// MARK: - 额度卡片

/// 悬停账号时贴在面板旁边的小窗，内容和面板顶部的额度一样。
/// 不接收鼠标：点击都穿过去，不影响「切换」按钮和面板的关闭
@MainActor
final class HoverCard {
    static let size = CGSize(width: 190, height: 125)
    private static let delay: TimeInterval = 0.15
    private static let radius: CGFloat = 11

    let window = NSPanel(contentRect: CGRect(origin: .zero, size: size), styleMask: [.borderless, .nonactivatingPanel],
                         backing: .buffered, defer: true)
    private let quota = QuotaView(frame: CGRect(origin: .zero, size: size))
    private let material = NSVisualEffectView(frame: CGRect(origin: .zero, size: size))
    private var currentSize = size
    private var pending: Timer?

    init() {
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = true
        window.ignoresMouseEvents = true
        window.isReleasedWhenClosed = false
        window.animationBehavior = .none
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        material.material = .popover
        material.blendingMode = .behindWindow
        material.state = .active
        material.maskImage = Self.mask()
        material.addSubview(quota)
        window.contentView = material
    }

    /// 第一次等一小会，免得鼠标路过就弹；已经开着时，换到别的账号立刻跟上
    func present(_ limits: Limits, display: QuotaDisplay = .used, now: Date, beside row: NSView) {
        pending?.invalidate()
        pending = nil
        currentSize = CGSize(width: Self.size.width, height: limits.extra != nil ? 181 : Self.size.height)
        material.frame = CGRect(origin: .zero, size: currentSize)
        quota.frame = CGRect(origin: .zero, size: currentSize)
        quota.update(limits, display: display, now: now)
        if window.isVisible { return place(beside: row) }
        pending = .onMain(after: Self.delay) { [weak self, weak row] in
            if let row { self?.place(beside: row) }
        }
    }

    func dismiss() {
        pending?.invalidate()
        pending = nil
        window.parent?.removeChildWindow(window)
        window.orderOut(nil)
    }

    private func place(beside row: NSView) {
        guard let panel = row.superview, let host = row.window, let screen = host.screen else { return }
        window.setFrame(Self.frame(row: host.convertToScreen(row.convert(row.bounds, to: nil)),
                                   panel: host.convertToScreen(panel.convert(panel.bounds, to: nil)),
                                   screen: screen.visibleFrame, size: currentSize), display: true)
        if window.parent == nil { host.addChildWindow(window, ordered: .above) }
    }

    /// 默认在面板右边，放不下换到左边；顶边对齐账号行，不超出屏幕
    static func frame(row: CGRect, panel: CGRect, screen: CGRect, size: CGSize = HoverCard.size) -> CGRect {
        let gap: CGFloat = 10, margin: CGFloat = 8
        let right = panel.maxX + gap
        let x = right + size.width <= screen.maxX - margin ? right : panel.minX - gap - size.width
        let y = min(max(row.maxY - size.height, screen.minY + margin), screen.maxY - margin - size.height)
        return CGRect(origin: CGPoint(x: x, y: y), size: size)
    }

    private static func mask() -> NSImage {
        let side = radius * 2 + 1
        let image = NSImage(size: CGSize(width: side, height: side), flipped: false) { rect in
            NSColor.black.setFill()
            NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
            return true
        }
        image.capInsets = NSEdgeInsets(top: radius, left: radius, bottom: radius, right: radius)
        image.resizingMode = .stretch
        return image
    }
}

@MainActor
private final class QuotaView: NSView {
    private var limits = Limits()
    private var display: QuotaDisplay = .used
    private var now = Date()

    override var isFlipped: Bool { true }

    func update(_ limits: Limits, display: QuotaDisplay, now: Date) {
        self.limits = limits
        self.display = display
        self.now = now
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let left = PanelView.inset, right = bounds.width - PanelView.inset
        drawMeter(String(localized: "5 小时"), limits.fiveHour, y: 12, left: left, right: right, display: display, now: now)
        drawMeter(String(localized: "7 天"), limits.sevenDay, y: 68, left: left, right: right, display: display, now: now)
        if let extra = limits.extra {
            drawMeter("Claude / GPT", extra, y: 124, left: left, right: right, display: display, now: now)
        }
    }
}

// MARK: - 接入提示

@MainActor
private final class Banner: NSView {
    static let height: CGFloat = 52
    var onConnect: () -> Void = {}
    var tool: Tool = .claude { didSet { if tool != oldValue { needsDisplay = true } } }
    private var button: NSButton!

    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        button = NSButton(title: String(localized: "接入"), target: self, action: #selector(connect))
        button.controlSize = .small
        button.bezelStyle = .push
        button.keyEquivalent = "\r"
        button.sizeToFit()
        addSubview(button)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        button.setFrameOrigin(CGPoint(x: bounds.width - button.frame.width - PanelView.bleed + 3,  // 按钮外框比可见部分宽 3pt
                                      y: (bounds.height - button.frame.height) / 2))
    }

    @objc private func connect() { onConnect() }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.controlAccentColor.withAlphaComponent(0.12).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 9, yRadius: 9).fill()
        let left = PanelView.bleed, width = bounds.width - button.frame.width - left * 3
        let title = tool == .codex ? String(localized: "接入终端") : String(localized: "接入 Claude Code")
        let subtitle = tool == .codex
            ? String(localized: "让已打开的终端跟随切换 Codex")
            : String(localized: "同步额度，终端跟随切换")
        Text.draw(title, Text.bodyStrong, .labelColor,
                  in: CGRect(x: left, y: 9, width: width, height: 17))
        Text.draw(subtitle, Text.caption, .secondaryLabelColor,
                  in: CGRect(x: left, y: 27, width: width, height: 15))
    }
}

// MARK: - Token 用量

@MainActor
private final class UsageView: NSView {
    static let height: CGFloat = 52
    static let padding: CGFloat = 5
    private var totals = Ledger.Totals()
    private var hovered = false { didSet { if hovered != oldValue { needsDisplay = true } } }
    private var pressed = false { didSet { if pressed != oldValue { needsDisplay = true } } }
    var onClick: () -> Void = {}

    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        toolTip = String(localized: "本地会话记录里的 token 数，含缓存读写 · 点击查看速度与明细")
        setAccessibilityRole(.button)
        setAccessibilityLabel(String(localized: "Token 用量"))
    }

    required init?(coder: NSCoder) { fatalError() }

    func resetHover() {
        hovered = false
        pressed = false
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.filter { $0.owner === self }.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }

    override func mouseEntered(with event: NSEvent) { hovered = true }
    override func mouseExited(with event: NSEvent) { hovered = false; pressed = false }
    override func mouseDown(with event: NSEvent) { pressed = true }
    override func mouseUp(with event: NSEvent) {
        let inside = bounds.contains(convert(event.locationInWindow, from: nil))
        pressed = false
        if inside { onClick() }
    }

    override func accessibilityPerformPress() -> Bool {
        onClick()
        return true
    }

    func update(_ totals: Ledger.Totals) {
        self.totals = totals
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        if hovered || pressed {
            NSColor.labelColor.withAlphaComponent(pressed ? 0.12 : 0.06).setFill()
            NSBezierPath(roundedRect: bounds, xRadius: 7, yRadius: 7).fill()
        }
        let left = PanelView.bleed, right = bounds.width - PanelView.bleed, top = Self.padding
        Text.section(String(localized: "Token 用量"), at: CGPoint(x: left, y: top))
        Text.draw("›", Text.sectionFont, hovered ? .labelColor : .tertiaryLabelColor,
                  in: CGRect(x: right - 14, y: top - 1, width: 14, height: 15), align: .right)
        guard totals.loaded else {
            Text.draw(String(localized: "正在统计…"), Text.caption, .secondaryLabelColor,
                      in: CGRect(x: left, y: top + 24, width: right - left, height: 15))
            return
        }
        stat(String(localized: "今天"), totals.today, x: left, top: top)
        stat(String(localized: "7 天"), totals.week, x: left + 72, top: top)
        sparkline(CGRect(x: right - 98, y: top + 22, width: 98, height: 30))
    }

    private func stat(_ title: String, _ value: Int, x: CGFloat, top: CGFloat) {
        Text.draw(title, Text.caption, .secondaryLabelColor, in: CGRect(x: x, y: top + 21, width: 68, height: 15))
        Text.draw(Format.tokens(value), Text.stat, .labelColor, in: CGRect(x: x, y: top + 35, width: 68, height: 17))
    }

    /// 近 14 天，今天用强调色；没有用量的日子只留一道底线
    private func sparkline(_ rect: CGRect) {
        let count = totals.daily.count, gap: CGFloat = 2
        let barWidth = (rect.width - gap * CGFloat(count - 1)) / CGFloat(count)
        let peak = CGFloat(max(totals.daily.max() ?? 0, 1))
        for (i, value) in totals.daily.enumerated() {
            let height = value > 0 ? max(rect.height * CGFloat(value) / peak, 3) : 1.5
            let bar = CGRect(x: rect.minX + CGFloat(i) * (barWidth + gap), y: rect.maxY - height, width: barWidth, height: height)
            (i == count - 1 ? NSColor.controlAccentColor : NSColor.labelColor.withAlphaComponent(0.2)).setFill()
            NSBezierPath(roundedRect: bar, xRadius: 1.5, yRadius: 1.5).fill()
        }
    }
}

// MARK: - 操作

@MainActor
private final class Footer: NSView {
    static let height: CGFloat = 40
    var onAdd: () -> Void = {}
    var onMore: (NSButton) -> Void = { _ in }
    var updateAvailable = false { didSet { (more as? HoverButton)?.showBadge = updateAvailable } }
    private var add: NSButton!
    private var more: NSButton!

    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        add = HoverButton(title: String(localized: "添加账号"), image: symbol("plus.circle"), target: self, action: #selector(addTapped))
        add.imagePosition = .imageLeading
        add.imageHugsTitle = true
        add.font = Text.body
        more = HoverButton(image: symbol("gearshape"), target: self, action: #selector(moreTapped))
        more.toolTip = String(localized: "设置")
        more.setAccessibilityLabel(String(localized: "设置"))
        for button in [add!, more!] {
            button.isBordered = false
            button.contentTintColor = .labelColor
            addSubview(button)
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    private func symbol(_ name: String) -> NSImage {
        NSImage(systemSymbolName: name, accessibilityDescription: nil)!
            .withSymbolConfiguration(.init(pointSize: 13, weight: .regular))!
    }

    func resetHover() {
        (add as? HoverButton)?.resetHover()
        (more as? HoverButton)?.resetHover()
    }

    @objc private func addTapped() { onAdd() }
    @objc private func moreTapped() { onMore(more) }

    /// 悬停底色和账号行一样比内容边线宽出一截，图标和文字仍落在边线上
    override func layout() {
        super.layout()
        add.sizeToFit()
        let height: CGFloat = 26, pad = PanelView.bleed
        add.frame = CGRect(x: PanelView.inset - 1 - pad, y: (bounds.height - height) / 2,
                           width: add.frame.width + pad * 2, height: height)
        more.frame = CGRect(x: bounds.width - PanelView.inset - 20 - 3, y: (bounds.height - height) / 2,
                            width: height, height: height)
    }
}

/// 无边框按钮，悬停时显示和账号行一致的浅底色
@MainActor
private final class HoverButton: NSButton {
    private var hovered = false { didSet { if hovered != oldValue { needsDisplay = true } } }
    var showBadge = false { didSet { if showBadge != oldValue { needsDisplay = true } } }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.filter { $0.owner === self }.forEach(removeTrackingArea)  // tooltip 也是 tracking area，不能一起删
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }

    override func mouseEntered(with event: NSEvent) { hovered = true }
    override func mouseExited(with event: NSEvent) { hovered = false }
    func resetHover() { hovered = false }

    override func draw(_ dirtyRect: NSRect) {
        if hovered || isHighlighted {
            NSColor.labelColor.withAlphaComponent(isHighlighted ? 0.12 : 0.07).setFill()
            NSBezierPath(roundedRect: bounds, xRadius: 7, yRadius: 7).fill()
        }
        super.draw(dirtyRect)
        if showBadge {
            NSColor.controlAccentColor.setFill()
            NSBezierPath(ovalIn: CGRect(x: bounds.maxX - 7.5, y: 3, width: 5.5, height: 5.5)).fill()
        }
    }
}

// MARK: - 文字

@MainActor
private enum Text {
    static let headline = NSFont.systemFont(ofSize: 13.5, weight: .semibold)
    static let body = NSFont.systemFont(ofSize: 12.5)
    static let bodyStrong = NSFont.systemFont(ofSize: 12.5, weight: .medium)
    static let label = NSFont.systemFont(ofSize: 12, weight: .medium)
    static let caption = NSFont.systemFont(ofSize: 11)
    static let sectionFont = NSFont.systemFont(ofSize: 11, weight: .semibold)
    static let badge = NSFont.systemFont(ofSize: 10.5, weight: .semibold)
    static let badgeLarge = NSFont.systemFont(ofSize: 13, weight: .semibold)
    static let percent = NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .semibold)
    static let digits = NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .regular)
    static let action = NSFont.systemFont(ofSize: 11, weight: .semibold)
    static let stat = NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .semibold)

    private static let leftStyle = paragraph(.left)
    private static let centerStyle = paragraph(.center)
    private static let rightStyle = paragraph(.right)

    private static func paragraph(_ align: NSTextAlignment) -> NSParagraphStyle {
        let style = NSMutableParagraphStyle()
        style.alignment = align
        style.lineBreakMode = .byTruncatingTail
        // 截断前系统默认会先收紧字距：悬停时邮箱从截断变成完整，字形会整体挪动
        style.allowsDefaultTighteningForTruncation = false
        return style
    }

    static func draw(_ string: String, _ font: NSFont, _ color: NSColor, in rect: CGRect, align: NSTextAlignment = .left) {
        let style = switch align {
        case .center: centerStyle
        case .right: rightStyle
        default: leftStyle
        }
        (string as NSString).draw(with: rect, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
                                  attributes: [.font: font, .foregroundColor: color, .paragraphStyle: style])
    }

    static func width(_ string: String, _ font: NSFont) -> CGFloat {
        ceil((string as NSString).size(withAttributes: [.font: font]).width)
    }

    /// 分区标题
    static func section(_ title: String, at point: CGPoint) {
        draw(title, sectionFont, .secondaryLabelColor, in: CGRect(origin: point, size: CGSize(width: 200, height: 15)))
    }
}

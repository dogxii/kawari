import AppKit

/// 一体化毛玻璃原生统计窗口：
/// - 顶栏：透明一体化标题栏 + 胶囊工具/范围切换器
/// - 上半区 Bento 概览：左侧 Hero Token 交互趋势卡 + 右侧速度/首字双栏卡与模型占比卡
/// - 下半区：卡片流式最近请求明细（复用官方矢量品牌标志 + 色阶速度/首字胶囊）
@MainActor
final class StatsWindowController: NSWindowController, NSTableViewDataSource, NSTableViewDelegate {
    private static let maxRows = 500
    private static let timeTodayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()
    private static let timeOtherFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm"
        return f
    }()
    private static let fullTimeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return f
    }()

    private let store: StatsStore
    private let clock: () -> Date
    private var allRecords: [RequestRecord] = []
    private var filteredRecords: [RequestRecord] = []
    private var startOfToday = Date.distantPast
    private var toolFilter: Tool?
    private var range: StatsRange = .sevenDays
    private var loading = false

    private let toolSwitch = PillSwitch()
    private let rangeSwitch = PillSwitch()
    private let refreshButton = CircleIconButton()
    private let heroCard = HeroTokenCard()
    private let speedCard = SpeedCard()
    private let modelsCard = TopModelsCard()
    private let feedCard = GlassCardView()
    private let feedTitleLabel = NSTextField(labelWithString: "")
    private let feedCountPill = CountBadgeView()
    private let feedHintLabel = NSTextField(labelWithString: "")
    private let tableView = NSTableView()
    private let emptyLabel = NSTextField(labelWithString: "")

    init(paths: Paths, clock: @escaping () -> Date = Date.init) {
        self.store = StatsStore(paths: paths)
        self.clock = clock
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 820, height: 610),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: true
        )
        window.title = String(localized: "用量与请求统计")
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = true
        window.minSize = NSSize(width: 720, height: 500)
        window.isReleasedWhenClosed = false
        window.setFrameAutosaveName("KawariStatsWindowV2")
        super.init(window: window)
        buildUI(in: window)
    }

    required init?(coder: NSCoder) { fatalError() }

    func present(tool: Tool?) {
        toolFilter = tool
        syncControls()
        if let window, !window.isVisible {
            if !window.setFrameUsingName("KawariStatsWindowV2") { window.center() }
        }
        showWindow(nil)
        NSApp.activate()
        window?.makeKeyAndOrderFront(nil)
        reloadData()
    }

    private func buildUI(in window: NSWindow) {
        let backdrop = NSVisualEffectView(frame: window.contentRect(forFrameRect: window.frame))
        backdrop.material = .underWindowBackground
        backdrop.blendingMode = .behindWindow
        backdrop.state = .active
        window.contentView = backdrop

        // 顶部一体化栏（左侧避开 macOS 红黄绿窗口按钮）
        toolSwitch.items = [
            .init(title: String(localized: "全部"), dotColor: nil),
            .init(title: "Claude", dotColor: ToolIcon.color(for: .claude)),
            .init(title: "Codex", dotColor: ToolIcon.color(for: .codex)),
            .init(title: "AGY", dotColor: ToolIcon.color(for: .agy)),
        ]
        toolSwitch.onSelect = { [weak self] idx in
            guard let self else { return }
            self.toolFilter = switch idx {
            case 1: .claude
            case 2: .codex
            case 3: .agy
            default: nil
            }
            self.applyFilter()
        }
        toolSwitch.translatesAutoresizingMaskIntoConstraints = false

        rangeSwitch.items = StatsRange.allCases.map { .init(title: $0.title, dotColor: nil) }
        rangeSwitch.onSelect = { [weak self] idx in
            guard let self, StatsRange.allCases.indices.contains(idx) else { return }
            self.range = StatsRange.allCases[idx]
            self.applyFilter()
        }
        rangeSwitch.translatesAutoresizingMaskIntoConstraints = false

        refreshButton.symbolName = "arrow.clockwise"
        refreshButton.toolTip = String(localized: "重新扫描本地会话日志")
        refreshButton.onClick = { [weak self] in self?.reloadData() }
        refreshButton.translatesAutoresizingMaskIntoConstraints = false

        // Bento 概览区
        heroCard.translatesAutoresizingMaskIntoConstraints = false
        speedCard.translatesAutoresizingMaskIntoConstraints = false
        modelsCard.translatesAutoresizingMaskIntoConstraints = false

        let rightStack = NSStackView(views: [speedCard, modelsCard])
        rightStack.orientation = .vertical
        rightStack.spacing = 10
        rightStack.distribution = .fill
        rightStack.translatesAutoresizingMaskIntoConstraints = false

        // 底部卡片流式请求明细
        feedCard.translatesAutoresizingMaskIntoConstraints = false

        feedTitleLabel.stringValue = String(localized: "最近请求")
        feedTitleLabel.font = NSFont.systemFont(ofSize: 12, weight: .semibold)
        feedTitleLabel.textColor = .labelColor
        feedTitleLabel.translatesAutoresizingMaskIntoConstraints = false

        feedCountPill.translatesAutoresizingMaskIntoConstraints = false

        feedHintLabel.stringValue = String(localized: "首字　·　速度　·　耗时")
        feedHintLabel.font = NSFont.systemFont(ofSize: 10.5, weight: .medium)
        feedHintLabel.textColor = .tertiaryLabelColor
        feedHintLabel.alignment = .right
        feedHintLabel.translatesAutoresizingMaskIntoConstraints = false

        let divider = HairlineView()
        divider.translatesAutoresizingMaskIntoConstraints = false

        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = false
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.translatesAutoresizingMaskIntoConstraints = false

        tableView.headerView = nil
        tableView.backgroundColor = .clear
        tableView.intercellSpacing = .zero
        tableView.rowHeight = 46
        tableView.selectionHighlightStyle = .none
        tableView.allowsColumnResizing = false
        tableView.allowsColumnReordering = false
        tableView.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        tableView.dataSource = self
        tableView.delegate = self

        let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("request"))
        col.resizingMask = .autoresizingMask
        tableView.addTableColumn(col)
        scroll.documentView = tableView

        emptyLabel.font = NSFont.systemFont(ofSize: 12.5)
        emptyLabel.textColor = .secondaryLabelColor
        emptyLabel.alignment = .center
        emptyLabel.translatesAutoresizingMaskIntoConstraints = false
        emptyLabel.isHidden = true

        [feedTitleLabel, feedCountPill, feedHintLabel, divider, scroll, emptyLabel].forEach(feedCard.addSubview)
        [toolSwitch, rangeSwitch, refreshButton, heroCard, rightStack, feedCard].forEach(backdrop.addSubview)

        NSLayoutConstraint.activate([
            toolSwitch.leadingAnchor.constraint(equalTo: backdrop.leadingAnchor, constant: 82),
            toolSwitch.topAnchor.constraint(equalTo: backdrop.topAnchor, constant: 12),
            toolSwitch.heightAnchor.constraint(equalToConstant: 28),

            refreshButton.trailingAnchor.constraint(equalTo: backdrop.trailingAnchor, constant: -16),
            refreshButton.centerYAnchor.constraint(equalTo: toolSwitch.centerYAnchor),
            refreshButton.widthAnchor.constraint(equalToConstant: 28),
            refreshButton.heightAnchor.constraint(equalToConstant: 28),

            rangeSwitch.trailingAnchor.constraint(equalTo: refreshButton.leadingAnchor, constant: -8),
            rangeSwitch.centerYAnchor.constraint(equalTo: toolSwitch.centerYAnchor),
            rangeSwitch.heightAnchor.constraint(equalToConstant: 28),

            heroCard.leadingAnchor.constraint(equalTo: backdrop.leadingAnchor, constant: 16),
            heroCard.topAnchor.constraint(equalTo: toolSwitch.bottomAnchor, constant: 14),
            heroCard.heightAnchor.constraint(equalToConstant: 214),
            heroCard.widthAnchor.constraint(equalTo: backdrop.widthAnchor, multiplier: 0.56, constant: -21),

            rightStack.leadingAnchor.constraint(equalTo: heroCard.trailingAnchor, constant: 10),
            rightStack.trailingAnchor.constraint(equalTo: backdrop.trailingAnchor, constant: -16),
            rightStack.topAnchor.constraint(equalTo: heroCard.topAnchor),
            rightStack.bottomAnchor.constraint(equalTo: heroCard.bottomAnchor),

            speedCard.heightAnchor.constraint(equalToConstant: 102),
            modelsCard.heightAnchor.constraint(equalToConstant: 102),

            feedCard.leadingAnchor.constraint(equalTo: backdrop.leadingAnchor, constant: 16),
            feedCard.trailingAnchor.constraint(equalTo: backdrop.trailingAnchor, constant: -16),
            feedCard.topAnchor.constraint(equalTo: heroCard.bottomAnchor, constant: 12),
            feedCard.bottomAnchor.constraint(equalTo: backdrop.bottomAnchor, constant: -16),

            feedTitleLabel.leadingAnchor.constraint(equalTo: feedCard.leadingAnchor, constant: 14),
            feedTitleLabel.topAnchor.constraint(equalTo: feedCard.topAnchor, constant: 10),

            feedCountPill.leadingAnchor.constraint(equalTo: feedTitleLabel.trailingAnchor, constant: 7),
            feedCountPill.centerYAnchor.constraint(equalTo: feedTitleLabel.centerYAnchor),
            feedCountPill.heightAnchor.constraint(equalToConstant: 18),

            feedHintLabel.trailingAnchor.constraint(equalTo: feedCard.trailingAnchor, constant: -14),
            feedHintLabel.centerYAnchor.constraint(equalTo: feedTitleLabel.centerYAnchor),

            divider.leadingAnchor.constraint(equalTo: feedCard.leadingAnchor, constant: 12),
            divider.trailingAnchor.constraint(equalTo: feedCard.trailingAnchor, constant: -12),
            divider.topAnchor.constraint(equalTo: feedCard.topAnchor, constant: 34),
            divider.heightAnchor.constraint(equalToConstant: 1),

            scroll.leadingAnchor.constraint(equalTo: feedCard.leadingAnchor, constant: 6),
            scroll.trailingAnchor.constraint(equalTo: feedCard.trailingAnchor, constant: -6),
            scroll.topAnchor.constraint(equalTo: divider.bottomAnchor, constant: 2),
            scroll.bottomAnchor.constraint(equalTo: feedCard.bottomAnchor, constant: -6),

            emptyLabel.centerXAnchor.constraint(equalTo: scroll.centerXAnchor),
            emptyLabel.centerYAnchor.constraint(equalTo: scroll.centerYAnchor),
        ])
        syncControls()
    }

    private func syncControls() {
        toolSwitch.selectedIndex = switch toolFilter {
        case nil: 0
        case .claude?: 1
        case .codex?: 2
        case .agy?: 3
        }
        rangeSwitch.selectedIndex = StatsRange.allCases.firstIndex(of: range) ?? 1
    }

    private func reloadData() {
        guard !loading else { return }
        loading = true
        refreshButton.isLoading = true
        feedCountPill.text = String(localized: "正在扫描…")
        if allRecords.isEmpty {
            emptyLabel.stringValue = String(localized: "正在扫描本地会话日志…")
            emptyLabel.isHidden = false
        }
        let now = clock()
        store.refresh(now: now) { [weak self] records in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.loading = false
                self.refreshButton.isLoading = false
                self.allRecords = records
                self.applyFilter()
            }
        }
    }

    private func applyFilter() {
        let now = clock()
        startOfToday = Calendar.current.startOfDay(for: now)
        let cutoff = range.cutoff(now: now)
        let matching = allRecords.filter { r in
            r.timestamp >= cutoff && (toolFilter == nil || r.tool == toolFilter)
        }
        let summary = StatsSummary.aggregate(matching)
        let buckets = StatsSummary.buckets(matching, range: range, now: now)
        let accent: NSColor = toolFilter.map { $0 == .codex ? .controlAccentColor : ToolIcon.color(for: $0) } ?? .controlAccentColor

        filteredRecords = matching.count > Self.maxRows ? Array(matching.prefix(Self.maxRows)) : matching

        heroCard.update(summary: summary, buckets: buckets, accent: accent)
        speedCard.update(summary: summary)
        modelsCard.update(models: Array(summary.topModels.prefix(3)), totalTokens: summary.totalTokens)

        if matching.count > Self.maxRows {
            feedCountPill.text = String(localized: "共 \(matching.count) 次请求（显示最近 \(Self.maxRows) 条）")
        } else {
            feedCountPill.text = String(localized: "共 \(matching.count) 次请求")
        }
        emptyLabel.stringValue = String(localized: "所选时间范围内暂无请求记录")
        emptyLabel.isHidden = !filteredRecords.isEmpty || loading
        tableView.reloadData()
    }

    // MARK: NSTableViewDataSource / Delegate

    func numberOfRows(in tableView: NSTableView) -> Int { filteredRecords.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard filteredRecords.indices.contains(row) else { return nil }
        let id = NSUserInterfaceItemIdentifier("RequestFeedRow")
        let view = (tableView.makeView(withIdentifier: id, owner: self) as? RequestFeedRowView) ?? {
            let v = RequestFeedRowView()
            v.identifier = id
            return v
        }()
        let record = filteredRecords[row]
        let isToday = record.timestamp >= startOfToday
        let timeText = (isToday ? Self.timeTodayFormatter : Self.timeOtherFormatter).string(from: record.timestamp)
        let fullTime = Self.fullTimeFormatter.string(from: record.timestamp)
        view.update(record: record, timeText: timeText, fullTime: fullTime, showSeparator: row < filteredRecords.count - 1)
        return view
    }
}

// MARK: - 通用视觉辅助

@MainActor
private enum StatsPalette {
    static let emerald = NSColor(srgbRed: 0.165, green: 0.722, blue: 0.455, alpha: 1)  // #2AB874
    static let amber = NSColor(srgbRed: 0.925, green: 0.608, blue: 0.196, alpha: 1)    // #EC9B32
    static let coral = NSColor(srgbRed: 0.882, green: 0.435, blue: 0.365, alpha: 1)    // #E16F5D

    static let heroNum = NSFont.monospacedDigitSystemFont(ofSize: 30, weight: .semibold)
    static let bigNum = NSFont.monospacedDigitSystemFont(ofSize: 25, weight: .semibold)
    static let medNum = NSFont.monospacedDigitSystemFont(ofSize: 24, weight: .semibold)
    static let rowTitle = NSFont.systemFont(ofSize: 12.5, weight: .medium)
    static let labelMed = NSFont.systemFont(ofSize: 11.5, weight: .medium)
    static let labelSmall = NSFont.systemFont(ofSize: 11, weight: .medium)
    static let caption = NSFont.systemFont(ofSize: 10.5, weight: .regular)
    static let micro = NSFont.systemFont(ofSize: 10, weight: .regular)
    static let microBold = NSFont.systemFont(ofSize: 10, weight: .semibold)
    static let mono11 = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
    static let mono11Med = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium)
    static let mono115 = NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .regular)
    static let mono105 = NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .regular)
    static let mono105Med = NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .medium)
    static let tickFont = NSFont.monospacedDigitSystemFont(ofSize: 9.5, weight: .regular)

    static var isDark: Bool {
        NSAppearance.currentDrawing().bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    }

    static func speedColor(_ tps: Double) -> NSColor {
        if tps >= 80 { return emerald }
        if tps >= 40 { return .controlAccentColor }
        return amber
    }

    static func ttftColor(_ ms: Int) -> NSColor {
        if ms < 1200 { return emerald }
        if ms < 3500 { return .controlAccentColor }
        return amber
    }

    /// 把 `claude-sonnet-4-5-20250929` 这类末尾 8 位日期折短显示
    static func shortModel(_ model: String) -> String {
        if model.count > 9, let dash = model.lastIndex(of: "-") {
            let suffix = model[model.index(after: dash)...]
            if suffix.count == 8, suffix.allSatisfy(\.isNumber) {
                return String(model[..<dash])
            }
        }
        return model
    }

    static let leftStyle = paragraph(.left)
    static let rightStyle = paragraph(.right)
    static let centerStyle = paragraph(.center)

    private static func paragraph(_ align: NSTextAlignment) -> NSParagraphStyle {
        let p = NSMutableParagraphStyle()
        p.alignment = align
        p.lineBreakMode = .byTruncatingTail
        p.allowsDefaultTighteningForTruncation = false
        return p
    }

    static func draw(_ text: String, _ font: NSFont, _ color: NSColor, in rect: CGRect, align: NSTextAlignment = .left) {
        let style = switch align {
        case .right: rightStyle
        case .center: centerStyle
        default: leftStyle
        }
        (text as NSString).draw(
            with: rect, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
            attributes: [.font: font, .foregroundColor: color, .paragraphStyle: style]
        )
    }

    static func width(_ text: String, _ font: NSFont) -> CGFloat {
        ceil((text as NSString).size(withAttributes: [.font: font]).width)
    }

    static func drawCardBackground(in bounds: CGRect, radius: CGFloat = 13) {
        let rect = bounds.insetBy(dx: 0.5, dy: 0.5)
        let path = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
        let dark = isDark
        NSColor.controlBackgroundColor.withAlphaComponent(dark ? 0.42 : 0.72).setFill()
        path.fill()
        NSColor.labelColor.withAlphaComponent(dark ? 0.10 : 0.08).setStroke()
        path.lineWidth = 1
        path.stroke()
    }
}

@MainActor
private final class GlassCardView: NSView {
    override func draw(_ dirtyRect: NSRect) {
        StatsPalette.drawCardBackground(in: bounds, radius: 13)
    }
}

@MainActor
private final class HairlineView: NSView {
    override func draw(_ dirtyRect: NSRect) {
        let h = 1 / (window?.backingScaleFactor ?? 2)
        NSColor.labelColor.withAlphaComponent(0.08).setFill()
        CGRect(x: 0, y: 0, width: bounds.width, height: h).fill()
    }
}

/// 胶囊计数徽章
@MainActor
private final class CountBadgeView: NSView {
    var text = "" {
        didSet {
            if text != oldValue {
                invalidateIntrinsicContentSize()
                needsDisplay = true
            }
        }
    }
    private let font = StatsPalette.mono105Med

    override var isFlipped: Bool { true }
    override var intrinsicContentSize: NSSize {
        let w = text.isEmpty ? 0 : StatsPalette.width(text, font) + 14
        return NSSize(width: w, height: 18)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard !text.isEmpty else { return }
        NSColor.labelColor.withAlphaComponent(0.065).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 9, yRadius: 9).fill()
        StatsPalette.draw(text, font, .secondaryLabelColor, in: CGRect(x: 0, y: 2.5, width: bounds.width, height: 14), align: .center)
    }
}

/// 自定义毛玻璃胶囊分段切换器（支持可选品牌色小圆点）
@MainActor
private final class PillSwitch: NSView {
    struct Option {
        var title: String
        var dotColor: NSColor?
    }

    var items: [Option] = [] {
        didSet {
            invalidateIntrinsicContentSize()
            needsDisplay = true
        }
    }
    var selectedIndex = 0 { didSet { if selectedIndex != oldValue { needsDisplay = true } } }
    var onSelect: (Int) -> Void = { _ in }

    private var hoveredIndex: Int? { didSet { if hoveredIndex != oldValue { needsDisplay = true } } }
    private let font = StatsPalette.labelMed

    override var isFlipped: Bool { true }

    private func segmentWidths() -> [CGFloat] {
        items.map { item in
            let dot: CGFloat = item.dotColor != nil ? 11 : 0
            return ceil(StatsPalette.width(item.title, font) + dot + 20)
        }
    }

    override var intrinsicContentSize: NSSize {
        let total = segmentWidths().reduce(0, +)
        return NSSize(width: total + 6, height: 28)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.filter { $0.owner === self }.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect], owner: self))
    }

    private func index(at point: CGPoint) -> Int? {
        var x: CGFloat = 3
        for (i, w) in segmentWidths().enumerated() {
            if point.x >= x && point.x < x + w { return i }
            x += w
        }
        return nil
    }

    override func mouseMoved(with event: NSEvent) {
        hoveredIndex = index(at: convert(event.locationInWindow, from: nil))
    }
    override func mouseExited(with event: NSEvent) { hoveredIndex = nil }
    override func mouseDown(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) {
        if let idx = index(at: convert(event.locationInWindow, from: nil)), idx != selectedIndex {
            selectedIndex = idx
            onSelect(idx)
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        let dark = StatsPalette.isDark
        NSColor.labelColor.withAlphaComponent(dark ? 0.08 : 0.06).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 8, yRadius: 8).fill()

        var x: CGFloat = 3
        for (i, (item, w)) in zip(items, segmentWidths()).enumerated() {
            let seg = CGRect(x: x, y: 3, width: w, height: bounds.height - 6)
            if i == selectedIndex {
                NSGraphicsContext.saveGraphicsState()
                let shadow = NSShadow()
                shadow.shadowOffset = NSSize(width: 0, height: -0.5)
                shadow.shadowBlurRadius = 2.5
                shadow.shadowColor = NSColor.black.withAlphaComponent(dark ? 0.35 : 0.12)
                shadow.set()
                (dark ? NSColor.white.withAlphaComponent(0.16) : NSColor.controlBackgroundColor).setFill()
                NSBezierPath(roundedRect: seg, xRadius: 6, yRadius: 6).fill()
                NSGraphicsContext.restoreGraphicsState()
            } else if i == hoveredIndex {
                NSColor.labelColor.withAlphaComponent(0.05).setFill()
                NSBezierPath(roundedRect: seg, xRadius: 6, yRadius: 6).fill()
            }

            let titleW = StatsPalette.width(item.title, font)
            let dotW: CGFloat = item.dotColor != nil ? 11 : 0
            let contentX = seg.minX + (seg.width - titleW - dotW) / 2
            if let dotColor = item.dotColor {
                dotColor.withAlphaComponent(i == selectedIndex ? 1 : 0.72).setFill()
                NSBezierPath(ovalIn: CGRect(x: contentX, y: seg.midY - 3, width: 6, height: 6)).fill()
            }
            let textColor: NSColor = i == selectedIndex ? .labelColor : .secondaryLabelColor
            StatsPalette.draw(item.title, font, textColor,
                              in: CGRect(x: contentX + dotW, y: seg.minY + 3.5, width: titleW + 2, height: 15))
            x += w
        }
    }
}

/// 顶栏圆角刷新按钮
@MainActor
private final class CircleIconButton: NSView {
    var symbolName = "arrow.clockwise" { didSet { needsDisplay = true } }
    var isLoading = false { didSet { if isLoading != oldValue { needsDisplay = true } } }
    var onClick: () -> Void = {}
    private var hovered = false { didSet { if hovered != oldValue { needsDisplay = true } } }
    private var pressed = false { didSet { if pressed != oldValue { needsDisplay = true } } }

    override var isFlipped: Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.filter { $0.owner === self }.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }

    override func mouseEntered(with event: NSEvent) { hovered = true }
    override func mouseExited(with event: NSEvent) { hovered = false; pressed = false }
    override func mouseDown(with event: NSEvent) { if !isLoading { pressed = true } }
    override func mouseUp(with event: NSEvent) {
        let inside = bounds.contains(convert(event.locationInWindow, from: nil))
        pressed = false
        if inside && !isLoading { onClick() }
    }

    override func draw(_ dirtyRect: NSRect) {
        let bgAlpha: CGFloat = pressed ? 0.14 : hovered ? 0.11 : (StatsPalette.isDark ? 0.08 : 0.06)
        NSColor.labelColor.withAlphaComponent(bgAlpha).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 8, yRadius: 8).fill()

        guard let img = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 12, weight: .medium))
        else { return }
        let tint: NSColor = isLoading ? .tertiaryLabelColor : (hovered ? .labelColor : .secondaryLabelColor)
        let colored = NSImage(size: img.size, flipped: false) { rect in
            img.draw(in: rect)
            tint.setFill()
            rect.fill(using: .sourceAtop)
            return true
        }
        let s = colored.size
        colored.draw(in: CGRect(x: bounds.midX - s.width / 2, y: bounds.midY - s.height / 2, width: s.width, height: s.height))
    }
}

// MARK: - Bento 左侧：Hero Token 交互趋势卡

@MainActor
private final class HeroTokenCard: NSView {
    private var summary = StatsSummary()
    private var buckets: [StatsSummary.Bucket] = []
    private var accent: NSColor = .controlAccentColor
    private var hoveredBucket: Int? { didSet { if hoveredBucket != oldValue { needsDisplay = true } } }

    override var isFlipped: Bool { true }

    func update(summary: StatsSummary, buckets: [StatsSummary.Bucket], accent: NSColor) {
        self.summary = summary
        self.buckets = buckets
        self.accent = accent
        hoveredBucket = nil
        needsDisplay = true
    }

    private var chartRect: CGRect {
        CGRect(x: 16, y: 112, width: bounds.width - 32, height: 74)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.filter { $0.owner === self }.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect], owner: self))
    }

    override func mouseMoved(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        guard !buckets.isEmpty, chartRect.insetBy(dx: -4, dy: -6).contains(p) else {
            hoveredBucket = nil
            return
        }
        let step = chartRect.width / CGFloat(buckets.count)
        let idx = Int(floor((p.x - chartRect.minX) / step))
        hoveredBucket = buckets.indices.contains(idx) ? idx : nil
    }

    override func mouseExited(with event: NSEvent) { hoveredBucket = nil }

    override func draw(_ dirtyRect: NSRect) {
        StatsPalette.drawCardBackground(in: bounds, radius: 13)
        let left: CGFloat = 16, right = bounds.width - 16

        // 顶部小标题 & 悬停时段实时提示
        StatsPalette.draw(String(localized: "总 Token"), StatsPalette.labelMed,
                          .secondaryLabelColor, in: CGRect(x: left, y: 13, width: 120, height: 15))
        if let idx = hoveredBucket, buckets.indices.contains(idx) {
            let b = buckets[idx]
            let tip = "\(b.label) · \(Format.tokens(b.tokens)) · \(String(localized: "\(b.requests) 次"))"
            StatsPalette.draw(tip, StatsPalette.mono11Med, accent,
                              in: CGRect(x: left + 90, y: 13, width: right - left - 90, height: 15), align: .right)
        } else {
            let reqText = String(localized: "共 \(summary.requests) 次请求")
            StatsPalette.draw(reqText, StatsPalette.mono11, .tertiaryLabelColor,
                              in: CGRect(x: left + 90, y: 13, width: right - left - 90, height: 15), align: .right)
        }

        // 大号主数字 + 缓存命中徽章
        let heroText = Format.tokens(summary.totalTokens)
        let heroW = StatsPalette.width(heroText, StatsPalette.heroNum)
        StatsPalette.draw(heroText, StatsPalette.heroNum, .labelColor, in: CGRect(x: left, y: 31, width: heroW + 4, height: 36))

        // 右侧输入/输出/缓存拆解（永不与左侧大号数字重叠）
        let legendX = left + heroW + 14
        let legendW = max(right - legendX, 80)
        let ioDetail = String(localized: "输入 \(Format.tokens(summary.inputTokens)) · 输出 \(Format.tokens(summary.outputTokens))")
        StatsPalette.draw(ioDetail, StatsPalette.mono11, .secondaryLabelColor,
                          in: CGRect(x: legendX, y: 37, width: legendW, height: 15), align: .right)
        let cacheDetail = summary.cacheHitRate != nil
            ? String(localized: "缓存命中 \(Format.hitRate(summary.cacheHitRate))（\(Format.tokens(summary.cacheReadTokens))）")
            : String(localized: "无缓存读取")
        StatsPalette.draw(cacheDetail, StatsPalette.mono11Med,
                          summary.cacheHitRate != nil ? StatsPalette.emerald : .tertiaryLabelColor,
                          in: CGRect(x: legendX, y: 53, width: legendW, height: 15), align: .right)

        // 三段式 Token 构成细条（缓存读 / 新增输入 / 输出）
        let barRect = CGRect(x: left, y: 78, width: right - left, height: 5)
        NSColor.labelColor.withAlphaComponent(0.08).setFill()
        NSBezierPath(roundedRect: barRect, xRadius: 2.5, yRadius: 2.5).fill()
        if summary.totalTokens > 0 {
            let total = CGFloat(summary.totalTokens)
            let activeSegments: [(CGFloat, NSColor)] = [
                (CGFloat(summary.cacheReadTokens) / total, StatsPalette.emerald.withAlphaComponent(0.85)),
                (CGFloat(summary.inputTokens + summary.cacheWriteTokens) / total, accent.withAlphaComponent(0.85)),
                (CGFloat(summary.outputTokens) / total, StatsPalette.coral.withAlphaComponent(0.9)),
            ].filter { $0.0 > 0 }
            let segGap: CGFloat = 1.5
            let minSeg: CGFloat = 3
            let usable = max(barRect.width - segGap * CGFloat(max(activeSegments.count - 1, 0)) - minSeg * CGFloat(activeSegments.count), 0)
            NSGraphicsContext.saveGraphicsState()
            NSBezierPath(roundedRect: barRect, xRadius: 2.5, yRadius: 2.5).addClip()
            var sx = barRect.minX
            for (ratio, color) in activeSegments {
                let sw = minSeg + usable * ratio
                color.setFill()
                CGRect(x: sx, y: barRect.minY, width: sw, height: barRect.height).fill()
                sx += sw + segGap
            }
            NSGraphicsContext.restoreGraphicsState()
        }

        // 交互式柱状趋势图
        drawChart()
    }

    private func drawChart() {
        let rect = chartRect
        guard !buckets.isEmpty else { return }

        // 柔和底线
        NSColor.labelColor.withAlphaComponent(0.08).setFill()
        CGRect(x: rect.minX, y: rect.maxY, width: rect.width, height: 1).fill()

        let count = buckets.count
        let slot = rect.width / CGFloat(count)
        let gap: CGFloat = count > 16 ? 3 : 5
        let barW = max(slot - gap, 3)
        let peak = CGFloat(max(buckets.map(\.tokens).max() ?? 0, 1))

        for (i, b) in buckets.enumerated() {
            let x = rect.minX + CGFloat(i) * slot + (slot - barW) / 2
            let isHovered = hoveredBucket == i
            if isHovered {
                NSColor.labelColor.withAlphaComponent(0.045).setFill()
                NSBezierPath(roundedRect: CGRect(x: rect.minX + CGFloat(i) * slot, y: rect.minY - 2, width: slot, height: rect.height + 2),
                             xRadius: 4, yRadius: 4).fill()
            }
            let h: CGFloat = b.tokens > 0 ? max((rect.height - 6) * CGFloat(b.tokens) / peak, 4) : 2
            let bar = CGRect(x: x, y: rect.maxY - h, width: barW, height: h)
            let fill: NSColor
            if b.tokens == 0 {
                fill = NSColor.labelColor.withAlphaComponent(isHovered ? 0.18 : 0.09)
            } else if isHovered || b.isCurrent {
                fill = accent
            } else {
                fill = accent.withAlphaComponent(0.42)
            }
            fill.setFill()
            NSBezierPath(roundedRect: bar, xRadius: min(barW / 2, 3.5), yRadius: min(barW / 2, 3.5)).fill()
        }

        // 稀疏清爽的 X 轴刻度
        let tickIndices: [Int] = count == 24 ? [0, 6, 12, 18, 23]
            : count == 7 ? [0, 3, 6]
            : [0, 4, 9, 13]
        for idx in tickIndices where buckets.indices.contains(idx) {
            let cx = rect.minX + (CGFloat(idx) + 0.5) * slot
            let align: NSTextAlignment = idx == 0 ? .left : (idx == count - 1 ? .right : .center)
            let tx: CGFloat = switch align {
            case .left: rect.minX
            case .right: rect.maxX - 44
            default: cx - 22
            }
            StatsPalette.draw(buckets[idx].label, StatsPalette.tickFont, .tertiaryLabelColor,
                              in: CGRect(x: tx, y: rect.maxY + 5, width: 44, height: 13), align: align)
        }
    }
}

// MARK: - Bento 右上：输出速度 & 首字时间双栏卡

@MainActor
private final class SpeedCard: NSView {
    private var summary = StatsSummary()

    override var isFlipped: Bool { true }

    func update(summary: StatsSummary) {
        self.summary = summary
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        StatsPalette.drawCardBackground(in: bounds, radius: 13)
        let midX = floor(bounds.width * 0.54)
        let hairline = 1 / (window?.backingScaleFactor ?? 2)
        NSColor.labelColor.withAlphaComponent(0.08).setFill()
        CGRect(x: midX, y: 14, width: hairline, height: bounds.height - 28).fill()

        // 左半：输出速度
        let leftX: CGFloat = 15
        let leftW = midX - leftX - 12
        StatsPalette.draw(String(localized: "输出速度"), StatsPalette.labelSmall,
                          .secondaryLabelColor, in: CGRect(x: leftX, y: 12, width: leftW, height: 15))
        if let tps = summary.tokensPerSecond, tps.isFinite, tps > 0 {
            let numStr = tps >= 1 ? "\(Int(tps.rounded()))" : String(format: "%.1f", tps)
            let numW = StatsPalette.width(numStr, StatsPalette.bigNum)
            let color = StatsPalette.speedColor(tps)
            StatsPalette.draw(numStr, StatsPalette.bigNum, .labelColor, in: CGRect(x: leftX, y: 31, width: numW + 2, height: 30))
            StatsPalette.draw("tok/s", StatsPalette.labelMed, .secondaryLabelColor,
                              in: CGRect(x: leftX + numW + 4, y: 42, width: 44, height: 15))

            // 速度色阶条（0..150 tok/s）
            let track = CGRect(x: leftX, y: 67, width: leftW, height: 4)
            NSColor.labelColor.withAlphaComponent(0.08).setFill()
            NSBezierPath(roundedRect: track, xRadius: 2, yRadius: 2).fill()
            let ratio = min(max(CGFloat(tps / 150.0), 0.08), 1.0)
            color.setFill()
            NSBezierPath(roundedRect: CGRect(x: track.minX, y: track.minY, width: track.width * ratio, height: track.height),
                         xRadius: 2, yRadius: 2).fill()

            StatsPalette.draw(String(localized: "基于 \(summary.speedSampleCount) 次有效回复"),
                              StatsPalette.micro, .tertiaryLabelColor,
                              in: CGRect(x: leftX, y: 77, width: leftW, height: 14))
        } else {
            StatsPalette.draw("—", StatsPalette.bigNum,
                              .tertiaryLabelColor, in: CGRect(x: leftX, y: 31, width: leftW, height: 30))
            StatsPalette.draw(String(localized: "暂无测速样本"), StatsPalette.caption,
                              .tertiaryLabelColor, in: CGRect(x: leftX, y: 74, width: leftW, height: 14))
        }

        // 右半：首字时间 TTFT
        let rightX = midX + 14
        let rightW = bounds.width - rightX - 14
        StatsPalette.draw(String(localized: "首字时间"), StatsPalette.labelSmall,
                          .secondaryLabelColor, in: CGRect(x: rightX, y: 12, width: rightW, height: 15))
        if let ttft = summary.medianFirstTokenMs, ttft > 0 {
            StatsPalette.draw(Format.durationMs(ttft), StatsPalette.medNum, .labelColor,
                              in: CGRect(x: rightX, y: 31, width: rightW, height: 30))
            let badgeText = ttft < 1200 ? String(localized: "极快") : ttft < 3500 ? String(localized: "流畅") : String(localized: "偏慢")
            let badgeColor = StatsPalette.ttftColor(ttft)
            let badgeW = StatsPalette.width(badgeText, StatsPalette.microBold) + 12
            let pill = CGRect(x: rightX, y: 65, width: badgeW, height: 16)
            badgeColor.withAlphaComponent(0.15).setFill()
            NSBezierPath(roundedRect: pill, xRadius: 8, yRadius: 8).fill()
            StatsPalette.draw(badgeText, StatsPalette.microBold, badgeColor,
                              in: CGRect(x: pill.minX, y: pill.minY + 1.5, width: pill.width, height: 13), align: .center)

            StatsPalette.draw(String(localized: "中位数（\(summary.firstTokenSampleCount) 次）"),
                              StatsPalette.micro, .tertiaryLabelColor,
                              in: CGRect(x: pill.maxX + 6, y: 66.5, width: max(rightW - pill.width - 6, 30), height: 14))
        } else {
            StatsPalette.draw("—", StatsPalette.medNum,
                              .tertiaryLabelColor, in: CGRect(x: rightX, y: 31, width: rightW, height: 30))
            StatsPalette.draw(String(localized: "暂无首字数据"), StatsPalette.caption,
                              .tertiaryLabelColor, in: CGRect(x: rightX, y: 74, width: rightW, height: 14))
        }
    }
}

// MARK: - Bento 右下：模型分布排行卡

@MainActor
private final class TopModelsCard: NSView {
    private var models: [StatsSummary.ModelStat] = []
    private var totalTokens = 0

    override var isFlipped: Bool { true }

    func update(models: [StatsSummary.ModelStat], totalTokens: Int) {
        self.models = models
        self.totalTokens = totalTokens
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        StatsPalette.drawCardBackground(in: bounds, radius: 13)
        let left: CGFloat = 15, right = bounds.width - 15
        StatsPalette.draw(String(localized: "模型分布"), StatsPalette.labelSmall,
                          .secondaryLabelColor, in: CGRect(x: left, y: 11, width: 120, height: 15))
        StatsPalette.draw(String(localized: "占比 · 速度"), StatsPalette.micro,
                          .tertiaryLabelColor, in: CGRect(x: right - 100, y: 11.5, width: 100, height: 14), align: .right)

        guard !models.isEmpty else {
            StatsPalette.draw(String(localized: "暂无模型记录"), StatsPalette.labelMed,
                              .tertiaryLabelColor, in: CGRect(x: left, y: 46, width: right - left, height: 16), align: .center)
            return
        }

        let nameFont = StatsPalette.labelMed
        let metaFont = StatsPalette.mono105
        let total = max(Double(totalTokens), 1)

        for (i, item) in models.enumerated() {
            let y: CGFloat = 31 + CGFloat(i) * 21
            ToolIcon.draw(item.tool, in: CGRect(x: left, y: y + 2, width: 12, height: 12))

            let pct = Int((Double(item.tokens) / total * 100).rounded())
            let speedPart = item.tokensPerSecond.map { " · \(Format.speed($0))" } ?? ""
            let meta = "\(pct)%\(speedPart)"
            let metaW = StatsPalette.width(meta, metaFont)
            StatsPalette.draw(meta, metaFont, .secondaryLabelColor,
                              in: CGRect(x: right - metaW, y: y + 1, width: metaW, height: 15), align: .right)

            // 中间微型占比条
            let barW: CGFloat = 36
            let barX = right - metaW - barW - 8
            let track = CGRect(x: barX, y: y + 6.5, width: barW, height: 3.5)
            NSColor.labelColor.withAlphaComponent(0.08).setFill()
            NSBezierPath(roundedRect: track, xRadius: 1.75, yRadius: 1.75).fill()
            let barColor: NSColor = item.tool == .codex ? .controlAccentColor : ToolIcon.color(for: item.tool)
            barColor.withAlphaComponent(0.8).setFill()
            let fillW = max(track.width * CGFloat(Double(item.tokens) / total), 2.5)
            NSBezierPath(roundedRect: CGRect(x: track.minX, y: track.minY, width: fillW, height: track.height),
                         xRadius: 1.75, yRadius: 1.75).fill()

            let nameW = max(barX - (left + 18) - 8, 40)
            StatsPalette.draw(StatsPalette.shortModel(item.model), nameFont, .labelColor,
                              in: CGRect(x: left + 18, y: y, width: nameW, height: 15))
        }
    }
}

// MARK: - 卡片流式单条请求行

@MainActor
private final class RequestFeedRowView: NSView {
    private var record: RequestRecord?
    private var timeText = ""
    private var showSeparator = false
    private var hovered = false { didSet { if hovered != oldValue { needsDisplay = true } } }

    override var isFlipped: Bool { true }

    func update(record: RequestRecord, timeText: String, fullTime: String, showSeparator: Bool) {
        self.record = record
        self.timeText = timeText
        self.showSeparator = showSeparator
        self.hovered = false
        let model = record.model ?? "—"
        toolTip = "\(fullTime) · \(record.tool.displayName) · \(model)\n"
            + String(localized: "总计 \(Format.tokens(record.totalTokens))（输入 \(record.inputTokens) · 输出 \(record.outputTokens) · 缓存读 \(record.cacheReadTokens) · 缓存写 \(record.cacheWriteTokens)）")
        needsDisplay = true
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.filter { $0.owner === self }.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }

    override func mouseEntered(with event: NSEvent) { hovered = true }
    override func mouseExited(with event: NSEvent) { hovered = false }

    override func draw(_ dirtyRect: NSRect) {
        guard let record else { return }
        if hovered {
            NSColor.labelColor.withAlphaComponent(0.055).setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 2, dy: 2), xRadius: 8, yRadius: 8).fill()
        }

        // 左侧品牌矢量图标底座
        let iconBox = CGRect(x: 10, y: 10, width: 26, height: 26)
        let brandColor = ToolIcon.color(for: record.tool)
        brandColor.withAlphaComponent(record.tool == .codex ? 0.09 : 0.13).setFill()
        NSBezierPath(roundedRect: iconBox, xRadius: 7, yRadius: 7).fill()
        ToolIcon.draw(record.tool, in: iconBox.insetBy(dx: 6, dy: 6))

        // 右侧三个定宽指标槽：总耗时 | 速度胶囊 | 首字胶囊
        let rightEdge = bounds.width - 10
        let latencyW: CGFloat = 50
        let speedW: CGFloat = 76
        let ttftW: CGFloat = 52
        let gap: CGFloat = 8

        let latencyX = rightEdge - latencyW
        let speedX = latencyX - gap - speedW
        let ttftX = speedX - gap - ttftW

        let numFont = StatsPalette.mono11Med

        // 耗时
        StatsPalette.draw(Format.durationMs(record.latencyMs),
                          StatsPalette.mono115,
                          record.latencyMs == nil ? .tertiaryLabelColor : .secondaryLabelColor,
                          in: CGRect(x: latencyX, y: 15, width: latencyW, height: 16), align: .right)

        // 速度色阶胶囊
        if let tps = record.tokensPerSecond {
            let color = StatsPalette.speedColor(tps)
            let pill = CGRect(x: speedX, y: 12, width: speedW, height: 22)
            color.withAlphaComponent(0.14).setFill()
            NSBezierPath(roundedRect: pill, xRadius: 6, yRadius: 6).fill()
            StatsPalette.draw(Format.speed(tps), numFont, color,
                              in: CGRect(x: pill.minX, y: pill.minY + 3.5, width: pill.width, height: 15), align: .center)
        } else {
            StatsPalette.draw("—", numFont, .tertiaryLabelColor,
                              in: CGRect(x: speedX, y: 15, width: speedW, height: 16), align: .center)
        }

        // 首字时间胶囊
        if let ttft = record.firstTokenMs {
            let pill = CGRect(x: ttftX, y: 12, width: ttftW, height: 22)
            NSColor.labelColor.withAlphaComponent(0.06).setFill()
            NSBezierPath(roundedRect: pill, xRadius: 6, yRadius: 6).fill()
            StatsPalette.draw(Format.durationMs(ttft), numFont, .secondaryLabelColor,
                              in: CGRect(x: pill.minX, y: pill.minY + 3.5, width: pill.width, height: 15), align: .center)
        } else {
            StatsPalette.draw("—", numFont, .tertiaryLabelColor,
                              in: CGRect(x: ttftX, y: 15, width: ttftW, height: 16), align: .center)
        }

        // 中间两行：模型名 + 时间 / Token 拆解
        let textX: CGFloat = 46
        let textMaxW = max(ttftX - textX - 12, 100)

        let modelName = record.model.map(StatsPalette.shortModel) ?? record.tool.displayName
        let modelFont = StatsPalette.rowTitle
        let timeFont = StatsPalette.mono11
        let timeW = StatsPalette.width(timeText, timeFont)
        let modelW = min(StatsPalette.width(modelName, modelFont), max(textMaxW - timeW - 14, 60))

        StatsPalette.draw(modelName, modelFont, .labelColor,
                          in: CGRect(x: textX, y: 7, width: modelW, height: 16))
        StatsPalette.draw("· \(timeText)", timeFont, .tertiaryLabelColor,
                          in: CGRect(x: textX + modelW + 5, y: 8.5, width: timeW + 10, height: 14))

        var detail = String(localized: "输入 \(Format.tokens(record.inputTokens)) · 输出 \(Format.tokens(record.outputTokens))")
        if record.cacheReadTokens > 0 {
            detail += " · " + String(localized: "缓存 \(Format.tokens(record.cacheReadTokens))")
            if let hit = record.cacheHitRate {
                detail += " (\(Format.hitRate(hit)))"
            }
        }
        StatsPalette.draw(detail, StatsPalette.mono11, .secondaryLabelColor,
                          in: CGRect(x: textX, y: 25, width: textMaxW, height: 14))

        // 行间微弱细线（避开左侧图标，像原生 macOS 列表）
        if showSeparator && !hovered {
            let h = 1 / (window?.backingScaleFactor ?? 2)
            NSColor.labelColor.withAlphaComponent(0.06).setFill()
            CGRect(x: textX, y: bounds.height - h, width: bounds.width - textX - 10, height: h).fill()
        }
    }
}

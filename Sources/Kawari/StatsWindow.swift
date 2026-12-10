import AppKit

/// 轻量原生统计窗口：展示 Claude / Codex / AGY 本地会话的 Token、输出速度（tok/s）、首字时间（TTFT）、缓存命中率与最近请求明细。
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
    private var toolFilter: Tool?
    private var range: StatsRange = .sevenDays
    private var loading = false

    private let toolSegment = NSSegmentedControl()
    private let rangeSegment = NSSegmentedControl()
    private let refreshButton = NSButton()
    private let statusLabel = NSTextField(labelWithString: "")
    private let cards = [StatCardView(), StatCardView(), StatCardView(), StatCardView()]
    private let tableView = NSTableView()
    private let emptyLabel = NSTextField(labelWithString: "")

    init(paths: Paths, clock: @escaping () -> Date = Date.init) {
        self.store = StatsStore(paths: paths)
        self.clock = clock
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 840, height: 540),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: true
        )
        window.title = String(localized: "用量与请求统计")
        window.minSize = NSSize(width: 700, height: 420)
        window.isReleasedWhenClosed = false
        window.setFrameAutosaveName("KawariStatsWindow")
        super.init(window: window)
        buildUI(in: window)
    }

    required init?(coder: NSCoder) { fatalError() }

    /// 打开或置前统计窗口，并按指定工具（可选）初始化筛选条件
    func present(tool: Tool?) {
        toolFilter = tool
        syncControls()
        if let window, !window.isVisible {
            if !window.setFrameUsingName("KawariStatsWindow") { window.center() }
        }
        showWindow(nil)
        NSApp.activate()
        window?.makeKeyAndOrderFront(nil)
        reloadData()
    }

    private func buildUI(in window: NSWindow) {
        let root = NSView(frame: window.contentRect(forFrameRect: window.frame))
        root.translatesAutoresizingMaskIntoConstraints = false
        window.contentView = root

        // 顶部筛选栏
        toolSegment.segmentStyle = .rounded
        toolSegment.trackingMode = .selectOne
        toolSegment.segmentCount = 4
        toolSegment.setLabel(String(localized: "全部"), forSegment: 0)
        toolSegment.setLabel("Claude", forSegment: 1)
        toolSegment.setLabel("Codex", forSegment: 2)
        toolSegment.setLabel("AGY", forSegment: 3)
        toolSegment.target = self
        toolSegment.action = #selector(toolChanged)
        toolSegment.translatesAutoresizingMaskIntoConstraints = false

        rangeSegment.segmentStyle = .rounded
        rangeSegment.trackingMode = .selectOne
        rangeSegment.segmentCount = StatsRange.allCases.count
        for (idx, item) in StatsRange.allCases.enumerated() {
            rangeSegment.setLabel(item.title, forSegment: idx)
        }
        rangeSegment.target = self
        rangeSegment.action = #selector(rangeChanged)
        rangeSegment.translatesAutoresizingMaskIntoConstraints = false

        refreshButton.bezelStyle = .rounded
        refreshButton.image = NSImage(systemSymbolName: "arrow.clockwise", accessibilityDescription: String(localized: "刷新"))
        refreshButton.toolTip = String(localized: "重新扫描本地会话日志")
        refreshButton.target = self
        refreshButton.action = #selector(refreshTapped)
        refreshButton.translatesAutoresizingMaskIntoConstraints = false

        statusLabel.font = NSFont.systemFont(ofSize: 11.5)
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.alignment = .right
        statusLabel.translatesAutoresizingMaskIntoConstraints = false

        // 4 个 KPI 概览卡片
        let cardStack = NSStackView(views: cards)
        cardStack.orientation = .horizontal
        cardStack.distribution = .fillEqually
        cardStack.spacing = 10
        cardStack.translatesAutoresizingMaskIntoConstraints = false

        // 请求明细表
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = false
        scroll.autohidesScrollers = true
        scroll.borderType = .bezelBorder
        scroll.translatesAutoresizingMaskIntoConstraints = false

        tableView.style = .inset
        tableView.usesAlternatingRowBackgroundColors = true
        tableView.rowHeight = 24
        tableView.allowsColumnReordering = false
        tableView.allowsMultipleSelection = false
        tableView.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        tableView.dataSource = self
        tableView.delegate = self

        let columns: [(id: String, title: String, width: CGFloat, minWidth: CGFloat, right: Bool)] = [
            ("time", String(localized: "时间"), 94, 80, false),
            ("tool", String(localized: "工具"), 78, 66, false),
            ("model", String(localized: "模型"), 168, 110, false),
            ("io", String(localized: "输入 / 输出"), 118, 96, true),
            ("cache", String(localized: "缓存读"), 74, 60, true),
            ("hit", String(localized: "命中率"), 64, 54, true),
            ("ttft", String(localized: "首字"), 64, 54, true),
            ("speed", String(localized: "速度"), 84, 68, true),
            ("latency", String(localized: "耗时"), 64, 54, true),
        ]
        for col in columns {
            let tc = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(col.id))
            tc.title = col.title
            tc.width = col.width
            tc.minWidth = col.minWidth
            tc.headerCell.alignment = col.right ? .right : .left
            tableView.addTableColumn(tc)
        }
        scroll.documentView = tableView

        emptyLabel.font = NSFont.systemFont(ofSize: 12.5)
        emptyLabel.textColor = .secondaryLabelColor
        emptyLabel.alignment = .center
        emptyLabel.translatesAutoresizingMaskIntoConstraints = false
        emptyLabel.isHidden = true

        [toolSegment, rangeSegment, statusLabel, refreshButton, cardStack, scroll, emptyLabel].forEach(root.addSubview)

        NSLayoutConstraint.activate([
            toolSegment.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),
            toolSegment.topAnchor.constraint(equalTo: root.topAnchor, constant: 14),

            rangeSegment.leadingAnchor.constraint(equalTo: toolSegment.trailingAnchor, constant: 12),
            rangeSegment.centerYAnchor.constraint(equalTo: toolSegment.centerYAnchor),

            refreshButton.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16),
            refreshButton.centerYAnchor.constraint(equalTo: toolSegment.centerYAnchor),

            statusLabel.trailingAnchor.constraint(equalTo: refreshButton.leadingAnchor, constant: -10),
            statusLabel.centerYAnchor.constraint(equalTo: toolSegment.centerYAnchor),
            statusLabel.leadingAnchor.constraint(greaterThanOrEqualTo: rangeSegment.trailingAnchor, constant: 12),

            cardStack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),
            cardStack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16),
            cardStack.topAnchor.constraint(equalTo: toolSegment.bottomAnchor, constant: 14),
            cardStack.heightAnchor.constraint(equalToConstant: 74),

            scroll.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),
            scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16),
            scroll.topAnchor.constraint(equalTo: cardStack.bottomAnchor, constant: 12),
            scroll.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -16),

            emptyLabel.centerXAnchor.constraint(equalTo: scroll.centerXAnchor),
            emptyLabel.centerYAnchor.constraint(equalTo: scroll.centerYAnchor, constant: 10),
        ])
        syncControls()
    }

    private func syncControls() {
        toolSegment.selectedSegment = switch toolFilter {
        case nil: 0
        case .claude?: 1
        case .codex?: 2
        case .agy?: 3
        }
        rangeSegment.selectedSegment = StatsRange.allCases.firstIndex(of: range) ?? 1
    }

    @objc private func toolChanged() {
        toolFilter = switch toolSegment.selectedSegment {
        case 1: .claude
        case 2: .codex
        case 3: .agy
        default: nil
        }
        applyFilter()
    }

    @objc private func rangeChanged() {
        let idx = rangeSegment.selectedSegment
        if StatsRange.allCases.indices.contains(idx) {
            range = StatsRange.allCases[idx]
            applyFilter()
        }
    }

    @objc private func refreshTapped() {
        reloadData()
    }

    private func reloadData() {
        guard !loading else { return }
        loading = true
        refreshButton.isEnabled = false
        statusLabel.stringValue = String(localized: "正在扫描…")
        if allRecords.isEmpty {
            emptyLabel.stringValue = String(localized: "正在扫描本地会话日志…")
            emptyLabel.isHidden = false
        }
        let now = clock()
        store.refresh(now: now) { [weak self] records in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.loading = false
                self.refreshButton.isEnabled = true
                self.allRecords = records
                self.applyFilter()
            }
        }
    }

    private func applyFilter() {
        let now = clock()
        let cutoff = range.cutoff(now: now)
        let matching = allRecords.filter { r in
            r.timestamp >= cutoff && (toolFilter == nil || r.tool == toolFilter)
        }
        let summary = StatsSummary.aggregate(matching)
        filteredRecords = matching.count > Self.maxRows ? Array(matching.prefix(Self.maxRows)) : matching

        cards[0].update(
            title: String(localized: "总 Token"),
            value: Format.tokens(summary.totalTokens),
            detail: String(localized: "输入 \(Format.tokens(summary.inputTokens)) · 输出 \(Format.tokens(summary.outputTokens))")
        )
        cards[1].update(
            title: String(localized: "输出速度"),
            value: Format.speed(summary.tokensPerSecond),
            detail: summary.speedSampleCount > 0
                ? String(localized: "基于 \(summary.speedSampleCount) 次有效回复")
                : String(localized: "暂无测速样本")
        )
        cards[2].update(
            title: String(localized: "首字时间 (TTFT)"),
            value: Format.durationMs(summary.medianFirstTokenMs),
            detail: summary.firstTokenSampleCount > 0
                ? String(localized: "中位数（\(summary.firstTokenSampleCount) 次）")
                : String(localized: "暂无首字数据")
        )
        cards[3].update(
            title: String(localized: "缓存命中率"),
            value: Format.hitRate(summary.cacheHitRate),
            detail: summary.cacheReadTokens > 0
                ? String(localized: "命中 \(Format.tokens(summary.cacheReadTokens))")
                : String(localized: "无缓存读取")
        )

        if matching.count > Self.maxRows {
            statusLabel.stringValue = String(localized: "共 \(matching.count) 次请求（显示最近 \(Self.maxRows) 条）")
        } else {
            statusLabel.stringValue = String(localized: "共 \(matching.count) 次请求")
        }
        emptyLabel.stringValue = String(localized: "所选时间范围内暂无请求记录")
        emptyLabel.isHidden = !filteredRecords.isEmpty || loading
        tableView.reloadData()
    }

    // MARK: NSTableViewDataSource / Delegate

    func numberOfRows(in tableView: NSTableView) -> Int { filteredRecords.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let id = tableColumn?.identifier, filteredRecords.indices.contains(row) else { return nil }
        let record = filteredRecords[row]
        let cell = (tableView.makeView(withIdentifier: id, owner: self) as? NSTableCellView) ?? makeCell(id: id)
        guard let field = cell.textField else { return cell }

        let now = clock()
        let isToday = Calendar.current.isDate(record.timestamp, inSameDayAs: now)
        field.textColor = .labelColor
        field.toolTip = nil

        switch id.rawValue {
        case "time":
            field.stringValue = (isToday ? Self.timeTodayFormatter : Self.timeOtherFormatter).string(from: record.timestamp)
            field.toolTip = Self.fullTimeFormatter.string(from: record.timestamp)
            field.textColor = .secondaryLabelColor
        case "tool":
            field.attributedStringValue = Self.toolBadge(record.tool)
        case "model":
            let model = record.model ?? "—"
            field.stringValue = Self.shortModel(model)
            field.toolTip = model
            if record.model == nil { field.textColor = .secondaryLabelColor }
        case "io":
            field.stringValue = "\(Format.tokens(record.inputTokens)) / \(Format.tokens(record.outputTokens))"
            field.toolTip = String(localized: "总计 \(Format.tokens(record.totalTokens))（输入 \(record.inputTokens) · 输出 \(record.outputTokens) · 缓存读 \(record.cacheReadTokens) · 缓存写 \(record.cacheWriteTokens)）")
        case "cache":
            field.stringValue = record.cacheReadTokens > 0 ? Format.tokens(record.cacheReadTokens) : "—"
            field.textColor = .secondaryLabelColor
        case "hit":
            field.stringValue = Format.hitRate(record.cacheHitRate)
            field.textColor = record.cacheHitRate == nil ? .secondaryLabelColor : .labelColor
        case "ttft":
            field.stringValue = Format.durationMs(record.firstTokenMs)
            field.textColor = record.firstTokenMs == nil ? .secondaryLabelColor : .labelColor
        case "speed":
            field.stringValue = Format.speed(record.tokensPerSecond)
            field.textColor = record.tokensPerSecond == nil ? .secondaryLabelColor : .labelColor
        case "latency":
            field.stringValue = Format.durationMs(record.latencyMs)
            field.textColor = .secondaryLabelColor
        default:
            field.stringValue = ""
        }
        return cell
    }

    private func makeCell(id: NSUserInterfaceItemIdentifier) -> NSTableCellView {
        let cell = NSTableCellView()
        cell.identifier = id
        let field = NSTextField(labelWithString: "")
        let right = ["io", "cache", "hit", "ttft", "speed", "latency"].contains(id.rawValue)
        let numeric = right || id.rawValue == "time"
        field.font = numeric
            ? NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular)
            : NSFont.systemFont(ofSize: 12)
        field.alignment = right ? .right : .left
        field.lineBreakMode = .byTruncatingTail
        field.translatesAutoresizingMaskIntoConstraints = false
        cell.addSubview(field)
        cell.textField = field
        NSLayoutConstraint.activate([
            field.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2),
            field.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -2),
            field.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
        ])
        return cell
    }

    private static func toolBadge(_ tool: Tool) -> NSAttributedString {
        let dotColor: NSColor = switch tool {
        case .claude: NSColor(srgbRed: 0.851, green: 0.467, blue: 0.341, alpha: 1)
        case .codex: .labelColor
        case .agy: NSColor(srgbRed: 0.259, green: 0.522, blue: 0.957, alpha: 1)
        }
        let result = NSMutableAttributedString(string: "● ", attributes: [
            .font: NSFont.systemFont(ofSize: 9),
            .foregroundColor: dotColor,
        ])
        result.append(NSAttributedString(string: tool.shortName, attributes: [
            .font: NSFont.systemFont(ofSize: 12, weight: .medium),
            .foregroundColor: NSColor.labelColor,
        ]))
        return result
    }

    /// 把 `claude-sonnet-4-5-20250929` 这类末尾日期后缀折短显示，完整名留在 tooltip
    private static func shortModel(_ model: String) -> String {
        if model.count > 9, let dash = model.lastIndex(of: "-") {
            let suffix = model[model.index(after: dash)...]
            if suffix.count == 8, suffix.allSatisfy(\.isNumber) {
                return String(model[..<dash])
            }
        }
        return model
    }
}

/// 统计窗口顶部的指标卡片
@MainActor
private final class StatCardView: NSView {
    private var title = ""
    private var value = "—"
    private var detail = ""

    override var isFlipped: Bool { true }

    func update(title: String, value: String, detail: String) {
        self.title = title
        self.value = value
        self.detail = detail
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let rect = bounds.insetBy(dx: 0.5, dy: 0.5)
        let box = NSBezierPath(roundedRect: rect, xRadius: 9, yRadius: 9)
        NSColor.labelColor.withAlphaComponent(0.045).setFill()
        box.fill()
        NSColor.labelColor.withAlphaComponent(0.08).setStroke()
        box.lineWidth = 1
        box.stroke()

        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        let w = bounds.width - 24
        (title as NSString).draw(
            with: CGRect(x: 12, y: 9, width: w, height: 15),
            options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
            attributes: [.font: NSFont.systemFont(ofSize: 11, weight: .medium), .foregroundColor: NSColor.secondaryLabelColor, .paragraphStyle: style]
        )
        (value as NSString).draw(
            with: CGRect(x: 12, y: 26, width: w, height: 24),
            options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
            attributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: 19, weight: .semibold), .foregroundColor: NSColor.labelColor, .paragraphStyle: style]
        )
        (detail as NSString).draw(
            with: CGRect(x: 12, y: 52, width: w, height: 15),
            options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
            attributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .regular), .foregroundColor: NSColor.secondaryLabelColor, .paragraphStyle: style]
        )
    }
}

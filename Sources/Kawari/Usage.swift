import Foundation

/// 兼容带小数秒与不带小数秒的 ISO8601 时间解析（Date.ISO8601FormatStyle 为值类型，天然线程安全）
enum ISO8601 {
    static let fractional = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
    static let plain = Date.ISO8601FormatStyle(includingFractionalSeconds: false)

    static func parse(_ text: String) -> Date? {
        (try? fractional.parse(text)) ?? (try? plain.parse(text))
    }

    static func parseMillis(_ text: String) -> Int64? {
        parse(text).map { Int64(($0.timeIntervalSince1970 * 1000).rounded()) }
    }
}

/// 额度展示口径：已用百分比（0% → 100%）或剩余百分比（100% → 0%）
enum QuotaDisplay: String, Sendable {
    case used
    case remaining

    private static let key = "quotaDisplay"

    static var current: QuotaDisplay {
        UserDefaults.standard.string(forKey: key).flatMap(Self.init(rawValue:)) ?? .used
    }

    static func select(_ mode: QuotaDisplay) {
        UserDefaults.standard.set(mode.rawValue, forKey: key)
    }

    /// 把内部统一的「已用百分比（0–100）」换算成展示值
    func value(forUsed used: Double) -> Double {
        let clamped = min(max(used, 0), 100)
        return self == .used ? clamped : 100 - clamped
    }
}

/// AGY 自动刷新额度的最短间隔；nil 表示仅手动刷新（无后台定时器，只在打开面板或切换账号时检查）
enum QuotaRefresh: Int, CaseIterable, Sendable {
    case twoMinutes = 120
    case fiveMinutes = 300
    case fifteenMinutes = 900
    case thirtyMinutes = 1800
    case manual = 0

    private static let key = "quotaRefreshInterval"

    static var current: QuotaRefresh {
        guard UserDefaults.standard.object(forKey: key) != nil else { return .twoMinutes }
        return Self(rawValue: UserDefaults.standard.integer(forKey: key)) ?? .twoMinutes
    }

    static func select(_ mode: QuotaRefresh) {
        UserDefaults.standard.set(mode.rawValue, forKey: key)
    }

    var interval: TimeInterval? {
        self == .manual ? nil : TimeInterval(rawValue)
    }

    var title: String {
        switch self {
        case .twoMinutes: String(localized: "2 分钟")
        case .fiveMinutes: String(localized: "5 分钟")
        case .fifteenMinutes: String(localized: "15 分钟")
        case .thirtyMinutes: String(localized: "30 分钟")
        case .manual: String(localized: "仅手动")
        }
    }
}

/// 一个额度窗口（5 小时或 7 天）
struct Window: Equatable, Sendable {
    var used: Double  // 0–100
    var resets: Date

    /// 过了重置时间，窗口一定已经清零。闲置的账号不用联网也能知道它恢复了
    func used(at now: Date) -> Double { now >= resets ? 0 : used }
}

/// Claude Code / Codex / AGY 统一的额度窗口模型
struct Limits: Equatable, Sendable {
    /// nil 表示未返回该窗口：重置后会去掉该窗口，所以按 0 处理
    var fiveHour: Window?
    var sevenDay: Window?
    /// 第二组独立额度（目前用于 AGY 的 Claude / GPT 模型组）
    var extra: Window?

    static func parse(_ data: Data) -> Limits? {
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        if let limits = json["rate_limits"] as? [String: Any] {
            return parseRateLimits(limits)
        }
        // 兼容 agy usage --json 输出格式
        if let command = json["command"] as? [String: Any],
           let body = command["data"] as? [String: Any],
           let groups = body["groups"] as? [[String: Any]] {
            return parseAgyGroups(groups)
        }
        return nil
    }

    static func parseRateLimits(_ limits: [String: Any]) -> Limits {
        func window(_ key: String, percentKey: String) -> Window? {
            guard let window = limits[key] as? [String: Any],
                  let used = (window[percentKey] as? NSNumber)?.doubleValue,
                  let resets = (window["resets_at"] as? NSNumber)?.doubleValue
            else { return nil }
            return Window(used: min(max(used, 0), 100), resets: Date(timeIntervalSince1970: resets))
        }
        let five = window("five_hour", percentKey: "used_percentage") ?? window("primary", percentKey: "used_percent")
        let seven = window("seven_day", percentKey: "used_percentage") ?? window("secondary", percentKey: "used_percent")
        let extra = window("extra", percentKey: "used_percentage")
        return Limits(fiveHour: five, sevenDay: seven, extra: extra)
    }

    private static func parseAgyGroups(_ groups: [[String: Any]]) -> Limits? {
        func parseGroup(_ group: [String: Any]) -> (fiveHour: Window?, sevenDay: Window?, fallback: [Window]) {
            guard let buckets = group["buckets"] as? [[String: Any]] else { return (nil, nil, []) }
            var fiveHour: Window?
            var sevenDay: Window?
            var fallback: [Window] = []
            for bucket in buckets {
                if (bucket["disabled"] as? Bool) == true { continue }
                guard let remaining = (bucket["remaining_fraction"] as? NSNumber)?.doubleValue else { continue }
                let used = min(max((1 - remaining) * 100, 0), 100)
                let resets = (bucket["reset_time"] as? String).flatMap(ISO8601.parse) ?? Date(timeIntervalSince1970: 0)
                let window = Window(used: used, resets: resets)
                switch (bucket["window"] as? String)?.lowercased() {
                case "5h": fiveHour = window
                case "weekly", "7d": sevenDay = window
                default: fallback.append(window)
                }
            }
            return (fiveHour, sevenDay, fallback)
        }

        let primaryIndex = groups.firstIndex { ($0["name"] as? String)?.localizedCaseInsensitiveContains("gemini") == true } ?? 0
        guard groups.indices.contains(primaryIndex) else { return nil }
        let primary = parseGroup(groups[primaryIndex])

        // 若存在第二组（例如 Claude and GPT models），取周限或最紧的有效桶作为 extra 展示
        var extra: Window?
        for (idx, group) in groups.enumerated() where idx != primaryIndex {
            let parsed = parseGroup(group)
            if let candidate = parsed.sevenDay ?? parsed.fiveHour ?? parsed.fallback.max(by: { $0.used < $1.used }) {
                extra = candidate
                break
            }
        }

        if primary.fiveHour != nil || primary.sevenDay != nil {
            return Limits(fiveHour: primary.fiveHour, sevenDay: primary.sevenDay, extra: extra)
        }
        guard !primary.fallback.isEmpty else { return extra.map { Limits(extra: $0) } }
        let sorted = primary.fallback.sorted { a, b in a.used != b.used ? a.used > b.used : a.resets < b.resets }
        return Limits(fiveHour: sorted.first, sevenDay: sorted.count > 1 ? sorted.last : nil, extra: extra)
    }

    /// 编码为标准 rate_limits JSON，供 Codex / AGY 本地缓存使用
    func encode() -> Data? {
        var rateLimits: [String: Any] = [:]
        if let fiveHour {
            rateLimits["five_hour"] = [
                "used_percentage": fiveHour.used,
                "resets_at": fiveHour.resets.timeIntervalSince1970,
            ]
        }
        if let sevenDay {
            rateLimits["seven_day"] = [
                "used_percentage": sevenDay.used,
                "resets_at": sevenDay.resets.timeIntervalSince1970,
            ]
        }
        if let extra {
            rateLimits["extra"] = [
                "used_percentage": extra.used,
                "resets_at": extra.resets.timeIntervalSince1970,
            ]
        }
        return try? JSONSerialization.data(withJSONObject: ["rate_limits": rateLimits], options: [.sortedKeys])
    }

    /// 下一次有窗口重置的时间，界面到点刷新
    func nextReset(after now: Date) -> Date? {
        [fiveHour, sevenDay, extra].compactMap { $0?.resets }.filter { $0 > now }.min()
    }
}

/// 公共的 14 天增量 JSONL 扫描器：按 inode 与偏移增量读新增行，先用字节查找过滤再交给调用方解析。
/// 非线程安全，须由调用方在专属串行队列内使用。
private final class JSONLScanner {
    let root: URL
    let calendar: Calendar
    private let needle: [UInt8]
    private var offsets: [String: (file: Int?, offset: UInt64)] = [:]
    var tokens: [Date: Int] = [:]

    init(root: URL, calendar: Calendar, needle: String) {
        self.root = root
        self.calendar = calendar
        self.needle = Array(needle.utf8)
    }

    func scan(now: Date, onLine: (_ line: Data, _ filePath: String, _ cutoff: Date, _ modified: Date) -> Void)
        -> (activePaths: Set<String>, cutoff: Date) {
        let cutoff = calendar.date(byAdding: .day, value: 1 - Ledger.days, to: calendar.startOfDay(for: now))!
        let keys: Set<URLResourceKey> = [.contentModificationDateKey, .fileSizeKey, .fileResourceIdentifierKey]
        var activePaths = Set<String>()
        if let walker = FileManager.default.enumerator(
            at: root, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles]) {
            for case let url as URL in walker where url.pathExtension == "jsonl" {
                guard let values = try? url.resourceValues(forKeys: keys),
                      let modified = values.contentModificationDate, modified >= cutoff,
                      let size = values.fileSize.map(UInt64.init)
                else { continue }
                activePaths.insert(url.path)
                // 会话记录可能被裁剪或整个替换：从头再读，由调用方去重
                let file = (values.allValues[.fileResourceIdentifierKey] as? NSObject)?.hash
                var offset = offsets[url.path].flatMap { $0.file == file ? $0.offset : nil } ?? 0
                if size < offset { offset = 0 }
                guard size > offset else { continue }
                offsets[url.path] = (file, autoreleasepool {
                    read(url, from: offset, cutoff: cutoff, modified: modified, onLine: onLine)
                })
            }
        }
        offsets = offsets.filter { activePaths.contains($0.key) }
        tokens = tokens.filter { $0.key >= cutoff }
        return (activePaths, cutoff)
    }

    private func read(_ url: URL, from start: UInt64, cutoff: Date, modified: Date,
                      onLine: (_ line: Data, _ filePath: String, _ cutoff: Date, _ modified: Date) -> Void) -> UInt64 {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return start }
        defer { try? handle.close() }
        guard (try? handle.seek(toOffset: start)) != nil else { return start }
        var offset = start
        var buffer = Data()
        // 读出的数据块与 JSON 解析的临时对象都是自动释放的，每块清一次，否则首次全量扫描会占用数百 MB
        while autoreleasepool(invoking: { () -> Bool in
            guard let chunk = try? handle.read(upToCount: 1 << 22), !chunk.isEmpty else { return false }
            buffer.append(chunk)
            let consumed = buffer.withUnsafeBytes { raw -> Int in
                guard let base = raw.baseAddress else { return 0 }
                var position = 0
                while position < raw.count, let newline = memchr(base + position, 0x0A, raw.count - position) {
                    let end = base.distance(to: UnsafeRawPointer(newline))
                    let length = end - position
                    if memmem(base + position, length, needle, needle.count) != nil {
                        let line = Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: base + position),
                                        count: length, deallocator: .none)
                        onLine(line, url.path, cutoff, modified)
                    }
                    position = end + 1
                }
                return position
            }
            if consumed > 0 {
                offset += UInt64(consumed)
                buffer = buffer.subdata(in: (buffer.startIndex + consumed)..<buffer.endIndex)
            }
            return true
        }) {}
        return offset
    }

    func summarize(now: Date) -> Ledger.Totals {
        let today = calendar.startOfDay(for: now)
        var totals = Ledger.Totals(loaded: true)
        for (day, count) in tokens {
            guard let ago = calendar.dateComponents([.day], from: day, to: today).day,
                  (0..<Ledger.days).contains(ago)
            else { continue }
            totals.daily[Ledger.days - 1 - ago] += count
        }
        return totals
    }
}

/// Claude Code 本地会话记录（~/.claude/projects 下的 jsonl）里的 token 用量。
/// 只看最近 14 天，在后台按文件增量解析：第一次全量扫一遍，之后只读新增的部分。
final class Ledger: @unchecked Sendable {
    static let days = 14

    struct Totals: Equatable, Sendable {
        /// 最早 → 今天
        var daily = [Int](repeating: 0, count: Ledger.days)
        var loaded = false

        var today: Int { daily.last ?? 0 }
        var week: Int { daily.suffix(7).reduce(0, +) }
    }

    private let queue = DispatchQueue(label: "kawari.ledger", qos: .utility)
    private let scanner: JSONLScanner
    private var seen: [Int: (day: Date, tokens: Int)] = [:]  // 已计入的消息 → 所属日期与已计入 token

    init(root: URL, calendar: Calendar = .current) {
        scanner = JSONLScanner(root: root, calendar: calendar, needle: #""usage""#)
    }

    func refresh(now: Date, _ done: @escaping @Sendable (Totals) -> Void) {
        queue.async { [self] in done(collect(now: now)) }
    }

    /// 同步版本，供测试使用
    func totals(now: Date) -> Totals {
        queue.sync { collect(now: now) }
    }

    private func collect(now: Date) -> Totals {
        let (_, cutoff) = scanner.scan(now: now) { line, _, cutoff, _ in
            record(line, cutoff: cutoff)
        }
        seen = seen.filter { $0.value.day >= cutoff }
        return scanner.summarize(now: now)
    }

    private func record(_ line: Data, cutoff: Date) {
        guard let entry = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
              entry["type"] as? String == "assistant",
              let message = entry["message"] as? [String: Any],
              let usage = message["usage"] as? [String: Any],
              let id = message["id"] as? String ?? entry["uuid"] as? String
        else { return }
        let count = Self.tokens(usage)
        guard count > 0 else { return }  // 流式过程中的占位，等后面带数字的那一行
        let key = id.hashValue
        if let prev = seen[key] {
            guard count > prev.tokens else { return }
            scanner.tokens[prev.day, default: 0] += count - prev.tokens
            seen[key] = (prev.day, count)
            return
        }
        guard let stamp = entry["timestamp"] as? String,
              let date = ISO8601.parse(stamp),
              date >= cutoff
        else { return }
        let day = scanner.calendar.startOfDay(for: date)
        seen[key] = (day, count)
        scanner.tokens[day, default: 0] += count
    }

    /// 全部 token，含缓存读写（与 ccusage 的口径一致）。顶层为 0 时以 iterations 为准
    static func tokens(_ usage: [String: Any]) -> Int {
        func sum(_ usage: [String: Any]) -> Int {
            ["input_tokens", "output_tokens", "cache_creation_input_tokens", "cache_read_input_tokens"]
                .reduce(0) { $0 + ((usage[$1] as? NSNumber)?.intValue ?? 0) }
        }
        let total = sum(usage)
        if total > 0 { return total }
        return (usage["iterations"] as? [[String: Any]])?.reduce(0) { $0 + sum($1) } ?? 0
    }
}

/// Codex 本地会话记录（~/.codex/sessions 下的 rollout-*.jsonl）里的 token 用量与最新 rate_limits。
/// 每个会话文件里的 total_token_usage 是累计值，按文件增量求差值，避免重复计入。
final class CodexLedger: @unchecked Sendable {
    struct Snapshot: Equatable, Sendable {
        var totals = Ledger.Totals()
        var latestLimits: Limits?
        var latestTimestamp: Date?
    }

    private let queue = DispatchQueue(label: "kawari.codex.ledger", qos: .utility)
    private let scanner: JSONLScanner
    private var sessionMax: [String: (day: Date, tokens: Int)] = [:]
    private var latestLimits: Limits?
    private var latestTimestamp: Date?

    init(root: URL, calendar: Calendar = .current) {
        scanner = JSONLScanner(root: root, calendar: calendar, needle: #""token_count""#)
    }

    func refresh(now: Date, _ done: @escaping @Sendable (Snapshot) -> Void) {
        queue.async { [self] in done(collect(now: now)) }
    }

    func snapshot(now: Date) -> Snapshot {
        queue.sync { collect(now: now) }
    }

    private func collect(now: Date) -> Snapshot {
        let (activePaths, cutoff) = scanner.scan(now: now) { line, filePath, cutoff, modified in
            record(line, filePath: filePath, cutoff: cutoff, fallbackDate: modified)
        }
        sessionMax = sessionMax.filter { activePaths.contains($0.key) && $0.value.day >= cutoff }
        return Snapshot(totals: scanner.summarize(now: now), latestLimits: latestLimits, latestTimestamp: latestTimestamp)
    }

    private func record(_ line: Data, filePath: String, cutoff: Date, fallbackDate: Date) {
        guard let entry = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
              let payload = entry["payload"] as? [String: Any],
              payload["type"] as? String == "token_count"
        else { return }
        let stamp = (entry["timestamp"] as? String).flatMap(ISO8601.parse) ?? fallbackDate

        if let rateLimits = payload["rate_limits"] as? [String: Any] {
            let parsed = Limits.parseRateLimits(rateLimits)
            if parsed.fiveHour != nil || parsed.sevenDay != nil,
               latestTimestamp == nil || stamp >= latestTimestamp! {
                latestTimestamp = stamp
                latestLimits = parsed
            }
        }

        guard stamp >= cutoff,
              let info = payload["info"] as? [String: Any],
              let usage = info["total_token_usage"] as? [String: Any]
        else { return }
        let total = (usage["total_tokens"] as? NSNumber)?.intValue ?? 0
        let count = total > 0 ? total
            : ["input_tokens", "output_tokens", "cached_input_tokens", "reasoning_output_tokens"]
                .reduce(0) { $0 + ((usage[$1] as? NSNumber)?.intValue ?? 0) }
        guard count > 0 else { return }
        let day = scanner.calendar.startOfDay(for: stamp)
        if let prev = sessionMax[filePath] {
            guard count > prev.tokens else { return }
            scanner.tokens[prev.day, default: 0] += count - prev.tokens
            sessionMax[filePath] = (prev.day, count)
        } else {
            sessionMax[filePath] = (day, count)
            scanner.tokens[day, default: 0] += count
        }
    }
}

enum Format {
    /// 1234 → 1.2K，12345678 → 12M
    static func tokens(_ count: Int) -> String {
        let units: [(Double, String)] = [(1e9, "B"), (1e6, "M"), (1e3, "K")]
        let value = Double(count)
        for (index, (size, unit)) in units.enumerated() where value >= size {
            let scaled = value / size
            if scaled < 9.95 { return String(format: "%.1f", scaled) + unit }
            let rounded = Int(scaled.rounded())
            if rounded >= 1000, index > 0 { return "1.0" + units[index - 1].1 }
            return "\(rounded)\(unit)"
        }
        return "\(count)"
    }

    /// 距离重置：45m、1h 20m、3d 4h
    static func until(_ date: Date, now: Date) -> String {
        let minutes = max(Int((date.timeIntervalSince(now) / 60).rounded(.up)), 0)
        if minutes < 60 { return "\(minutes)m" }
        let hours = minutes / 60
        if hours < 24 { return minutes % 60 == 0 ? "\(hours)h" : "\(hours)h \(minutes % 60)m" }
        return hours % 24 == 0 ? "\(hours / 24)d" : "\(hours / 24)d \(hours % 24)h"
    }

    /// 输出速度（tok/s）：≥ 1 取整，否则保留 1 位小数
    static func speed(_ tps: Double?) -> String {
        guard let tps, tps.isFinite, tps > 0 else { return "—" }
        return tps >= 1 ? "\(Int(tps.rounded())) tok/s" : String(format: "%.1f tok/s", tps)
    }

    /// 耗时 / 首字时间（ms → 秒或毫秒）
    static func durationMs(_ ms: Int?) -> String {
        guard let ms, ms > 0 else { return "—" }
        if ms < 1000 { return "\(ms)ms" }
        let seconds = Double(ms) / 1000
        if seconds < 60 { return String(format: "%.1fs", seconds) }
        let minutes = Int(seconds) / 60
        let rem = Int(seconds) % 60
        return rem == 0 ? "\(minutes)m" : "\(minutes)m \(rem)s"
    }

    /// 缓存命中率（0–1 → 百分比）
    static func hitRate(_ rate: Double?) -> String {
        guard let rate, rate.isFinite else { return "—" }
        let pct = min(max(rate * 100, 0), 100)
        if pct >= 99.95 { return "100%" }
        return String(format: "%.1f%%", pct)
    }
}

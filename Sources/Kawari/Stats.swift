import Foundation
import SQLite3

/// 单条本地会话请求记录（由 Claude / Codex / AGY 本地日志增量解析，无需代理）
struct RequestRecord: Equatable, Sendable {
    /// 估算速度的合理边界：过滤极短响应与异常时钟偏移，口径与 cc-switch 一致
    static let minPlausibleLatencyMs = 100
    static let maxPlausibleLatencyMs = 60 * 60 * 1000
    static let speedMinOutputTokens = 20
    static let speedMinDurationMs = 100
    static let speedMaxTPS: Double = 2000

    var id: String
    var tool: Tool
    var timestamp: Date
    var model: String?
    /// 非缓存的新增输入 token
    var inputTokens: Int
    var outputTokens: Int
    var cacheReadTokens: Int
    var cacheWriteTokens: Int
    /// 总耗时（ms，含首字等待）
    var latencyMs: Int?
    /// 首字时间 TTFT（ms）
    var firstTokenMs: Int?

    var totalTokens: Int { inputTokens + outputTokens + cacheReadTokens + cacheWriteTokens }

    /// 缓存命中率 = 缓存读 ÷（新增输入 + 缓存写 + 缓存读）
    var cacheHitRate: Double? {
        let cacheable = inputTokens + cacheWriteTokens + cacheReadTokens
        guard cacheable > 0 else { return nil }
        return Double(cacheReadTokens) / Double(cacheable)
    }

    /// 满足速度统计条件的 (输出 token, 总耗时 ms)
    /// 本地会话日志统一使用含首字等待的总耗时（与 cc-switch 本地估算口径一致），避免思考/预填充阶段被剔除导致速度虚高
    var speedSample: (output: Int, durationMs: Int)? {
        guard outputTokens >= Self.speedMinOutputTokens,
              let ms = latencyMs, ms >= Self.speedMinDurationMs
        else { return nil }
        let tps = Double(outputTokens) / (Double(ms) / 1000)
        guard tps.isFinite, tps > 0, tps <= Self.speedMaxTPS else { return nil }
        return (outputTokens, ms)
    }

    var tokensPerSecond: Double? {
        guard let sample = speedSample else { return nil }
        return Double(sample.output) / (Double(sample.durationMs) / 1000)
    }

    static func plausibleLatency(startMs: Int64, endMs: Int64) -> Int? {
        let diff = endMs - startMs
        guard diff >= Int64(minPlausibleLatencyMs), diff <= Int64(maxPlausibleLatencyMs) else { return nil }
        return Int(diff)
    }

    static func plausibleFirstToken(startMs: Int64, firstOutputMs: Int64, latencyMs: Int) -> Int? {
        let diff = firstOutputMs - startMs
        guard diff > 0, diff <= Int64(latencyMs) else { return nil }
        return Int(diff)
    }
}

/// 统计窗口的时间范围
enum StatsRange: Int, CaseIterable, Sendable {
    case today = 1
    case sevenDays = 7
    case fourteenDays = 14

    var title: String {
        switch self {
        case .today: String(localized: "今天")
        case .sevenDays: String(localized: "7 天")
        case .fourteenDays: String(localized: "14 天")
        }
    }

    func cutoff(now: Date, calendar: Calendar = .current) -> Date {
        let startOfToday = calendar.startOfDay(for: now)
        return calendar.date(byAdding: .day, value: 1 - rawValue, to: startOfToday) ?? startOfToday
    }
}

/// 统计窗口的汇总指标
struct StatsSummary: Equatable, Sendable {
    struct Bucket: Equatable, Sendable {
        var label: String
        var tokens: Int
        var requests: Int
        var isCurrent: Bool
    }

    struct ModelStat: Equatable, Sendable {
        var model: String
        var tool: Tool
        var tokens: Int
        var requests: Int
        var tokensPerSecond: Double?
    }

    var requests = 0
    var totalTokens = 0
    var inputTokens = 0
    var outputTokens = 0
    var cacheReadTokens = 0
    var cacheWriteTokens = 0
    /// 汇总速度 = Σ有效输出 ÷ Σ有效生成时间（加权，不被短请求带偏）
    var tokensPerSecond: Double?
    var speedSampleCount = 0
    /// 首字时间中位数（ms）
    var medianFirstTokenMs: Int?
    var firstTokenSampleCount = 0
    var cacheHitRate: Double?
    var topModels: [ModelStat] = []

    static func aggregate(_ records: [RequestRecord]) -> StatsSummary {
        var summary = StatsSummary()
        var speedOutput = 0
        var speedMs = 0
        var ttfts: [Int] = []
        ttfts.reserveCapacity(records.count)

        struct ModelAcc {
            var tool: Tool
            var tokens = 0
            var requests = 0
            var speedOut = 0
            var speedMs = 0
        }
        var byModel: [String: ModelAcc] = [:]

        for r in records {
            summary.requests += 1
            summary.inputTokens += r.inputTokens
            summary.outputTokens += r.outputTokens
            summary.cacheReadTokens += r.cacheReadTokens
            summary.cacheWriteTokens += r.cacheWriteTokens
            summary.totalTokens += r.totalTokens

            let sample = r.speedSample
            if let sample {
                speedOutput += sample.output
                speedMs += sample.durationMs
                summary.speedSampleCount += 1
            }
            if let ttft = r.firstTokenMs, ttft > 0 {
                ttfts.append(ttft)
            }
            if let model = r.model {
                var acc = byModel[model] ?? ModelAcc(tool: r.tool)
                acc.tokens += r.totalTokens
                acc.requests += 1
                if let sample {
                    acc.speedOut += sample.output
                    acc.speedMs += sample.durationMs
                }
                byModel[model] = acc
            }
        }

        if speedOutput > 0, speedMs > 0 {
            summary.tokensPerSecond = Double(speedOutput) / (Double(speedMs) / 1000)
        }
        let cacheable = summary.inputTokens + summary.cacheWriteTokens + summary.cacheReadTokens
        if cacheable > 0 {
            summary.cacheHitRate = Double(summary.cacheReadTokens) / Double(cacheable)
        }
        if !ttfts.isEmpty {
            ttfts.sort()
            let mid = ttfts.count / 2
            summary.medianFirstTokenMs = ttfts.count % 2 == 1 ? ttfts[mid] : (ttfts[mid - 1] + ttfts[mid]) / 2
            summary.firstTokenSampleCount = ttfts.count
        }
        summary.topModels = byModel.map { model, acc in
            let tps = (acc.speedOut > 0 && acc.speedMs > 0) ? Double(acc.speedOut) / (Double(acc.speedMs) / 1000) : nil
            return ModelStat(model: model, tool: acc.tool, tokens: acc.tokens, requests: acc.requests, tokensPerSecond: tps)
        }
        .sorted { a, b in a.tokens != b.tokens ? a.tokens > b.tokens : a.requests > b.requests }
        return summary
    }

    /// 构造趋势柱状图分桶：「今天」按 24 小时，「7 天 / 14 天」按自然日
    static func buckets(_ records: [RequestRecord], range: StatsRange, now: Date, calendar: Calendar = .current) -> [Bucket] {
        if range == .today {
            let startOfDay = calendar.startOfDay(for: now)
            let currentHour = calendar.component(.hour, from: now)
            var result = (0..<24).map { hour in
                Bucket(label: String(format: "%02d:00", hour), tokens: 0, requests: 0, isCurrent: hour == currentHour)
            }
            for r in records where r.timestamp >= startOfDay {
                let hour = calendar.component(.hour, from: r.timestamp)
                if result.indices.contains(hour) {
                    result[hour].tokens += r.totalTokens
                    result[hour].requests += 1
                }
            }
            return result
        }
        let days = range.rawValue
        let today = calendar.startOfDay(for: now)
        var result: [Bucket] = []
        result.reserveCapacity(days)
        for offset in stride(from: days - 1, through: 0, by: -1) {
            let day = calendar.date(byAdding: .day, value: -offset, to: today) ?? today
            let m = calendar.component(.month, from: day)
            let d = calendar.component(.day, from: day)
            result.append(Bucket(label: String(format: "%02d-%02d", m, d), tokens: 0, requests: 0, isCurrent: offset == 0))
        }
        for r in records {
            let day = calendar.startOfDay(for: r.timestamp)
            guard let ago = calendar.dateComponents([.day], from: day, to: today).day,
                  (0..<days).contains(ago)
            else { continue }
            let idx = days - 1 - ago
            result[idx].tokens += r.totalTokens
            result[idx].requests += 1
        }
        return result
    }
}

// MARK: - AGY 本地 Token 统计（供菜单栏面板 14 天趋势图）

/// Antigravity 本地会话记录（~/.gemini/antigravity*/brain/<id>/.system_generated/logs/transcript_full.jsonl）的 14 天增量统计
final class AgyLedger: @unchecked Sendable {
    private let queue = DispatchQueue(label: "kawari.agy.ledger", qos: .utility)
    private let roots: [URL]
    private let calendar: Calendar
    private var cache: [String: (stamp: FileStamp, daily: [Date: Int])] = [:]

    init(roots: [URL], calendar: Calendar = .current) {
        self.roots = roots
        self.calendar = calendar
    }

    func refresh(now: Date, _ done: @escaping @Sendable (Ledger.Totals) -> Void) {
        queue.async { [self] in done(collect(now: now)) }
    }

    func totals(now: Date) -> Ledger.Totals {
        queue.sync { collect(now: now) }
    }

    private func collect(now: Date) -> Ledger.Totals {
        let cutoff = StatsRange.fourteenDays.cutoff(now: now, calendar: calendar)
        let files = AgyTranscript.files(in: roots, modifiedAfter: cutoff)
        let activePaths = Set(files.map(\.url.path))
        cache = cache.filter { activePaths.contains($0.key) }

        for entry in files {
            guard let stamp = FileStamp.of(entry.url) else { continue }
            if cache[entry.url.path]?.stamp == stamp { continue }
            let records = AgyTranscript.parse(entry.url, sessionID: entry.sessionID, cutoff: cutoff, includeNativeTiming: false)
            var daily: [Date: Int] = [:]
            for r in records {
                daily[calendar.startOfDay(for: r.timestamp), default: 0] += r.totalTokens
            }
            cache[entry.url.path] = (stamp, daily)
        }

        let today = calendar.startOfDay(for: now)
        var totals = Ledger.Totals(loaded: true)
        for (_, entry) in cache {
            for (day, count) in entry.daily {
                guard let ago = calendar.dateComponents([.day], from: day, to: today).day,
                      (0..<Ledger.days).contains(ago)
                else { continue }
                totals.daily[Ledger.days - 1 - ago] += count
            }
        }
        return totals
    }
}

// MARK: - 按需请求明细与速度统计（Claude / Codex / AGY）

/// 统计窗口后端：仅在用户打开统计窗口或点击刷新时在后台增量扫描近 14 天日志，按文件 FileStamp 缓存，零常驻开销
final class StatsStore: @unchecked Sendable {
    private struct FileCacheKey: Equatable {
        var primary: FileStamp
        var companion: FileStamp?
        var companionWal: FileStamp?
    }

    private let queue = DispatchQueue(label: "kawari.stats", qos: .utility)
    private let paths: Paths
    private let calendar: Calendar
    private var fileCache: [String: (key: FileCacheKey, records: [RequestRecord])] = [:]

    init(paths: Paths, calendar: Calendar = .current) {
        self.paths = paths
        self.calendar = calendar
    }

    func refresh(now: Date, _ done: @escaping @Sendable ([RequestRecord]) -> Void) {
        queue.async { [self] in done(collect(now: now)) }
    }

    /// 同步版本，供测试使用
    func records(now: Date) -> [RequestRecord] {
        queue.sync { collect(now: now) }
    }

    private func collect(now: Date) -> [RequestRecord] {
        let cutoff = StatsRange.fourteenDays.cutoff(now: now, calendar: calendar)
        var activeKeys = Set<String>()

        // 1. Claude Code (~/.claude/projects)
        for url in Self.jsonlFiles(in: paths.projects, modifiedAfter: cutoff) {
            let cacheID = "claude:\(url.path)"
            activeKeys.insert(cacheID)
            guard let stamp = FileStamp.of(url) else { continue }
            let key = FileCacheKey(primary: stamp)
            if fileCache[cacheID]?.key != key {
                let parsed = autoreleasepool { ClaudeRequestParser.parse(url, cutoff: cutoff) }
                fileCache[cacheID] = (key, parsed)
            }
        }

        // 2. Codex (~/.codex/sessions)
        for url in Self.jsonlFiles(in: paths.codexSessions, modifiedAfter: cutoff) {
            let cacheID = "codex:\(url.path)"
            activeKeys.insert(cacheID)
            guard let stamp = FileStamp.of(url) else { continue }
            let key = FileCacheKey(primary: stamp)
            if fileCache[cacheID]?.key != key {
                let parsed = autoreleasepool { CodexRequestParser.parse(url, cutoff: cutoff) }
                fileCache[cacheID] = (key, parsed)
            }
        }

        // 3. Antigravity (~/.gemini/antigravity*/brain)
        for entry in AgyTranscript.files(in: paths.agyBrains, modifiedAfter: cutoff) {
            let cacheID = "agy:\(entry.url.path)"
            activeKeys.insert(cacheID)
            guard let stamp = FileStamp.of(entry.url) else { continue }
            let dbURL = AgyNativeTiming.databaseURL(for: entry.url)
            let walURL = dbURL.map { URL(filePath: $0.path + "-wal") }
            let key = FileCacheKey(primary: stamp, companion: dbURL.flatMap(FileStamp.of), companionWal: walURL.flatMap(FileStamp.of))
            if fileCache[cacheID]?.key != key {
                let parsed = autoreleasepool {
                    AgyTranscript.parse(entry.url, sessionID: entry.sessionID, cutoff: cutoff, includeNativeTiming: true)
                }
                fileCache[cacheID] = (key, parsed)
            }
        }

        fileCache = fileCache.filter { activeKeys.contains($0.key) }

        // 按 id 去重（同一条消息跨文件只留较完整的一份），按时间倒序返回
        var byID: [String: RequestRecord] = [:]
        for (_, cached) in fileCache {
            for record in cached.records where record.timestamp >= cutoff {
                if let existing = byID[record.id] {
                    if record.totalTokens > existing.totalTokens
                        || (record.totalTokens == existing.totalTokens && record.latencyMs != nil && existing.latencyMs == nil) {
                        byID[record.id] = record
                    }
                } else {
                    byID[record.id] = record
                }
            }
        }
        return byID.values.sorted { a, b in
            a.timestamp != b.timestamp ? a.timestamp > b.timestamp : a.id > b.id
        }
    }

    private static func jsonlFiles(in root: URL, modifiedAfter cutoff: Date) -> [URL] {
        let keys: [URLResourceKey] = [.contentModificationDateKey]
        guard let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles])
        else { return [] }
        var result: [URL] = []
        for case let url as URL in walker where url.pathExtension == "jsonl" {
            if let modified = (try? url.resourceValues(forKeys: Set(keys)))?.contentModificationDate, modified >= cutoff {
                result.append(url)
            }
        }
        return result
    }
}

// MARK: - 轻量逐行读取与字节级字段抽取（避免把上百 KB 的工具输出行全部 JSON 解析）

private enum LineReader {
    static func forEachLine(in url: URL, _ body: (_ line: UnsafeBufferPointer<UInt8>) -> Void) {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return }
        defer { try? handle.close() }
        var buffer = Data()
        while autoreleasepool(invoking: { () -> Bool in
            guard let chunk = try? handle.read(upToCount: 1 << 22), !chunk.isEmpty else { return false }
            buffer.append(chunk)
            let consumed = buffer.withUnsafeBytes { raw -> Int in
                guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return 0 }
                var pos = 0
                while pos < raw.count, let nl = memchr(base + pos, 0x0A, raw.count - pos) {
                    let end = UnsafeRawPointer(base).distance(to: UnsafeRawPointer(nl))
                    body(UnsafeBufferPointer(start: base + pos, count: end - pos))
                    pos = end + 1
                }
                return pos
            }
            if consumed > 0 {
                buffer = buffer.subdata(in: (buffer.startIndex + consumed)..<buffer.endIndex)
            }
            return true
        }) {}
        if !buffer.isEmpty {
            buffer.withUnsafeBytes { raw in
                guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                body(UnsafeBufferPointer(start: base, count: raw.count))
            }
        }
    }

    /// 仅在 JSON 对象顶层（depth == 1）扫描无转义字符串字段，彻底避免被嵌套对象（如 message.type / content[].type）或工具输出正文误命中
    static func topLevelStrings(_ wanted: Set<String>, in slice: UnsafeBufferPointer<UInt8>) -> [String: String] {
        guard let base = slice.baseAddress, !slice.isEmpty else { return [:] }
        let count = slice.count
        var i = 0
        @inline(__always) func skipWS() {
            while i < count {
                let c = base[i]
                if c == 0x20 || c == 0x09 || c == 0x0D || c == 0x0A { i += 1 } else { break }
            }
        }
        @inline(__always) func readRawString() -> (start: Int, end: Int, escaped: Bool)? {
            guard i < count, base[i] == 0x22 else { return nil }
            i += 1
            let start = i
            var escaped = false
            while i < count {
                let c = base[i]
                if c == 0x5C { escaped = true; i += 2; continue }
                if c == 0x22 { let end = i; i += 1; return (start, end, escaped) }
                i += 1
            }
            return nil
        }
        @inline(__always) func skipValue() {
            guard i < count else { return }
            let c = base[i]
            if c == 0x22 {
                _ = readRawString()
            } else if c == 0x7B || c == 0x5B {
                var depth = 1
                i += 1
                while i < count, depth > 0 {
                    let b = base[i]
                    if b == 0x22 {
                        _ = readRawString()
                    } else if b == 0x7B || b == 0x5B {
                        depth += 1; i += 1
                    } else if b == 0x7D || b == 0x5D {
                        depth -= 1; i += 1
                    } else {
                        i += 1
                    }
                }
            } else {
                while i < count {
                    let b = base[i]
                    if b == 0x2C || b == 0x7D || b == 0x5D || b == 0x20 || b == 0x09 || b == 0x0D || b == 0x0A { break }
                    i += 1
                }
            }
        }

        skipWS()
        guard i < count, base[i] == 0x7B else { return [:] }
        i += 1

        var result: [String: String] = [:]
        while i < count {
            skipWS()
            guard i < count else { break }
            if base[i] == 0x7D { break }
            if base[i] == 0x2C { i += 1; continue }
            guard let keySpan = readRawString() else { break }
            skipWS()
            guard i < count, base[i] == 0x3A else { break }
            i += 1
            skipWS()

            let key = keySpan.escaped ? nil
                : String(decoding: UnsafeBufferPointer(start: base + keySpan.start, count: keySpan.end - keySpan.start), as: UTF8.self)
            if let key, wanted.contains(key), i < count, base[i] == 0x22 {
                if let valSpan = readRawString(), !valSpan.escaped, valSpan.end > valSpan.start {
                    result[key] = String(decoding: UnsafeBufferPointer(start: base + valSpan.start, count: valSpan.end - valSpan.start), as: UTF8.self)
                    if result.count == wanted.count { break }
                }
            } else {
                skipValue()
            }
        }
        return result
    }

    /// 在字节切片里快速查找 `"key": "value"`（仅用于结构固定的短子切片，如 Codex 的 payload 行头）
    static func stringField(_ keyNeedle: [UInt8], in slice: UnsafeBufferPointer<UInt8>) -> String? {
        guard let base = slice.baseAddress, !slice.isEmpty,
              let hit = memmem(base, slice.count, keyNeedle, keyNeedle.count)
        else { return nil }
        var pos = UnsafeRawPointer(base).distance(to: hit) + keyNeedle.count
        while pos < slice.count, slice[pos] == 0x20 || slice[pos] == 0x09 { pos += 1 }
        guard pos < slice.count, slice[pos] == 0x22 else { return nil }  // '"'
        pos += 1
        let start = pos
        while pos < slice.count, slice[pos] != 0x22 {
            if slice[pos] == 0x5C { return nil }  // 遇转义放弃快捷路径
            pos += 1
        }
        guard pos < slice.count, pos > start else { return nil }
        return String(decoding: UnsafeBufferPointer(start: base + start, count: pos - start), as: UTF8.self)
    }

    static func contains(_ needle: [UInt8], in slice: UnsafeBufferPointer<UInt8>) -> Bool {
        guard let base = slice.baseAddress, !slice.isEmpty else { return false }
        return memmem(base, slice.count, needle, needle.count) != nil
    }

    static func jsonObject(in slice: UnsafeBufferPointer<UInt8>) -> [String: Any]? {
        guard let base = slice.baseAddress, !slice.isEmpty else { return nil }
        let data = Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: base), count: slice.count, deallocator: .none)
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }
}

// MARK: - Claude Code 请求明细与测速解析

enum ClaudeRequestParser {
    private static let topKeys: Set<String> = ["type", "uuid", "parentUuid", "timestamp", "id"]
    private static let needleUsage = Array(#""usage""#.utf8)

    private struct ChainNode {
        var parent: String?
        var timestampMs: Int64?
        var isAttachment: Bool
    }

    private struct Timing {
        var firstParent: String?
        var requestRef: String?
        var startsAtFirstBlock: Bool
        var firstOutputMs: Int64?
        var endMs: Int64?
    }

    private struct ParsedUsage {
        var id: String
        var timestamp: Date
        var model: String?
        var input: Int
        var output: Int
        var cacheRead: Int
        var cacheWrite: Int
        var total: Int { input + output + cacheRead + cacheWrite }
    }

    static func parse(_ url: URL, cutoff: Date) -> [RequestRecord] {
        var chain: [String: ChainNode] = [:]
        var apiRequests: [String: Int64] = [:]
        var timings: [String: Timing] = [:]
        var usages: [String: ParsedUsage] = [:]

        LineReader.forEachLine(in: url) { line in
            guard !line.isEmpty else { return }
            let fields = LineReader.topLevelStrings(topKeys, in: line)
            let type = fields["type"]
            let timestampMs = fields["timestamp"].flatMap(ISO8601.parseMillis)

            if type == "api-request" {
                if let id = fields["id"], let timestampMs {
                    apiRequests[id] = timestampMs
                }
                return
            }

            if let uuid = fields["uuid"] {
                chain[uuid] = ChainNode(
                    parent: fields["parentUuid"],
                    timestampMs: timestampMs,
                    isAttachment: type == "attachment"
                )
            }

            guard type == "assistant",
                  LineReader.contains(needleUsage, in: line),
                  let entry = LineReader.jsonObject(in: line),
                  let message = entry["message"] as? [String: Any],
                  let usage = message["usage"] as? [String: Any],
                  let msgID = (message["id"] as? String) ?? (entry["uuid"] as? String)
            else { return }

            let blockEndMs = (entry["timestamp"] as? String).flatMap(ISO8601.parseMillis)
            if var t = timings[msgID] {
                if let blockEndMs { t.endMs = max(t.endMs ?? .min, blockEndMs) }
                timings[msgID] = t
            } else {
                let blockIndex = (entry["apiBlockIndex"] as? NSNumber)?.intValue
                let startsAtFirst = blockIndex == nil || blockIndex == 0
                let firstOutputMs: Int64? = {
                    guard startsAtFirst, let blockEndMs,
                          let thinkingMs = (entry["thinkingDurationMs"] as? NSNumber)?.int64Value, thinkingMs > 0,
                          let content = message["content"] as? [[String: Any]],
                          content.first?["type"] as? String == "thinking"
                    else { return nil }
                    return blockEndMs - thinkingMs
                }()
                timings[msgID] = Timing(
                    firstParent: entry["parentUuid"] as? String,
                    requestRef: entry["requestRef"] as? String,
                    startsAtFirstBlock: startsAtFirst,
                    firstOutputMs: firstOutputMs,
                    endMs: blockEndMs
                )
            }

            let counts = extractCounts(usage)
            guard counts.total > 0 else { return }
            let date = (entry["timestamp"] as? String).flatMap(ISO8601.parse) ?? Date(timeIntervalSince1970: 0)
            guard date >= cutoff else { return }
            let model = cleanModel(message["model"] as? String)

            if let prev = usages[msgID], prev.total >= counts.total {
                return
            }
            usages[msgID] = ParsedUsage(
                id: msgID, timestamp: date, model: model,
                input: counts.input, output: counts.output,
                cacheRead: counts.cacheRead, cacheWrite: counts.cacheWrite
            )
        }

        func chainStart(from firstParent: String?) -> Int64? {
            var cursor = firstParent
            for _ in 0..<32 {
                guard let id = cursor, let node = chain[id] else { return nil }
                if !node.isAttachment { return node.timestampMs }
                cursor = node.parent
            }
            return nil
        }

        return usages.values.map { item in
            var latencyMs: Int?
            var firstTokenMs: Int?
            if let timing = timings[item.id], timing.startsAtFirstBlock, let endMs = timing.endMs {
                let cStart = chainStart(from: timing.firstParent)
                let reqStart = timing.requestRef.flatMap { apiRequests[$0] }
                let startMs: Int64? = switch (cStart, reqStart) {
                case (let a?, let b?): max(a, b)
                case (let a?, nil): a
                case (nil, let b?): b
                case (nil, nil): nil
                }
                if let startMs, let lat = RequestRecord.plausibleLatency(startMs: startMs, endMs: endMs) {
                    latencyMs = lat
                    if let first = timing.firstOutputMs {
                        firstTokenMs = RequestRecord.plausibleFirstToken(startMs: startMs, firstOutputMs: first, latencyMs: lat)
                    }
                }
            }
            return RequestRecord(
                id: "claude:\(item.id)", tool: .claude, timestamp: item.timestamp, model: item.model,
                inputTokens: item.input, outputTokens: item.output,
                cacheReadTokens: item.cacheRead, cacheWriteTokens: item.cacheWrite,
                latencyMs: latencyMs, firstTokenMs: firstTokenMs
            )
        }
    }

    private static func extractCounts(_ usage: [String: Any]) -> (input: Int, output: Int, cacheRead: Int, cacheWrite: Int, total: Int) {
        func read(_ dict: [String: Any]) -> (Int, Int, Int, Int) {
            (
                (dict["input_tokens"] as? NSNumber)?.intValue ?? 0,
                (dict["output_tokens"] as? NSNumber)?.intValue ?? 0,
                (dict["cache_read_input_tokens"] as? NSNumber)?.intValue ?? 0,
                (dict["cache_creation_input_tokens"] as? NSNumber)?.intValue ?? 0
            )
        }
        var (i, o, cr, cw) = read(usage)
        if i + o + cr + cw == 0, let iterations = usage["iterations"] as? [[String: Any]] {
            for iter in iterations {
                let (ii, io, icr, icw) = read(iter)
                i += ii; o += io; cr += icr; cw += icw
            }
        }
        return (i, o, cr, cw, i + o + cr + cw)
    }

    private static func cleanModel(_ raw: String?) -> String? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty,
              raw != "<synthetic>", raw.lowercased() != "unknown"
        else { return nil }
        return raw
    }
}

// MARK: - Codex 请求明细与测速解析

enum CodexRequestParser {
    private static let sameFlushSlackMs: Int64 = 100
    private static let keyType = Array(#""type":"#.utf8)
    private static let keyTimestamp = Array(#""timestamp":"#.utf8)
    private static let keyPayload = Array(#""payload":{"#.utf8)
    private static let keyRole = Array(#""role":"#.utf8)
    private static let keyItem = Array(#""item":{"#.utf8)

    private struct Cumulative: Equatable {
        var input = 0
        var cached = 0
        var output = 0
    }

    private struct RequestTimer {
        var lastBoundaryMs: Int64?
        var lastTokenCountMs: Int64?
        var requestStartMs: Int64?
        var lastModelOutputMs: Int64?
        var toolOutputAfterModelMs: Int64?
        var usageRecord: (ms: Int64, usage: Cumulative)?
        var firstOutputMs: Int64?

        mutating func observe(timestampMs: Int64, envelopeType: String, payloadType: String?,
                              role: String?, line: UnsafeBufferPointer<UInt8>, payloadHead: UnsafeBufferPointer<UInt8>) {
            switch envelopeType {
            case "turn_context":
                lastBoundaryMs = max(lastBoundaryMs ?? .min, timestampMs)
            case "token_usage_record":
                if let obj = LineReader.jsonObject(in: line),
                   let payload = obj["payload"] as? [String: Any],
                   let usage = payload["usage"] as? [String: Any] {
                    usageRecord = (timestampMs, CodexRequestParser.parseCumulative(usage))
                }
            case "response_item":
                guard let payloadType else { return }
                if payloadType == "message" {
                    if role == "assistant" {
                        observeModelOutput(timestampMs)
                    } else {
                        lastBoundaryMs = max(lastBoundaryMs ?? .min, timestampMs)
                    }
                } else if payloadType == "reasoning" || payloadType.hasSuffix("_call") {
                    observeModelOutput(timestampMs)
                } else if payloadType.hasSuffix("_output") {
                    lastBoundaryMs = max(lastBoundaryMs ?? .min, timestampMs)
                    if lastModelOutputMs != nil { toolOutputAfterModelMs = timestampMs }
                }
            case "event_msg":
                guard let payloadType else { return }
                if payloadType == "task_started" || payloadType == "turn_aborted" {
                    let boundary = max(lastBoundaryMs ?? .min, timestampMs)
                    let prevToken = lastTokenCountMs
                    self = RequestTimer(lastBoundaryMs: boundary, lastTokenCountMs: prevToken)
                } else if payloadType == "item_completed",
                          let itemType = LineReader.stringField(keyType, in: subSlice(payloadHead, after: keyItem)),
                          itemType == "Reasoning" || itemType == "AgentMessage",
                          let obj = LineReader.jsonObject(in: line),
                          let payload = obj["payload"] as? [String: Any],
                          let started = (payload["started_at_ms"] as? NSNumber)?.int64Value {
                    firstOutputMs = firstOutputMs.map { min($0, started) } ?? started
                }
            default:
                break
            }
        }

        private mutating func observeModelOutput(_ timestampMs: Int64) {
            let trails = requestStartMs == nil && lastTokenCountMs.map { timestampMs - $0 <= sameFlushSlackMs } == true
            guard !trails else { return }
            if requestStartMs == nil { requestStartMs = lastBoundaryMs }
            lastModelOutputMs = timestampMs
            toolOutputAfterModelMs = nil
        }

        mutating func finish(tokenCountMs: Int64?, last: Cumulative?) -> (latencyMs: Int, firstTokenMs: Int?)? {
            let startMs = requestStartMs ?? lastBoundaryMs
            let firstOut = firstOutputMs
            let recordEnd: Int64? = usageRecord.flatMap { rec in
                if let last, rec.usage != last { return nil }
                return rec.ms
            }
            let waitedForTools: Bool = switch (toolOutputAfterModelMs, tokenCountMs) {
            case (let tool?, let tc?): tc - tool <= sameFlushSlackMs
            case (.some, nil): true
            case (nil, _): false
            }
            let endMs = recordEnd ?? (waitedForTools ? lastModelOutputMs : tokenCountMs)

            let nextBoundary: Int64? = switch (lastBoundaryMs, tokenCountMs) {
            case (let a?, let b?): max(a, b)
            case (let a?, nil): a
            case (nil, let b?): b
            case (nil, nil): nil
            }
            self = RequestTimer(lastBoundaryMs: nextBoundary, lastTokenCountMs: tokenCountMs)

            guard let startMs, let endMs,
                  let lat = RequestRecord.plausibleLatency(startMs: startMs, endMs: endMs)
            else { return nil }
            let ttft = firstOut.flatMap { RequestRecord.plausibleFirstToken(startMs: startMs, firstOutputMs: $0, latencyMs: lat) }
            return (lat, ttft)
        }
    }

    static func parse(_ url: URL, cutoff: Date) -> [RequestRecord] {
        var timer = RequestTimer()
        var currentModel: String?
        var prevTotal = Cumulative()
        var records: [RequestRecord] = []
        var eventIndex = 0
        let fileTag = url.deletingPathExtension().lastPathComponent

        LineReader.forEachLine(in: url) { line in
            guard !line.isEmpty, let base = line.baseAddress else { return }
            let headLen = min(line.count, 512)
            let head = UnsafeBufferPointer(start: base, count: headLen)
            guard let envType = LineReader.stringField(keyType, in: head) else { return }
            let payloadHead = subSlice(head, after: keyPayload)
            let payloadType = LineReader.stringField(keyType, in: payloadHead)
            let tsText = LineReader.stringField(keyTimestamp, in: head)
            let tsMs = tsText.flatMap(ISO8601.parseMillis)

            if envType == "turn_context" || (envType == "event_msg" && payloadType == "thread_settings_applied") {
                if let obj = LineReader.jsonObject(in: line),
                   let payload = obj["payload"] as? [String: Any],
                   let model = (payload["model"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !model.isEmpty {
                    currentModel = model
                }
            }

            if envType == "event_msg" && payloadType == "token_count" {
                guard let obj = LineReader.jsonObject(in: line),
                      let payload = obj["payload"] as? [String: Any],
                      let info = payload["info"] as? [String: Any],
                      let totalDict = info["total_token_usage"] as? [String: Any]
                else { return }

                let current = parseCumulative(totalDict)
                let lastDict = info["last_token_usage"] as? [String: Any]
                let lastUsage = lastDict.map(parseCumulative)

                // 分叉或恢复会话的首条 token_count 的 total_token_usage 包含父会话累计值：此时优先用 last_token_usage 作为本次增量
                let delta: Cumulative
                if prevTotal == Cumulative(), let lastUsage,
                   current.input > lastUsage.input || current.output > lastUsage.output {
                    delta = lastUsage
                } else {
                    delta = Cumulative(
                        input: max(0, current.input - prevTotal.input),
                        cached: max(0, current.cached - prevTotal.cached),
                        output: max(0, current.output - prevTotal.output)
                    )
                }

                if delta.input == 0 && delta.cached == 0 && delta.output == 0 { return }
                prevTotal = current
                eventIndex += 1
                let timing = timer.finish(tokenCountMs: tsMs, last: lastUsage)

                let date = tsText.flatMap(ISO8601.parse) ?? Date(timeIntervalSince1970: 0)
                guard date >= cutoff else { return }
                let freshInput = max(0, delta.input - delta.cached)
                records.append(RequestRecord(
                    id: "codex:\(fileTag):\(eventIndex)",
                    tool: .codex, timestamp: date, model: currentModel,
                    inputTokens: freshInput, outputTokens: delta.output,
                    cacheReadTokens: delta.cached, cacheWriteTokens: 0,
                    latencyMs: timing?.latencyMs, firstTokenMs: timing?.firstTokenMs
                ))
                return
            }

            if let tsMs {
                let role = payloadType == "message" ? LineReader.stringField(keyRole, in: payloadHead) : nil
                timer.observe(timestampMs: tsMs, envelopeType: envType, payloadType: payloadType,
                              role: role, line: line, payloadHead: payloadHead)
            }
        }
        return records
    }

    /// Codex 的 input_tokens 已含 cached_input_tokens，output_tokens 已含 reasoning_output_tokens，切勿重复相加
    private static func parseCumulative(_ dict: [String: Any]) -> Cumulative {
        let input = (dict["input_tokens"] as? NSNumber)?.intValue ?? 0
        let cached = (dict["cached_input_tokens"] as? NSNumber)?.intValue ?? 0
        let output = (dict["output_tokens"] as? NSNumber)?.intValue ?? 0
        return Cumulative(input: input, cached: cached, output: output)
    }

    private static func subSlice(_ slice: UnsafeBufferPointer<UInt8>, after needle: [UInt8]) -> UnsafeBufferPointer<UInt8> {
        guard let base = slice.baseAddress, !slice.isEmpty,
              let hit = memmem(base, slice.count, needle, needle.count)
        else { return UnsafeBufferPointer(start: nil, count: 0) }
        let start = UnsafeRawPointer(base).distance(to: hit) + needle.count
        guard start < slice.count else { return UnsafeBufferPointer(start: nil, count: 0) }
        return UnsafeBufferPointer(start: base + start, count: slice.count - start)
    }
}

// MARK: - Antigravity (AGY) Transcript 与原生 SQLite/Protobuf 耗时解析

enum AgyTranscript {
    struct Entry {
        var sessionID: String
        var url: URL
    }

    static func files(in roots: [URL], modifiedAfter cutoff: Date) -> [Entry] {
        let fm = FileManager.default
        var seen = Set<String>()
        var result: [Entry] = []
        for root in roots {
            guard let sessions = try? fm.contentsOfDirectory(
                at: root, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])
            else { continue }
            for session in sessions {
                let id = session.lastPathComponent
                guard !seen.contains(id) else { continue }
                let transcript = session.appending(path: ".system_generated/logs/transcript_full.jsonl")
                guard let values = try? transcript.resourceValues(forKeys: [.contentModificationDateKey]),
                      let modified = values.contentModificationDate, modified >= cutoff
                else { continue }
                seen.insert(id)
                result.append(Entry(sessionID: id, url: transcript))
            }
        }
        return result
    }

    static func parse(_ url: URL, sessionID: String, cutoff: Date, includeNativeTiming: Bool) -> [RequestRecord] {
        var byStep: [Int: [String: Any]] = [:]
        LineReader.forEachLine(in: url) { line in
            guard let row = LineReader.jsonObject(in: line),
                  let step = (row["step_index"] as? NSNumber)?.intValue
            else { return }
            byStep[step] = row
        }

        let orderedSteps = byStep.keys.sorted()
        var currentModel: String?
        var modelByStep: [Int: String] = [:]
        var doneSteps: [Int] = []

        for step in orderedSteps {
            guard let row = byStep[step] else { continue }
            let type = row["type"] as? String
            if type == "USER_INPUT", let content = row["content"] as? String, let m = modelFromSettingsChange(content) {
                currentModel = m
            } else if type == "PLANNER_RESPONSE" {
                if let currentModel { modelByStep[step] = currentModel }
                if row["status"] as? String == "DONE" { doneSteps.append(step) }
            }
        }

        let nativeByStep = (includeNativeTiming && !doneSteps.isEmpty)
            ? AgyNativeTiming.read(for: url, steps: doneSteps)
            : [:]

        var records: [RequestRecord] = []
        for step in doneSteps {
            guard let row = byStep[step] else { continue }
            let input = (row["input_tokens"] as? NSNumber)?.intValue ?? 0
            let output = (row["output_tokens"] as? NSNumber)?.intValue ?? 0
            let cacheRead = (row["cache_read_tokens"] as? NSNumber)?.intValue ?? 0
            let cacheWrite = (row["cache_write_tokens"] as? NSNumber)?.intValue ?? 0
            guard input + output + cacheRead + cacheWrite > 0 else { continue }
            guard let date = parseCreatedAt(row["created_at"]), date >= cutoff else { continue }

            let native = nativeByStep[step]
            let rowModel = (row["model"] as? String).flatMap(cleanModel)
            let model = native?.model ?? rowModel ?? modelByStep[step]
            records.append(RequestRecord(
                id: "agy:\(sessionID):\(step)",
                tool: .agy, timestamp: date, model: model,
                inputTokens: input, outputTokens: output,
                cacheReadTokens: cacheRead, cacheWriteTokens: cacheWrite,
                latencyMs: native?.latencyMs, firstTokenMs: native?.firstTokenMs
            ))
        }
        return records
    }

    static func modelFromSettingsChange(_ content: String) -> String? {
        guard let start = content.range(of: "Model Selection") else { return nil }
        let rest = content[start.lowerBound...]
        guard let to = rest.range(of: " to ") else { return nil }
        let tail = rest[to.upperBound...]
        let end = tail.range(of: ". ")?.lowerBound
            ?? tail.firstIndex(of: "\n")
            ?? tail.firstIndex(of: "`")
            ?? tail.endIndex
        let model = String(tail[..<end]).trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "."))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !model.isEmpty, model.lowercased() != "none" else { return nil }
        return model
    }

    private static func cleanModel(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.lowercased() != "unknown" else { return nil }
        return trimmed
    }

    private static func parseCreatedAt(_ raw: Any?) -> Date? {
        if let str = raw as? String { return ISO8601.parse(str) }
        if let num = (raw as? NSNumber)?.doubleValue, num > 0 {
            return Date(timeIntervalSince1970: num > 1e12 ? num / 1000 : num)
        }
        return nil
    }
}

/// 只读读取 AGY 原生 `conversations/<id>.db` 中每个 step 的精确首字时间、流式耗时与模型 ID（零外部依赖）
enum AgyNativeTiming {
    struct Generation: Equatable, Sendable {
        var model: String?
        var latencyMs: Int?
        var firstTokenMs: Int?
    }

    static func databaseURL(for transcript: URL) -> URL? {
        // brain/<id>/.system_generated/logs/transcript_full.jsonl → conversations/<id>.db
        let session = transcript.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let brain = session.deletingLastPathComponent()
        guard brain.lastPathComponent == "brain" else { return nil }
        let db = brain.deletingLastPathComponent().appending(path: "conversations/\(session.lastPathComponent).db")
        return FileManager.default.isReadableFile(atPath: db.path) ? db : nil
    }

    static func read(for transcript: URL, steps: [Int]) -> [Int: Generation] {
        guard let dbURL = databaseURL(for: transcript) else { return [:] }
        return readDatabase(at: dbURL, steps: steps)
    }

    static func readDatabase(at url: URL, steps: [Int]) -> [Int: Generation] {
        var db: OpaquePointer?
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK,
              let db
        else {
            if let db { sqlite3_close(db) }
            return [:]
        }
        defer { sqlite3_close(db) }
        // 绝不阻塞正在写的 agy 进程
        sqlite3_busy_timeout(db, 0)

        var stepStmt: OpaquePointer?
        var genStmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT metadata FROM steps WHERE idx=?1 AND step_type=15", -1, &stepStmt, nil) == SQLITE_OK,
              sqlite3_prepare_v2(db, "SELECT data FROM gen_metadata WHERE idx=?1", -1, &genStmt, nil) == SQLITE_OK,
              let stepStmt, let genStmt
        else {
            if let stepStmt { sqlite3_finalize(stepStmt) }
            if let genStmt { sqlite3_finalize(genStmt) }
            return [:]
        }
        defer {
            sqlite3_finalize(stepStmt)
            sqlite3_finalize(genStmt)
        }

        var result: [Int: Generation] = [:]
        for step in steps {
            sqlite3_reset(stepStmt)
            sqlite3_bind_int64(stepStmt, 1, Int64(step))
            guard sqlite3_step(stepStmt) == SQLITE_ROW,
                  let metaBytes = blobData(stepStmt, col: 0),
                  let genIdx = decodeStepGenerationIndex(metaBytes)
            else { continue }

            sqlite3_reset(genStmt)
            sqlite3_bind_int64(genStmt, 1, Int64(genIdx))
            guard sqlite3_step(genStmt) == SQLITE_ROW,
                  let genBytes = blobData(genStmt, col: 0)
            else { continue }

            let gen = decodeGeneration(genBytes)
            if gen.model != nil || gen.latencyMs != nil {
                result[step] = gen
            }
        }
        return result
    }

    private static func blobData(_ stmt: OpaquePointer, col: Int32) -> Data? {
        guard let ptr = sqlite3_column_blob(stmt, col) else { return nil }
        let len = Int(sqlite3_column_bytes(stmt, col))
        guard len > 0 else { return nil }
        return Data(bytes: ptr, count: len)
    }

    /// StepMetadata { 20: GenerationReference { 3: uint64 index } }
    static func decodeStepGenerationIndex(_ data: Data) -> UInt64? {
        var foundRef = false
        var index: UInt64 = 0
        ProtoWire.scan(data) { field, value in
            if field == 20, case .bytes(let sub) = value {
                foundRef = true
                ProtoWire.scan(sub) { f, v in
                    if f == 3, case .varint(let n) = v { index = n }
                }
            }
        }
        return foundRef ? index : nil
    }

    /// GenerationMetadata { 1: Response { 11: Duration first_token, 12: Duration streaming, 19: string model, 21: string model_id } }
    static func decodeGeneration(_ data: Data) -> Generation {
        var firstMs: Int64?
        var streamMs: Int64?
        var baseModel: String?
        var tieredModel: String?

        ProtoWire.scan(data) { field, value in
            guard field == 1, case .bytes(let response) = value else { return }
            ProtoWire.scan(response) { f, v in
                switch (f, v) {
                case (11, .bytes(let dur)): firstMs = decodeDurationMs(dur)
                case (12, .bytes(let dur)): streamMs = decodeDurationMs(dur)
                case (19, .bytes(let str)): baseModel = String(data: str, encoding: .utf8)
                case (21, .bytes(let str)): tieredModel = String(data: str, encoding: .utf8)
                default: break
                }
            }
        }

        let latencyMs: Int?
        let firstTokenMs: Int?
        if let f = firstMs, let s = streamMs, f >= 0, s >= 0, f + s > 0, f + s <= Int64(RequestRecord.maxPlausibleLatencyMs) {
            latencyMs = Int(f + s)
            firstTokenMs = f > 0 ? Int(f) : nil
        } else {
            latencyMs = nil
            firstTokenMs = nil
        }

        let mappedBase: String? = switch baseModel {
        case "gemini-pro-orchestrator": "gemini-4-carbon"
        case "gemini-pro-orchestrator-argon", "gemini-pro-orchestrator-g1-pro": "gemini-4-argon"
        case "gemini-pro-orchestrator-neon": "gemini-4-neon"
        case "gemini-flash-worker-agy": "gemini-4-hydrogen"
        default: baseModel
        }
        let filteredTiered = tieredModel.flatMap { raw -> String? in
            let lowered = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if mappedBase != baseModel,
               lowered == "gemini-flash" || lowered == "gemini flash"
                || lowered.hasPrefix("gemini-pro-orchestrator") || lowered == "gemini-flash-worker-agy" {
                return nil
            }
            return raw
        }
        let chosen = [filteredTiered, mappedBase]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty && $0.lowercased() != "unknown" }

        return Generation(model: chosen, latencyMs: latencyMs, firstTokenMs: firstTokenMs)
    }

    /// google.protobuf.Duration { 1: int64 seconds, 2: int32 nanos }
    private static func decodeDurationMs(_ data: Data) -> Int64? {
        var seconds: Int64 = 0
        var nanos: Int64 = 0
        var any = false
        ProtoWire.scan(data) { f, v in
            guard case .varint(let raw) = v else { return }
            if f == 1 { seconds = Int64(bitPattern: raw); any = true }
            if f == 2 { nanos = Int64(bitPattern: raw); any = true }
        }
        guard any, seconds >= 0, nanos >= 0 else { return nil }
        return seconds * 1000 + nanos / 1_000_000
    }
}

/// 极简 Protobuf wire 解析器（只处理 varint / length-delimited，跳过 32/64-bit 标量）
private enum ProtoWire {
    enum Value {
        case varint(UInt64)
        case bytes(Data)
    }

    static func scan(_ data: Data, _ body: (_ field: Int, _ value: Value) -> Void) {
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            var i = 0
            let count = raw.count
            func readVarint() -> UInt64? {
                var result: UInt64 = 0
                var shift: UInt64 = 0
                while i < count, shift < 64 {
                    let b = base[i]
                    i += 1
                    result |= UInt64(b & 0x7F) << shift
                    if (b & 0x80) == 0 { return result }
                    shift += 7
                }
                return nil
            }
            while i < count {
                guard let tag = readVarint() else { return }
                let field = Int(tag >> 3)
                let wire = tag & 0x7
                switch wire {
                case 0:
                    guard let v = readVarint() else { return }
                    body(field, .varint(v))
                case 1:
                    guard i + 8 <= count else { return }
                    i += 8
                case 2:
                    guard let len = readVarint(), len <= UInt64(count - i) else { return }
                    let n = Int(len)
                    body(field, .bytes(Data(bytes: base + i, count: n)))
                    i += n
                case 5:
                    guard i + 4 <= count else { return }
                    i += 4
                default:
                    return
                }
            }
        }
    }
}

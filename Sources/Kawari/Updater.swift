import Foundation

/// 语义化版本号（如 v0.3.1 / 0.3.1），忽略预发布版本以免把测试版推给正式用户
struct SemVer: Comparable, Equatable, Sendable {
    var major: Int
    var minor: Int
    var patch: Int

    static func parse(_ raw: String) -> SemVer? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let clean = trimmed.hasPrefix("v") || trimmed.hasPrefix("V") ? String(trimmed.dropFirst()) : trimmed
        guard !clean.isEmpty, !clean.contains("-") else { return nil }
        let rawParts = clean.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...3).contains(rawParts.count) else { return nil }
        let parts = rawParts.compactMap { Int($0) }
        guard parts.count == rawParts.count, parts.allSatisfy({ $0 >= 0 }) else { return nil }
        return SemVer(
            major: parts[0],
            minor: parts.count > 1 ? parts[1] : 0,
            patch: parts.count > 2 ? parts[2] : 0
        )
    }

    static func < (lhs: SemVer, rhs: SemVer) -> Bool {
        (lhs.major, lhs.minor, lhs.patch) < (rhs.major, rhs.minor, rhs.patch)
    }
}

/// 极低频、无后台定时器的更新检查器：
/// - 向 GitHub releases/latest 发单个不跟随跳转的 HEAD 请求，直接从 Location 头解析最新 tag（无响应体、无 API 限流、无 Cookie）
/// - 自动检查每 7 天最多触发一次（仅在打开面板时惰性触发），离线失败后 12 小时内不重试
@MainActor
final class Updater {
    struct Release: Equatable, Sendable {
        var version: SemVer
        var tag: String
        var url: URL
    }

    enum CheckResult: Equatable, Sendable {
        case updateAvailable(Release)
        case upToDate(String)
        case failed
    }

    nonisolated static let repoURL = URL(string: "https://github.com/dogxii/kawari")!
    nonisolated static let latestURL = URL(string: "https://github.com/dogxii/kawari/releases/latest")!
    /// 自动检查间隔：7 天
    static let autoInterval: TimeInterval = 7 * 86400
    /// 自动检查失败后的静默退避：12 小时
    static let retryCooldown: TimeInterval = 12 * 3600

    private static let lastCheckKey = "lastUpdateCheck"
    private static let cachedTagKey = "cachedLatestTag"

    let currentVersionString: String
    private let currentVersion: SemVer?
    private let defaults: UserDefaults
    private let clock: () -> Date
    private let fetch: @Sendable () async -> Release?

    private(set) var available: Release?
    private(set) var checking = false
    private var lastAutoAttempt: Date?
    var onChange: () -> Void = {}

    init(
        currentVersion: String = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.0.0",
        defaults: UserDefaults = .standard,
        clock: @escaping () -> Date = Date.init,
        fetch: @escaping @Sendable () async -> Release? = Updater.fetchLatestRelease
    ) {
        self.currentVersionString = currentVersion
        self.currentVersion = SemVer.parse(currentVersion)
        self.defaults = defaults
        self.clock = clock
        self.fetch = fetch
        // 恢复上次已发现的新版本提示；用户升级后自动失效
        if let tag = defaults.string(forKey: Self.cachedTagKey),
           let release = Self.release(fromTag: tag),
           isNewer(release) {
            available = release
        } else {
            defaults.removeObject(forKey: Self.cachedTagKey)
        }
    }

    /// 惰性自动检查：距上次成功检查满 7 天、且距上次失败尝试满 12 小时才发起一次请求
    func checkIfDue() {
        guard !checking else { return }
        let now = clock()
        if let lastAttempt = lastAutoAttempt, now.timeIntervalSince(lastAttempt) < Self.retryCooldown { return }
        let lastCheck = defaults.double(forKey: Self.lastCheckKey)
        if lastCheck > 0, now.timeIntervalSince(Date(timeIntervalSince1970: lastCheck)) < Self.autoInterval { return }
        lastAutoAttempt = now
        checking = true
        let fetch = self.fetch
        Task { [weak self] in
            let release = await fetch()
            self?.finish(release: release, manualDone: nil)
        }
    }

    /// 用户手动点击「检查更新…」时立即执行
    func checkNow(_ done: @escaping @MainActor (CheckResult) -> Void) {
        guard !checking else { return }
        checking = true
        onChange()
        let fetch = self.fetch
        Task { [weak self] in
            let release = await fetch()
            self?.finish(release: release, manualDone: done)
        }
    }

    private func finish(release: Release?, manualDone: (@MainActor (CheckResult) -> Void)?) {
        checking = false
        let previous = available
        let result: CheckResult
        if let release {
            defaults.set(clock().timeIntervalSince1970, forKey: Self.lastCheckKey)
            if isNewer(release) {
                available = release
                defaults.set(release.tag, forKey: Self.cachedTagKey)
                result = .updateAvailable(release)
            } else {
                available = nil
                defaults.removeObject(forKey: Self.cachedTagKey)
                result = .upToDate(currentVersionString)
            }
        } else {
            result = .failed
        }
        if available != previous || manualDone != nil { onChange() }
        manualDone?(result)
    }

    private func isNewer(_ release: Release) -> Bool {
        guard let currentVersion else { return false }
        return release.version > currentVersion
    }

    nonisolated static func release(fromTag tag: String) -> Release? {
        guard let version = SemVer.parse(tag),
              let url = URL(string: "https://github.com/dogxii/kawari/releases/tag/\(tag)")
        else { return nil }
        return Release(version: version, tag: tag, url: url)
    }

    /// 从 GitHub releases/latest 的重定向目标中提取 tag
    nonisolated static func extractTag(from location: String) -> String? {
        let marker = "/releases/tag/"
        guard let range = location.range(of: marker) else { return nil }
        let tail = location[range.upperBound...]
        let end = tail.firstIndex(where: { $0 == "/" || $0 == "?" || $0 == "#" }) ?? tail.endIndex
        let tag = String(tail[..<end]).removingPercentEncoding ?? String(tail[..<end])
        return tag.isEmpty ? nil : tag
    }

    /// 发送单个不跟随重定向、无 Cookie 的 HEAD 请求获取最新 Release
    nonisolated static func fetchLatestRelease() async -> Release? {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 10
        config.timeoutIntervalForResource = 10
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        let delegate = NoRedirectDelegate()
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        var request = URLRequest(url: latestURL)
        request.httpMethod = "HEAD"
        request.setValue("kawari", forHTTPHeaderField: "User-Agent")

        guard let (_, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse
        else { return nil }

        let target = http.value(forHTTPHeaderField: "Location") ?? http.url?.absoluteString
        guard let target, let tag = extractTag(from: target) else { return nil }
        return release(fromTag: tag)
    }
}

private final class NoRedirectDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

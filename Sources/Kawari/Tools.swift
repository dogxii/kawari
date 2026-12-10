import Foundation

/// 支持切换的 AI 编程工具
enum Tool: String, CaseIterable, Equatable, Sendable {
    case claude
    case codex
    case agy

    var next: Tool {
        let all = Self.allCases
        return all[(all.firstIndex(of: self)! + 1) % all.count]
    }

    var displayName: String {
        switch self {
        case .claude: "Claude Code"
        case .codex: "Codex"
        case .agy: "Antigravity"
        }
    }

    var shortName: String {
        switch self {
        case .claude: "Claude"
        case .codex: "Codex"
        case .agy: "AGY"
        }
    }

    var commandName: String {
        switch self {
        case .claude: "claude"
        case .codex: "codex"
        case .agy: "agy"
        }
    }

    /// 环境变量名；AGY 靠钥匙串快照切换，不依赖目录环境变量
    var envVar: String? {
        switch self {
        case .claude: "CLAUDE_CONFIG_DIR"
        case .codex: "CODEX_HOME"
        case .agy: nil
        }
    }

    /// 账号编号在共享命名空间（usage、登录脚本、浏览器数据目录）里的前缀
    /// Claude 保持无前缀以完全兼容旧版文件
    func scopedKey(_ key: String) -> String {
        self == .claude ? key : "\(rawValue)-\(key)"
    }

    private static let selectedKey = "selectedTool"

    static var selected: Tool {
        UserDefaults.standard.string(forKey: selectedKey).flatMap(Self.init(rawValue:)) ?? .claude
    }

    static func select(_ tool: Tool) {
        UserDefaults.standard.set(tool.rawValue, forKey: selectedKey)
    }

    static func parseScopedKey(_ scoped: String) -> (tool: Tool, key: String) {
        for candidate in Self.allCases where candidate != .claude {
            let prefix = "\(candidate.rawValue)-"
            if scoped.hasPrefix(prefix) {
                return (candidate, String(scoped.dropFirst(prefix.count)))
            }
        }
        return (.claude, scoped)
    }
}

/// 从 JWT 或 OAuth JSON 凭证中提取邮箱与套餐信息（纯本地解码，不联网）
enum CredentialInspector {
    /// 解码 JWT 的 payload（第二段 Base64URL）
    static func jwtPayload(_ token: String) -> [String: Any]? {
        let parts = token.split(separator: ".")
        guard parts.count >= 2 else { return nil }
        var base64 = String(parts[1])
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = base64.count % 4
        if remainder != 0 { base64 += String(repeating: "=", count: 4 - remainder) }
        guard let data = Data(base64Encoded: base64) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    /// 从任意 OAuth JSON / JWT / go-keyring-base64 封装数据中提取邮箱
    static func extractEmail(from data: Data) -> String? {
        let unwrapped = unwrapGoKeyring(data)
        if let json = (try? JSONSerialization.jsonObject(with: unwrapped)) as? [String: Any] {
            if let email = findEmail(in: json) { return email }
        }
        if let text = String(data: unwrapped, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
           let payload = jwtPayload(text),
           let email = payload["email"] as? String, !email.isEmpty {
            return email
        }
        return nil
    }

    /// zalando/go-keyring 在 macOS 上写入大数据时会加 "go-keyring-base64:" 前缀
    private static func unwrapGoKeyring(_ data: Data) -> Data {
        let prefix = "go-keyring-base64:"
        guard let text = String(data: data, encoding: .utf8),
              text.hasPrefix(prefix),
              let decoded = Data(base64Encoded: String(text.dropFirst(prefix.count)))
        else { return data }
        return decoded
    }

    private static func findEmail(in json: [String: Any]) -> String? {
        for key in ["id_token_email", "email", "emailAddress", "user_email", "account_email"] {
            if let email = json[key] as? String, !email.isEmpty { return email }
        }
        for key in ["id_token", "idToken"] {
            if let jwt = json[key] as? String,
               let email = jwtPayload(jwt)?["email"] as? String, !email.isEmpty {
                return email
            }
        }
        for nested in ["tokens", "token", "oauthAccount", "user", "account", "oauth_token"] {
            if let dict = json[nested] as? [String: Any], let email = findEmail(in: dict) {
                return email
            }
        }
        return nil
    }
}

/// 从 Codex 的 auth.json 读出账号身份与套餐。只读不改。
enum CodexProfile {
    static func read(_ url: URL) -> (email: String, plan: String?)? {
        JSONFile.read(url).flatMap(parse)
    }

    static func parse(_ json: [String: Any]) -> (email: String, plan: String?)? {
        if let tokens = json["tokens"] as? [String: Any],
           let idToken = tokens["id_token"] as? String,
           let payload = CredentialInspector.jwtPayload(idToken) {
            let auth = payload["https://api.openai.com/auth"] as? [String: Any]
            let email = (payload["email"] as? String)
                ?? (auth?["email"] as? String)
                ?? (tokens["account_id"] as? String)
            if let email, !email.isEmpty {
                return (email, plan(auth?["chatgpt_plan_type"] as? String))
            }
        }
        if let key = json["OPENAI_API_KEY"] as? String, !key.isEmpty {
            return ("API Key", "API")
        }
        return nil
    }

    static func plan(_ raw: String?) -> String? {
        guard let raw = raw?.lowercased(), !raw.isEmpty else { return nil }
        switch raw {
        case "plus": return "Plus"
        case "pro": return "Pro"
        case "prolite": return "Pro Lite"
        case "team": return "Team"
        case "business": return "Business"
        case "enterprise": return "Enterprise"
        case "free": return "Free"
        default: return raw.prefix(1).uppercased() + raw.dropFirst()
        }
    }
}

/// Codex 副账号目录：除 auth.json 外，其余全部软链接到 ~/.codex（会话、config.toml、skills 共用）
enum CodexSharing {
    static func isPrivate(_ name: String) -> Bool {
        name.hasPrefix("auth.json") || name == ".DS_Store" || name == "tmp" || name == "log"
    }

    static let seededDirectories = ["sessions", "skills"]

    static func seed(_ primary: URL) throws {
        let fm = FileManager.default
        for name in seededDirectories {
            try fm.createDirectory(at: primary.appending(path: name), withIntermediateDirectories: true)
        }
    }

    static func link(_ dir: URL, to primary: URL) throws {
        try Sharing.link(dir, to: primary, skipping: isPrivate)
    }
}

/// 钥匙串存储抽象：真实环境仅用于读写 AGY 官方活跃条目，测试里替换为内存替身（绝不碰系统钥匙串）
protocol KeychainStore: Sendable {
    func read(service: String, account: String) -> Data?
    func write(_ data: Data, service: String, account: String) -> Bool
    func delete(service: String, account: String) -> Bool
}

/// 通过 macOS 自带的 /usr/bin/security 读写 AGY 官方钥匙串条目：
/// agy（go-keyring）同样通过 /usr/bin/security 创建该条目，因此条目 ACL 天然信任 /usr/bin/security；
/// 相比 ad-hoc 签名的 App 直接调用 SecItem API，走 /usr/bin/security 不会反复弹密码授权框，
/// 且写入通过 `security -i` 的标准输入管道传入十六进制（-X），命令行参数不暴露任何凭证。
struct SystemKeychain: KeychainStore {
    func read(service: String, account: String) -> Data? {
        let (status, out) = run(["find-generic-password", "-s", service, "-a", account, "-w"])
        guard status == 0, !out.isEmpty else { return nil }
        return out.last == 0x0A ? out.dropLast() : out
    }

    func write(_ data: Data, service: String, account: String) -> Bool {
        let hex = data.map { String(format: "%02x", $0) }.joined()
        let line = "add-generic-password -U -s \(quote(service)) -a \(quote(account)) -X \(hex)\n"
        let (status, _) = run(["-i"], input: Data(line.utf8))
        return status == 0
    }

    func delete(service: String, account: String) -> Bool {
        let (status, _) = run(["delete-generic-password", "-s", service, "-a", account])
        return status == 0 || status == 44  // 44 = errSecItemNotFound
    }

    private func quote(_ text: String) -> String {
        let escaped = text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        return "\"\(escaped)\""
    }

    private func run(_ arguments: [String], input: Data? = nil) -> (Int32, Data) {
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/security")
        process.arguments = arguments
        let outPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = FileHandle.nullDevice
        var inPipe: Pipe?
        if input != nil {
            let pipe = Pipe()
            process.standardInput = pipe
            inPipe = pipe
        } else {
            process.standardInput = FileHandle.nullDevice
        }
        guard (try? process.run()) != nil else { return (-1, Data()) }
        if let input, let inPipe {
            inPipe.fileHandleForWriting.write(input)
            try? inPipe.fileHandleForWriting.close()
        }
        let data = outPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, data)
    }
}

/// AGY（Antigravity）账号快照管理：
/// - 凭证快照存在 ~/Library/Application Support/kawari/agy/<key>.cred（目录 0700、文件 0600，不进 ~/.config）
/// - 非敏感元信息（邮箱、套餐）存在 ~/.config/kawari/agy/<key>.json
/// - 仅在同步/切换 AGY 活跃登录态时读写 AGY 官方的 macOS 钥匙串条目（gemini / antigravity）
enum AgyVault {
    /// AGY 官方在 macOS 钥匙串里的候选条目（按优先级探测）
    static let liveEntries: [(service: String, account: String)] = [
        ("gemini", "antigravity"),
        ("gemini", "agy"),
    ]

    struct SlotMeta: Equatable, Sendable {
        var key: String
        var email: String?
        var plan: String?
        var liveService: String?
        var liveAccount: String?
    }

    /// 读取当前活跃的 AGY 钥匙串凭证（返回数据及命中的 service/account）
    static func readLive(from keychain: KeychainStore, preferred: (String, String)? = nil) -> (data: Data, service: String, account: String)? {
        let candidates = preferred.map { [$0] + liveEntries.filter { $0 != preferred! } } ?? liveEntries
        for (service, account) in candidates {
            if let data = keychain.read(service: service, account: account), !data.isEmpty {
                return (data, service, account)
            }
        }
        return nil
    }

    static func writeLive(_ data: Data, to keychain: KeychainStore, service: String? = nil, account: String? = nil) -> Bool {
        let target = (service ?? liveEntries[0].service, account ?? liveEntries[0].account)
        return keychain.write(data, service: target.0, account: target.1)
    }

    static func clearLive(in keychain: KeychainStore) {
        for (service, account) in liveEntries {
            _ = keychain.delete(service: service, account: account)
        }
    }

    static func backupURL(_ key: String, in paths: Paths) -> URL {
        paths.agyVault.appending(path: "\(key).cred")
    }

    static func hasBackup(_ key: String, in paths: Paths) -> Bool {
        FileManager.default.fileExists(atPath: backupURL(key, in: paths).path)
    }

    static func readBackup(_ key: String, in paths: Paths) -> Data? {
        try? Data(contentsOf: backupURL(key, in: paths))
    }

    @discardableResult
    static func writeBackup(_ data: Data, for key: String, in paths: Paths) -> Bool {
        let fm = FileManager.default
        let file = backupURL(key, in: paths)
        do {
            try fm.createDirectory(at: paths.agyVault, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            if !fm.fileExists(atPath: file.path) {
                guard fm.createFile(atPath: file.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
                    return false
                }
                return true
            }
            try data.write(to: file, options: .atomic)
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            return true
        } catch {
            return false
        }
    }

    static func deleteBackup(_ key: String, in paths: Paths) {
        try? FileManager.default.removeItem(at: backupURL(key, in: paths))
    }

    /// 把活跃钥匙串凭证快照到指定本地槽位；仅在凭证或元信息有变化时才写磁盘。
    /// - allowEmailChange: 默认 false，若活跃凭证里的邮箱与该槽位已有邮箱不同则拒绝覆盖（防止后台旧进程刷新 token 污染别的槽位）
    @discardableResult
    static func snapshot(_ live: (data: Data, service: String, account: String),
                         for key: String, in paths: Paths, allowEmailChange: Bool = false) -> Bool {
        let existing = readMeta(key, in: paths)
        let extracted = CredentialInspector.extractEmail(from: live.data)
        if !allowEmailChange,
           let oldEmail = existing?.email, oldEmail != fallbackLabel(for: key),
           let newEmail = extracted, oldEmail.caseInsensitiveCompare(newEmail) != .orderedSame {
            return false
        }
        if readBackup(key, in: paths) != live.data {
            _ = writeBackup(live.data, for: key, in: paths)
        }
        var updated = existing ?? SlotMeta(key: key)
        if let extracted {
            updated.email = extracted
        } else if updated.email == nil {
            updated.email = fallbackLabel(for: key)
        }
        updated.liveService = live.service
        updated.liveAccount = live.account
        if updated != existing {
            try? writeMeta(updated, in: paths)
        }
        return true
    }

    /// 查找邮箱匹配的已有槽位 key（忽略大小写）
    static func findSlot(email: String, in allKeys: [String], paths: Paths) -> String? {
        allKeys.first { key in
            guard let slotEmail = readMeta(key, in: paths)?.email else { return false }
            return slotEmail.caseInsensitiveCompare(email) == .orderedSame
        }
    }

    /// 列出所有非主槽位名（按标准顺序排列）
    static func secondaryKeys(in dir: URL, excluding: Set<String> = []) -> [String] {
        let files = (try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)) ?? []
        return files
            .filter { $0.pathExtension == "json" }
            .map { $0.deletingPathExtension().lastPathComponent }
            .filter { $0 != Account.primaryKey && !excluding.contains($0) }
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    static func metaURL(_ key: String, in paths: Paths) -> URL {
        paths.agyAccounts.appending(path: "\(key).json")
    }

    static func readMeta(_ key: String, in paths: Paths) -> SlotMeta? {
        guard let json = JSONFile.read(metaURL(key, in: paths)) else { return nil }
        return SlotMeta(
            key: key,
            email: json["email"] as? String,
            plan: json["plan"] as? String,
            liveService: json["liveService"] as? String,
            liveAccount: json["liveAccount"] as? String
        )
    }

    static func writeMeta(_ meta: SlotMeta, in paths: Paths) throws {
        try FileManager.default.createDirectory(at: paths.agyAccounts, withIntermediateDirectories: true)
        var json: [String: Any] = [:]
        if let email = meta.email { json["email"] = email }
        if let plan = meta.plan { json["plan"] = plan }
        if let liveService = meta.liveService { json["liveService"] = liveService }
        if let liveAccount = meta.liveAccount { json["liveAccount"] = liveAccount }
        try JSONFile.write(json, to: metaURL(meta.key, in: paths))
    }

    /// 下一个可用的 AGY 槽位编号（2, 3, ...）
    static func nextKey(in paths: Paths, reserved: Set<String>) -> String {
        var n = 2
        while reserved.contains("\(n)") || FileManager.default.fileExists(atPath: metaURL("\(n)", in: paths).path) {
            n += 1
        }
        return "\(n)"
    }

    /// 兜底显示名：若凭证本身未嵌明文邮箱，给它一个可读标识
    static func fallbackLabel(for key: String) -> String {
        key == Account.primaryKey ? "Antigravity" : "Antigravity #\(key)"
    }
}

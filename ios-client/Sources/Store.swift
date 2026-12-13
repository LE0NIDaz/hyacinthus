import Foundation
import UIKit
import CryptoKit

@MainActor
final class AppState: ObservableObject {
    @Published var accounts: [Account] = []
    @Published var activeUID: String = ""
    @Published var lessons: [Lesson] = []
    @Published var busy = false
    @Published var statusText: String = ""

    private let defaults = UserDefaults.standard
    /// 课堂列表请求序号：切号或重新刷新后，旧请求的结果一律丢弃。
    private var lessonsToken = 0

    init() {
        loadAccounts()
        Task { await cloudSyncAll() }
    }

    var active: Account? {
        accounts.first { $0.uid == activeUID } ?? accounts.first
    }

    var site: String { active?.server ?? "https://www.yuketang.cn" }

    func loadAccounts() {
        if let rows = AccountVault.load() {
            accounts = rows
        } else if let data = defaults.data(forKey: "accounts"),
                  let rows = try? JSONDecoder().decode([Account].self, from: data) {
            // 旧版本把含 sessionid 的账号明文写在 UserDefaults，读取后立即搬进 Keychain 并清掉明文。
            accounts = rows
            AccountVault.save(rows)
            defaults.removeObject(forKey: "accounts")
        }
        activeUID = defaults.string(forKey: "activeUid") ?? ""
        if active == nil { activeUID = accounts.first?.uid ?? "" }
    }

    func save(_ account: Account) {
        accounts.removeAll { $0.uid == account.uid }
        accounts.insert(account, at: 0)
        activeUID = account.uid
        persist()
        Task { await cloudSyncAll() }
    }

    func activate(_ uid: String) {
        activeUID = uid
        persist()
        // 切号后旧列表属于上一个账号，先清空并让后续请求的结果作废。
        lessons = []
        statusText = "正在读取课堂…"
        Task { await cloudSyncAll() }
    }

    func removeActive() {
        guard let active else { return }
        accounts.removeAll { $0.uid == active.uid }
        activeUID = accounts.first?.uid ?? ""
        lessons = []
        lessonsToken += 1
        if accounts.isEmpty {
            AccountVault.clear()
            defaults.removeObject(forKey: "activeUid")
        } else {
            persist()
        }
    }

    private func persist() {
        AccountVault.save(accounts)
        defaults.set(activeUID, forKey: "activeUid")
    }

    func refreshLessons() async {
        guard let account = active else { lessons = []; return }
        let token = lessonsToken + 1
        lessonsToken = token
        busy = true
        statusText = "正在读取课堂…"
        defer { busy = false }
        do {
            let rows = try await YktAPI.shared.activeLessons(cookie: account.cookie)
            guard token == lessonsToken, active?.uid == account.uid else { return }
            lessons = rows
            statusText = rows.isEmpty ? "当前没有进行中的课堂" : "共 \(rows.count) 节进行中的课堂"
        } catch {
            guard token == lessonsToken, active?.uid == account.uid else { return }
            lessons = []
            statusText = error.localizedDescription
        }
        await cloudSyncAll()
    }

    /// 把所有已授权账号的课堂池同步到云端，保证多人代签能找到同课堂成员。
    /// 采用并集：小号往往还没进过当前课堂，各自拉 on-lesson 会得到空列表，
    /// 一旦据此跳过就会让云端代签池里只剩扫码者本人。
    func cloudSyncAll() async {
        let base = lessons.flatMap { [$0.id, $0.classroomId] }.filter { !$0.isEmpty }
        for account in accounts where CloudClient.shared.consentAgreed(account.uid) {
            var ids = base
            if account.uid != active?.uid,
               let list = try? await YktAPI.shared.activeLessons(cookie: account.cookie) {
                for id in list.flatMap({ [$0.id, $0.classroomId] }) where !id.isEmpty && !ids.contains(id) {
                    ids.append(id)
                }
            }
            // 即使本次没有课堂也要注册：拿不到 clientToken 的账号永远不会被代签。
            try? await CloudClient.shared.syncSession(account: account, classroomIds: ids)
        }
    }

    /// 扫码发起云端 fan-out 前，把这一节课登记到本机所有已同意共享的账号名下。
    func presync(_ lesson: Lesson) async {
        guard active != nil else { return }
        let base = [lesson.id, lesson.classroomId].filter { !$0.isEmpty }
        for account in accounts where CloudClient.shared.consentAgreed(account.uid) {
            var ids = base
            if account.uid != active?.uid,
               let list = try? await YktAPI.shared.activeLessons(cookie: account.cookie) {
                for id in list.flatMap({ [$0.id, $0.classroomId] }) where !id.isEmpty && !ids.contains(id) {
                    ids.append(id)
                }
            }
            try? await CloudClient.shared.syncSession(account: account, classroomIds: ids)
        }
    }

    func enter(_ lesson: Lesson) async -> LessonEntry? {
        guard let account = active else { return nil }
        busy = true
        statusText = "正在签到…"
        defer { busy = false }
        do {
            return try await YktAPI.shared.enterLesson(lesson, account: account)
        } catch {
            statusText = error.localizedDescription
            return nil
        }
    }
}

/// 账号（含 sessionid 等登录态）存放在 Keychain，不再写入 UserDefaults。
enum AccountVault {
    private static let service = "com.hyacinthus.accounts"
    private static let account = "accounts"

    private static var baseQuery: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }

    static func load() -> [Account]? {
        var query = baseQuery
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data,
              let rows = try? JSONDecoder().decode([Account].self, from: data) else {
            return nil
        }
        return rows
    }

    static func save(_ rows: [Account]) {
        guard let data = try? JSONEncoder().encode(rows) else { return }
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        let status = SecItemUpdate(baseQuery as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            var query = baseQuery
            query.merge(attributes) { _, new in new }
            SecItemAdd(query as CFDictionary, nil)
        }
    }

    static func clear() {
        SecItemDelete(baseQuery as CFDictionary)
    }
}

/// Disk-backed slide image cache, keyed by URL path so refreshed auth keys reuse the same file.
actor SlideCache {
    static let shared = SlideCache()

    private var memory: [String: UIImage] = [:]
    private let ttl: TimeInterval = 12 * 60 * 60

    func image(for url: String) async throws -> UIImage {
        if let cached = memory[url] { return cached }
        guard let remote = URL(string: url) else { throw YktError.message("图片地址无效") }
        let file = cacheFile(for: remote)
        let attributes = try? FileManager.default.attributesOfItem(atPath: file.path)
        let modified = attributes?[.modificationDate] as? Date ?? .distantPast
        if let data = try? Data(contentsOf: file),
           Date().timeIntervalSince(modified) < ttl,
           let image = UIImage(data: data) {
            memory[url] = image
            return image
        }
        let (data, response) = try await URLSession.shared.data(from: remote)
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let image = UIImage(data: data) else {
            throw YktError.message("课件图片加载失败")
        }
        try? data.write(to: file, options: .atomic)
        if memory.count > 60 { memory.removeAll() }
        memory[url] = image
        return image
    }

    func prefetch(_ urls: [String]) async {
        for url in urls {
            if Task.isCancelled { return }
            _ = try? await image(for: url)
        }
    }

    func clear() {
        memory.removeAll()
        try? FileManager.default.removeItem(at: directory)
    }

    private var directory: URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        let dir = base.appendingPathComponent("slides", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func cacheFile(for url: URL) -> URL {
        let key = SHA256.hash(data: Data((url.path.isEmpty ? url.absoluteString : url.path).utf8))
        let name = key.map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent(name + ".img")
    }
}

/// Stores presentations that were opened, so the 课件 tab works offline.
actor PresentationCache {
    static let shared = PresentationCache()

    struct Entry: Codable, Identifiable {
        var id: String { presentation.id }
        var presentation: Presentation
        var savedAt: Date
    }

    func save(_ presentation: Presentation) {
        var rows = all()
        rows.removeAll { $0.presentation.id == presentation.id }
        rows.insert(Entry(presentation: presentation, savedAt: Date()), at: 0)
        rows = Array(rows.prefix(5))
        if let data = try? JSONEncoder().encode(rows) {
            try? data.write(to: file, options: .atomic)
        }
    }

    func all() -> [Entry] {
        guard let data = try? Data(contentsOf: file),
              let rows = try? JSONDecoder().decode([Entry].self, from: data) else { return [] }
        let cutoff = Date().addingTimeInterval(-12 * 60 * 60)
        return rows.filter { $0.savedAt > cutoff }
    }

    func remove(_ id: String) {
        let rows = all().filter { $0.presentation.id != id }
        if let data = try? JSONEncoder().encode(rows) {
            try? data.write(to: file, options: .atomic)
        }
    }

    func clear() {
        try? FileManager.default.removeItem(at: file)
    }

    private var file: URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("presentations.json")
    }
}

import Foundation

struct CloudCheckin {
    var ok: Bool
    var lessonId: String
    var classroomId: String
    var at: Int64
}

struct CloudJob {
    var status: String
    var total: Int
    var verified: Int
    var ok: Int
    var skipped: Int
}

/// 云端 AI 的答题建议：选择题用 choice + alternatives，填空题用 text。
struct AiAnswer {
    var choice: String = ""
    var alternatives: [String] = []
    var confidence: Double = 0
    var reason: String = ""
    var explain: String = ""
    var text: String = ""
}

enum CloudError: LocalizedError {
    case message(String)

    var errorDescription: String? {
        switch self {
        case .message(let text): return text
        }
    }
}

/// 自建云端客户端：隐私授权、会话同步、动态码 fan-out、AI 偏好与代签结果。
final class CloudClient {
    static let shared = CloudClient()

    private let defaults = UserDefaults.standard
    private let session: URLSession
    private let domain: String
    private let fallback: String
    private let consentUnknown = 0
    private let consentAgree = 1
    private let consentDecline = 2

    private init() {
        // 云端地址不写死在源码里：由构建时打入的 CloudConfig.plist 注入（不入库），
        // 缺失时只保留设置里手动填写的地址或纯本地功能。
        var builtinDomain = ""
        var builtinFallback = ""
        if let url = Bundle.main.url(forResource: "CloudConfig", withExtension: "plist"),
           let data = try? Data(contentsOf: url),
           let root = try? PropertyListSerialization.propertyList(
               from: data, options: [], format: nil) as? [String: String] {
            builtinDomain = root["domain"] ?? ""
            builtinFallback = root["fallback"] ?? ""
        }
        domain = builtinDomain
        fallback = builtinFallback

        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 20
        config.timeoutIntervalForResource = 60
        config.httpShouldSetCookies = false
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        session = URLSession(configuration: config)
    }

    // MARK: - 授权与地址

    private func customBase() -> String {
        (defaults.string(forKey: "cloudBase") ?? "").trimmingCharacters(in: .whitespaces)
    }

    func setCustomBase(_ value: String) {
        var url = value.trimmingCharacters(in: .whitespaces)
        while url.hasSuffix("/") { url.removeLast() }
        defaults.set(url, forKey: "cloudBase")
        defaults.removeObject(forKey: "cloudPreferred")
    }

    var configured: Bool { !bases().isEmpty }

    private func bases() -> [String] {
        let custom = customBase()
        if !custom.isEmpty { return [custom] }
        let preferred = defaults.integer(forKey: "cloudPreferred")
        let ordered = preferred == 1 ? [fallback, domain] : [domain, fallback]
        return ordered.filter { !$0.isEmpty }
    }

    private func markPreferred(_ base: String) {
        defaults.set(base == fallback ? 1 : 0, forKey: "cloudPreferred")
    }

    func consent(_ uid: String) -> Int {
        defaults.integer(forKey: "cloudConsent:\(uid)")
    }

    func consentAgreed(_ uid: String) -> Bool { consent(uid) == consentAgree }

    func consentDecided(_ uid: String) -> Bool { consent(uid) != consentUnknown }

    func setConsent(_ uid: String, agree: Bool) {
        defaults.set(agree ? consentAgree : consentDecline, forKey: "cloudConsent:\(uid)")
    }

    func token(_ uid: String) -> String {
        defaults.string(forKey: "cloudToken:\(uid)") ?? ""
    }

    func registered(_ uid: String) -> Bool { !token(uid).isEmpty }

    func revoke(_ uid: String) {
        defaults.set(consentDecline, forKey: "cloudConsent:\(uid)")
        defaults.removeObject(forKey: "cloudToken:\(uid)")
    }

    /// 撤回共享：删除服务端会话、课堂池与 AI 权限。
    func revokeServer(uid: String) async {
        guard registered(uid) else { return }
        _ = try? await request("/api/me/revoke", method: "POST", token: token(uid), body: [:])
    }

    /// 上报课堂结束，服务端收回该课堂所有扫码用户的 AI 权限。
    func reportLessonEnd(uid: String, lessonId: String) async {
        guard registered(uid), !lessonId.isEmpty else { return }
        _ = try? await request("/api/lessons/end", method: "POST",
                               token: token(uid), body: ["lessonId": lessonId])
    }

    // MARK: - 会话同步

    func syncSession(account: Account, classroomIds: [String]) async throws {
        guard consentAgreed(account.uid) else { return }
        var body: [String: Any] = [
            "userId": account.uid,
            "name": account.name,
            "cookie": account.cookie,
            "classroomIds": classroomIds.filter { !$0.isEmpty },
        ]
        if !registered(account.uid) { body["clientToken"] = "" }
        do {
            let root = try await request("/api/users/self-register", method: "POST",
                                         token: token(account.uid), body: body)
            let newToken = root.string("clientToken")
            if !newToken.isEmpty {
                defaults.set(newToken, forKey: "cloudToken:\(account.uid)")
            }
            defaults.removeObject(forKey: "cloudSyncError:\(account.uid)")
        } catch {
            // 同步失败必须留痕：否则界面上只是「等待同步…」，实际永远进不了代签池。
            defaults.set(error.localizedDescription, forKey: "cloudSyncError:\(account.uid)")
            throw error
        }
    }

    /// 最近一次云端会话同步失败的原因，成功同步后清空。
    func syncError(_ uid: String) -> String {
        defaults.string(forKey: "cloudSyncError:\(uid)") ?? ""
    }

    func syncClassrooms(uid: String, classroomIds: [String]) async throws {
        guard registered(uid), !classroomIds.isEmpty else { return }
        _ = try await request("/api/me/classrooms", method: "POST", token: token(uid),
                              body: ["classroomIds": classroomIds])
    }

    func setAutoAnswer(uid: String, enabled: Bool) async throws {
        guard registered(uid) else { return }
        _ = try await request("/api/me/prefs", method: "POST", token: token(uid),
                              body: ["autoAnswer": enabled])
    }

    /// 云端 AI 答题建议：题干 + 选项（或题干图片），返回推荐选项与解析。
    func aiAnswer(uid: String, question: String, options: [String], type: String,
                  imageBase64: String, lessonId: String) async throws -> AiAnswer {
        guard registered(uid) else { throw CloudError.message("尚未开启云端共享") }
        var body: [String: Any] = [
            "mode": "answer",
            "question": question,
            "questionType": type,
            "blankNum": 1,
            "lessonId": lessonId,
            "options": options,
        ]
        if !imageBase64.isEmpty { body["image"] = imageBase64 }
        let root = try await request("/api/ai/chat", method: "POST",
                                     token: token(uid), body: body, timeout: 120)
        guard let answer = root["answer"] as? [String: Any] else {
            throw CloudError.message("AI 没有返回结果")
        }
        var result = AiAnswer()
        result.choice = (answer["choice"] as? String ?? "").trimmingCharacters(in: .whitespaces)
        result.alternatives = (answer["alternatives"] as? [String]) ?? []
        result.confidence = (answer["confidence"] as? NSNumber)?.doubleValue ?? 0
        result.reason = answer["reason"] as? String ?? ""
        result.explain = answer["explain"] as? String ?? ""
        result.text = answer["text"] as? String ?? ""
        return result
    }

    func postQr(uid: String, classroomId: String, qrContent: String) async throws -> String {
        // 扫码者本机账号没注册也要触发云端 fan-out：/api/qr 由服务端按课堂池派发，
        // 不依赖扫码者令牌。否则本机同步失败时会退化成「只签自己」。
        let root = try await request("/api/qr", method: "POST", token: token(uid),
                                     body: ["classroomId": classroomId, "qrContent": qrContent],
                                     timeout: 30)
        let jobId = root.string("jobId")
        if jobId.isEmpty { throw CloudError.message("服务端没有返回任务号") }
        return jobId
    }

    func job(uid: String, id: String) async throws -> CloudJob {
        let root = try await request("/api/jobs/\(id)", token: token(uid))
        let row = (root["job"] as? [String: Any]) ?? [:]
        return CloudJob(status: row.string("status"),
                        total: row.int("total", 0),
                        verified: row.int("verified", 0),
                        ok: row.int("ok", 0),
                        skipped: row.int("skipped", 0))
    }

    func lastCheckin(uid: String) async throws -> CloudCheckin? {
        let root = try await request("/api/me/checkin", token: token(uid))
        guard let row = root["checkin"] as? [String: Any] else { return nil }
        return CloudCheckin(ok: row["ok"] as? Bool ?? false,
                            lessonId: row.string("lessonId"),
                            classroomId: row.string("classroomId"),
                            at: (row["at"] as? NSNumber)?.int64Value ?? 0)
    }

    // MARK: - 网络

    private func request(_ path: String, method: String = "GET", token: String? = nil,
                         body: [String: Any]? = nil, timeout: TimeInterval = 20) async throws
        -> [String: Any] {
        var lastError: Error?
        let bases = bases()
        if bases.isEmpty { throw CloudError.message("未配置云端服务地址") }
        for base in bases {
            do {
                guard let url = URL(string: base + path) else {
                    throw CloudError.message("服务地址无效")
                }
                var request = URLRequest(url: url)
                request.httpMethod = method
                request.timeoutInterval = timeout
                request.setValue("application/json", forHTTPHeaderField: "Accept")
                if let token, !token.isEmpty {
                    request.setValue(token, forHTTPHeaderField: "X-Client-Token")
                }
                if let body {
                    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                    request.httpBody = try JSONSerialization.data(withJSONObject: body)
                }
                let (data, response) = try await session.data(for: request)
                guard let http = response as? HTTPURLResponse else {
                    throw CloudError.message("服务端响应异常")
                }
                let root = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
                let code = root.int("code", -1)
                if http.statusCode >= 400 || code != 0 {
                    let message = root.string("msg")
                    throw CloudError.message(message.isEmpty ? "请求失败（HTTP \(http.statusCode)）" : message)
                }
                markPreferred(base)
                return root
            } catch let error as CloudError {
                throw error
            } catch {
                lastError = error
            }
        }
        throw lastError ?? CloudError.message("网络不可用")
    }
}

import Foundation

enum YktError: LocalizedError {
    case message(String)
    case dynamicQr
    /// 请求超时：请求可能已被服务端受理，不能当作"被拒绝"自动重发。
    case timeout

    var errorDescription: String? {
        switch self {
        case .message(let text): return text
        case .dynamicQr: return "需要扫描动态二维码"
        case .timeout: return "网络超时，请稍后重试"
        }
    }
}

struct LoginResult {
    var cookie: String
    var uid: String
    var name: String
    var school: String
}

struct QrInfo {
    var token: String
    var image: String
}

final class YktAPI {
    static let shared = YktAPI()

    let site = URL(string: "https://www.yuketang.cn")!
    private let session: URLSession
    private static let chromeUA =
        "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 " +
        "(KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36"

    private init() {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 20
        config.timeoutIntervalForResource = 45
        config.httpShouldSetCookies = false
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        session = URLSession(configuration: config)
    }

    private func makeRequest(_ path: String, method: String = "GET", cookie: String? = nil,
                             uid: String? = nil, bearer: String? = nil, referer: String? = nil,
                             app: Bool = false, appFlow: Bool = false,
                             body: Data? = nil, timeout: TimeInterval? = nil) -> URLRequest {
        var request = URLRequest(url: URL(string: path, relativeTo: site)!)
        request.httpMethod = method
        request.httpBody = body
        if let timeout { request.timeoutInterval = timeout }
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if body != nil { request.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        request.setValue(app ? "Android" : Self.chromeUA, forHTTPHeaderField: "User-Agent")
        request.setValue(referer ?? site.absoluteString + "/", forHTTPHeaderField: "Referer")
        request.setValue("ykt", forHTTPHeaderField: "xtbz")
        request.setValue(app ? "app" : "h5", forHTTPHeaderField: "x-client")
        if !app { request.setValue("h5", forHTTPHeaderField: "X-Client") }
        if appFlow { request.setValue("v3", forHTTPHeaderField: "X-App-Flow") }
        if let cookie, !cookie.isEmpty { request.setValue(cookie, forHTTPHeaderField: "Cookie") }
        if let uid, !uid.isEmpty { request.setValue(uid, forHTTPHeaderField: "X-UID") }
        if let bearer, !bearer.isEmpty {
            request.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization")
        }
        return request
    }

    private func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                throw YktError.message("服务器响应异常")
            }
            return (data, http)
        } catch let error as YktError {
            throw error
        } catch let error as URLError where error.code == .timedOut {
            throw YktError.timeout
        } catch {
            throw YktError.message("网络请求失败：\(error.localizedDescription)")
        }
    }

    private func dictionary(_ data: Data) throws -> [String: Any] {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw YktError.message("服务器返回了无法解析的数据")
        }
        return object
    }

    // MARK: - Lesson list and check-in

    func activeLessons(cookie: String) async throws -> [Lesson] {
        let request = makeRequest("/api/v3/classroom/on-lesson", cookie: cookie, app: true)
        let (data, http) = try await send(request)
        guard http.statusCode == 200 else {
            throw YktError.message("无法加载课堂（HTTP \(http.statusCode)）")
        }
        let root = try dictionary(data)
        let code = root.int("code", -1)
        guard code == 0 else {
            throw YktError.message("无法加载课堂，请检查登录状态（\(code)）")
        }
        guard let payload = root["data"] as? [String: Any],
              let rows = (payload["onLessonClassrooms"] ?? payload["on_lesson_classrooms"]) as? [[String: Any]]
        else { return [] }
        return rows.compactMap { row in
            let id = row.string("lessonId", "lesson_id")
            guard id.range(of: "^[0-9]{1,24}$", options: .regularExpression) != nil else { return nil }
            let title = row.string("courseName", "className", "classroomName")
            let classroomId = row.string("classroomId", "classroom_id")
            return Lesson(id: id, title: title.isEmpty ? "课堂 \(id)" : title,
                          classroomId: classroomId)
        }
    }

    func enterLesson(_ lesson: Lesson, account: Account) async throws -> LessonEntry {
        let profile = try await userProfile(cookie: account.cookie)
        var entry = LessonEntry(lessonId: lesson.id, lessonToken: "", bearer: "")
        let body: [String: Any] = ["lessonId": lesson.id, "source": 21, "joinIfNotIn": true]
        let request = makeRequest("/api/v3/lesson/checkin", method: "POST", cookie: account.cookie,
                                  uid: profile.uid, app: true,
                                  body: try JSONSerialization.data(withJSONObject: body))
        let (data, http) = try await send(request)
        let root = try dictionary(data)
        let code = root.int("code", -1)
        guard code == 0 else {
            if code == 50070 { throw YktError.dynamicQr }
            throw YktError.message(checkinMessage(code))
        }
        if let payload = root["data"] as? [String: Any] {
            entry.lessonToken = payload.string("lessonToken", "lesson_token")
        }
        entry.bearer = header(http, "set-auth")
        if entry.lessonToken.isEmpty {
            throw YktError.message("签到成功但未获得课堂令牌，请重试")
        }
        return entry
    }

    /// 扫码后本机立即用 ticket 完成签到，返回课堂令牌。
    func joinByDynamicQr(account: Account, qrContent: String) async throws -> LessonEntry {
        let qrTime = Int64(Date().timeIntervalSince1970 * 1000)
        let verifyBody: [String: Any] = ["qrContent": qrContent, "qrTime": qrTime]
        let verifyRequest = makeRequest("/api/v3/app/qr-code/verify", method: "POST",
                                        cookie: account.cookie, uid: account.uid,
                                        app: true, appFlow: true,
                                        body: try JSONSerialization.data(withJSONObject: verifyBody))
        let (verifyData, _) = try await send(verifyRequest)
        let verifyRoot = try dictionary(verifyData)
        let verifyCode = verifyRoot.int("code", -1)
        guard verifyCode == 0 else {
            throw YktError.message("动态码校验失败（\(verifyCode)）")
        }
        guard let payload = verifyRoot["data"] as? [String: Any] else {
            throw YktError.message("动态码响应不完整")
        }
        let lessonId = payload.string("lessonId", "lesson_id")
        let ticket = payload.string("ticket")
        guard lessonId.range(of: "^[0-9]{1,24}$", options: .regularExpression) != nil,
              !ticket.isEmpty else {
            throw YktError.message("动态码响应不完整")
        }
        let body: [String: Any] = ["source": 21, "lessonId": lessonId,
                                   "joinIfNotIn": true, "ticket": ticket]
        let request = makeRequest("/api/v3/lesson/checkin", method: "POST",
                                  cookie: account.cookie, uid: account.uid,
                                  app: true, appFlow: true,
                                  body: try JSONSerialization.data(withJSONObject: body))
        let (data, http) = try await send(request)
        let root = try dictionary(data)
        let code = root.int("code", -1)
        guard code == 0 else { throw YktError.message("签到未通过（\(code)）") }
        var entry = LessonEntry(lessonId: lessonId, lessonToken: "", bearer: "")
        if let checkin = root["data"] as? [String: Any] {
            entry.lessonToken = checkin.string("lessonToken", "lesson_token")
        }
        entry.bearer = header(http, "set-auth")
        return entry
    }

    func refreshTokens(_ entry: inout LessonEntry, account: Account) async throws {        let profile = try await userProfile(cookie: account.cookie)
        let body: [String: Any] = ["lessonId": entry.lessonId, "source": 21, "joinIfNotIn": true]
        let request = makeRequest("/api/v3/lesson/checkin", method: "POST", cookie: account.cookie,
                                  uid: profile.uid, app: true,
                                  body: try JSONSerialization.data(withJSONObject: body))
        let (data, http) = try await send(request)
        let root = try dictionary(data)
        guard root.int("code", -1) == 0 else {
            throw YktError.message("课堂令牌刷新失败")
        }
        if let payload = root["data"] as? [String: Any] {
            let token = payload.string("lessonToken", "lesson_token")
            if !token.isEmpty { entry.lessonToken = token }
        }
        let bearer = header(http, "set-auth")
        if !bearer.isEmpty { entry.bearer = bearer }
    }

    private func checkinMessage(_ code: Int) -> String {
        switch code {
        case 50070: return "雨课堂要求扫描动态二维码，请按教师要求扫码签到"
        case 50004: return "课堂已结束"
        case 401, 403, 50000: return "签到未获授权，请在官方课堂页检查登录与签到要求（\(code)）"
        default: return "雨课堂未接受签到（\(code)）"
        }
    }

    // MARK: - Presentation

    func presentation(id: String, entry: LessonEntry, account: Account) async throws -> Presentation {
        guard id.range(of: "^[0-9]{1,24}$", options: .regularExpression) != nil else {
            throw YktError.message("课件编号无效")
        }
        let request = makeRequest("/api/v3/lesson/presentation/fetch?presentation_id=\(id)",
                                  cookie: account.cookie, uid: account.uid,
                                  bearer: entry.bearer, app: true)
        let (data, http) = try await send(request)
        let root = try dictionary(data)
        let code = root.int("code", -1)
        if code == 50000 || http.statusCode == 401 {
            throw YktError.message("课堂令牌已失效")
        }
        guard code == 0, let payload = root["data"] as? [String: Any] else {
            throw YktError.message("无法加载课件（\(code)）")
        }
        let title = payload.string("title", "Title")
        let rows = (payload["slides"] ?? payload["Slides"]) as? [[String: Any]] ?? []
        return Presentation(id: id, title: title.isEmpty ? "课堂课件" : title, slides: parseSlides(rows))
    }

    private func parseSlides(_ rows: [[String: Any]]) -> [Slide] {
        var slides: [Slide] = []
        for row in rows {
            var cover = row.string("Cover", "cover", "cover_url", "coverUrl")
            if cover.isEmpty || cover.hasPrefix("rain://") { continue }
            if cover.hasPrefix("//") {
                cover = "https:" + cover
            } else if !cover.hasPrefix("http") {
                cover = "https://qn-scd1.yuketang.cn/" + (cover.hasPrefix("/") ? String(cover.dropFirst()) : cover)
            }
            let id = row.string("lessonSlideID", "lessonSlideId", "id", "slide_id")
            let node = (row["Problem"] ?? row["problem"] ?? row["problemData"]) as? [String: Any]
            slides.append(Slide(id: id, cover: cover, problem: parseProblem(node, cover: cover)))
        }
        return slides
    }

    func parseProblem(_ node: [String: Any]?, cover: String) -> Problem? {
        guard let node else { return nil }
        let id = node.string("ProblemID", "problemID", "problemId", "problemid", "prob", "id")
        guard !id.isEmpty else { return nil }
        let type = mapType(node.string("Type", "type", "problemType", "problemtype"))
        let body = node.string("Body", "body", "Content", "content", "Title", "title")
        let dt = node.int64("Dt", "dt", "Timestamp", "timestamp")
        let bullets = (node["options"] ?? node["Options"] ?? node["Bullets"] ?? node["bullets"]) as? [Any] ?? []
        var options: [ProblemOption] = []
        for (index, raw) in bullets.enumerated() {
            if let text = raw as? String {
                options.append(ProblemOption(label: letter(index), text: text))
            } else if let bullet = raw as? [String: Any] {
                var label = bullet.string("Label", "label", "Key", "key")
                if label.isEmpty { label = letter(index) }
                let value = bullet.string("Value", "value", "Text", "text", "Content", "content", "Body", "body")
                options.append(ProblemOption(label: label, text: value))
            }
        }
        return Problem(id: id, type: type, body: body, options: options, dt: dt, cover: cover)
    }

    private func mapType(_ name: String) -> Int {
        if name.isEmpty { return 1 }
        if let value = Int(name) { return value }
        let lower = name.lowercased()
        if lower.contains("multiplechoicema") || lower.contains("multi") { return 2 }
        if lower.contains("poll") { return 3 }
        if lower.contains("blank") || lower.contains("fill") { return 4 }
        if lower.contains("shortanswer") || lower.contains("subjective") || lower.contains("essay") { return 5 }
        return 1
    }

    private func letter(_ index: Int) -> String {
        guard index >= 0, index < 26 else { return String(index + 1) }
        return String(UnicodeScalar(65 + index)!)
    }

    // MARK: - Answers

    func answer(entry: LessonEntry, account: Account, problem: Problem,
                labels: [String], text: String) async throws -> AnswerResult {
        let result: Any = problem.type >= 4 ? text : labels
        let dt = problem.dt > 0 ? problem.dt : Int64(Date().timeIntervalSince1970)
        let body: [String: Any] = [
            "problemId": problem.id, "dt": dt,
            "problemType": problem.type, "result": result
        ]
        let request = makeRequest("/api/v3/lesson/problem/answer", method: "POST",
                                  cookie: account.cookie, uid: account.uid,
                                  bearer: entry.bearer,
                                  body: try JSONSerialization.data(withJSONObject: body))
        do {
            let (data, http) = try await send(request)
            if http.statusCode >= 500 {
                // 服务端明确拒绝（收题后常见 500）才走补交通道
                return try await retry(entry: entry, account: account, problem: problem,
                                       result: result, dt: dt)
            }
            let root = try dictionary(data)
            let code = root.int("code", -1)
            if code == 50026 {
                return try await retry(entry: entry, account: account, problem: problem,
                                       result: result, dt: dt)
            }
            return AnswerResult(code: code, message: answerMessage(code, root))
        } catch YktError.timeout {
            throw YktError.message("提交结果未知（网络超时），请先确认是否已提交")
        }
    }

    private func retry(entry: LessonEntry, account: Account, problem: Problem,
                       result: Any, dt: Int64) async throws -> AnswerResult {
        let item: [String: Any] = [
            "problemId": problem.id, "dt": dt, "problemType": problem.type,
            "result": result, "retry_times": NSNull()
        ]
        let body: [String: Any] = ["problems": [item]]
        let request = makeRequest("/api/v3/lesson/problem/retry", method: "POST",
                                  cookie: account.cookie, uid: account.uid,
                                  bearer: entry.bearer,
                                  body: try JSONSerialization.data(withJSONObject: body))
        let (data, _) = try await send(request)
        let root = try dictionary(data)
        let code = root.int("code", -1)
        if code == 0 { return AnswerResult(code: 0, message: "作答补交成功") }
        if code == 50028 { return AnswerResult(code: code, message: "该题已在其他端作答") }
        let message = root.string("msg", "message")
        return AnswerResult(code: code, message: message.isEmpty ? "补交失败（\(code)）" : message)
    }

    private func answerMessage(_ code: Int, _ root: [String: Any]) -> String {
        switch code {
        case 0: return "作答已提交"
        case 50028: return "该题已在其他端作答"
        default:
            let message = root.string("msg", "message")
            return message.isEmpty ? "答题失败（\(code)）" : message
        }
    }

    // MARK: - Location check-in

    private func geoPath(_ name: String, _ entry: LessonEntry, extra: String = "") -> String {
        var query = "lesson_id=\(entry.lessonId)&lessonId=\(entry.lessonId)"
        if !extra.isEmpty { query += "&" + extra }
        return "/api/v3/lesson/location-checkin/\(name)?" + query
    }

    private func geoRequest(_ path: String, _ entry: LessonEntry, _ account: Account,
                            body: Data? = nil) -> URLRequest {
        makeRequest(path, method: body == nil ? "GET" : "POST",
                    cookie: account.cookie, bearer: entry.bearer,
                    referer: site.absoluteString + "/lesson/fullscreen/v3/",
                    body: body)
    }

    func geoState(entry: LessonEntry, account: Account) async throws -> GeoState {
        let request = geoRequest(geoPath("teacher-state", entry), entry, account)
        let (data, _) = try await send(request)
        let root = (try? dictionary(data)) ?? [:]
        let code = root.int("code", -1)
        let message = root.string("message", "msg")
        guard code == 0, let payload = root["data"] as? [String: Any] else {
            return GeoState(active: false, centerLat: 0, centerLng: 0, radius: 0, endMs: 0,
                            message: message.isEmpty ? "无法获取位置签到状态（\(code)）" : message)
        }
        let session = (payload["session"] as? [String: Any])
            ?? (payload["locationCheckInSession"] as? [String: Any])
            ?? payload
        let lat = session.double("centerLat", "latitude", "centerLatitude")
        let lng = session.double("centerLng", "longitude", "centerLongitude")
        let radius = session.int("radiusM", session.int("radius", 0))
        let endMs = session.int64("endMs", "endTime", "end_time")
        let status = session.string("status")
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        let active = lat != 0 && lng != 0 && radius > 0
            && (endMs == 0 || endMs > now)
            && status.lowercased() != "ended"
        return GeoState(active: active, centerLat: lat, centerLng: lng, radius: radius,
                        endMs: endMs, message: active ? "" : "老师未开启位置签到或签到已结束")
    }

    func geoEligibility(entry: LessonEntry, account: Account) async throws -> GeoResponse {
        let (data, http) = try await send(geoRequest(geoPath("eligibility", entry), entry, account))
        return geoResponse(data, http)
    }

    func geoPreview(entry: LessonEntry, account: Account,
                    lat: Double, lng: Double) async throws -> GeoResponse {
        let extra = "lat=\(lat)&lng=\(lng)&latitude=\(lat)&longitude=\(lng)"
        let (data, http) = try await send(geoRequest(geoPath("preview", entry, extra: extra), entry, account))
        return geoResponse(data, http)
    }

    func geoSubmit(entry: LessonEntry, account: Account, lat: Double, lng: Double,
                   accuracy: Double, address: String) async throws -> GeoResponse {
        let first: [String: Any] = [
            "lessonId": entry.lessonId, "latitude": lat, "longitude": lng,
            "accuracy": accuracy, "address": address
        ]
        var result = try await sendGeoSubmit(first, entry, account)
        if result.status == 400 || result.status == 422 {
            let second: [String: Any] = [
                "lesson_id": entry.lessonId, "lat": lat, "lng": lng,
                "accuracy": accuracy, "address": address
            ]
            result = try await sendGeoSubmit(second, entry, account)
        }
        return result
    }

    private func sendGeoSubmit(_ body: [String: Any], _ entry: LessonEntry,
                               _ account: Account) async throws -> GeoResponse {
        let data = try JSONSerialization.data(withJSONObject: body)
        let (responseData, http) = try await send(geoRequest(geoPath("submit", entry), entry, account, body: data))
        return geoResponse(responseData, http)
    }

    private func geoResponse(_ data: Data, _ http: HTTPURLResponse) -> GeoResponse {
        let root = (try? dictionary(data)) ?? [:]
        return GeoResponse(status: http.statusCode, code: root.int("code", -1),
                           message: root.string("message", "msg", "m"))
    }

    // MARK: - Profile

    func userProfile(cookie: String) async throws -> (uid: String, name: String, school: String) {
        let request = makeRequest("/api/v3/user/basic-info", cookie: cookie, app: true)
        let (data, _) = try await send(request)
        let root = try dictionary(data)
        guard root.int("code", -1) == 0, let payload = root["data"] as? [String: Any] else {
            throw YktError.message("无法确认学生身份，请重新登录")
        }
        let uid = payload.string("id", "user_id", "userId")
        guard uid.range(of: "^[0-9]{1,24}$", options: .regularExpression) != nil else {
            throw YktError.message("无法确认学生身份，请重新登录")
        }
        let name = payload.string("name", "nickname", "user_name", "userName")
        var school = payload.string("school", "schoolName", "school_name")
        if let node = payload["school"] as? [String: Any] {
            school = node.string("name", "schoolName")
        }
        return (uid, name, school)
    }

    // MARK: - QR login

    func qrPreInfo() async throws -> QrInfo {
        let request = makeRequest("/api/v3/user/login/pre-info")
        let (data, _) = try await send(request)
        let root = try dictionary(data)
        guard root.int("code", -1) == 0, let payload = root["data"] as? [String: Any] else {
            throw YktError.message("无法生成登录二维码（\(root.int("code", -1))）")
        }
        let token = payload.string("token")
        let image = payload.string("qrImage", "qr_image")
        guard !token.isEmpty, !image.isEmpty else {
            throw YktError.message("登录二维码数据为空")
        }
        return QrInfo(token: token, image: image)
    }

    /// Returns nil while the QR code is still waiting to be scanned.
    func pollLogin(token: String) async throws -> LoginResult? {
        let body = try JSONSerialization.data(withJSONObject: ["token": token])
        let request = makeRequest("/api/v3/user/login", method: "POST", body: body, timeout: 40)
        let (data, http) = try await send(request)
        let root = try dictionary(data)
        let code = root.int("code", -1)
        if code == 0 {
            var cookie = mergeCookies("", cookies(from: http))
            guard !cookie.isEmpty else {
                throw YktError.message("登录未返回会话 Cookie，请重新扫码")
            }
            var uid = "", name = "", school = ""
            if let profile = try? await userProfile(cookie: cookie) {
                uid = profile.uid
                name = profile.name
                school = profile.school
            }
            if uid.isEmpty, let payload = root["data"] as? [String: Any] {
                uid = payload.string("user_id", "id")
                name = payload.string("name", "nickname")
            }
            guard !uid.isEmpty else {
                throw YktError.message("登录成功但无法读取账号信息，请重试")
            }
            cookie = mergeCookies(cookie, [])
            return LoginResult(cookie: cookie, uid: uid, name: name, school: school)
        }
        if code == 50400 { throw YktError.message("二维码已过期，请刷新") }
        if [50001, 50002, 50000, -1].contains(code) { return nil }
        let message = root.string("msg", "message")
        throw YktError.message(message.isEmpty ? "登录失败（\(code)）" : message)
    }

    // MARK: - Helpers

    private func header(_ response: HTTPURLResponse, _ name: String) -> String {
        for (key, value) in response.allHeaderFields {
            if String(describing: key).caseInsensitiveCompare(name) == .orderedSame {
                return String(describing: value)
            }
        }
        return ""
    }

    private func cookies(from response: HTTPURLResponse) -> [HTTPCookie] {
        var fields: [String: String] = [:]
        for (key, value) in response.allHeaderFields {
            fields[String(describing: key)] = String(describing: value)
        }
        return HTTPCookie.cookies(withResponseHeaderFields: fields, for: site)
    }

    private func mergeCookies(_ existing: String, _ new: [HTTPCookie]) -> String {
        var map: [String: String] = [:]
        for pair in existing.split(separator: ";") {
            let parts = pair.split(separator: "=", maxSplits: 1)
            if parts.count == 2 {
                map[parts[0].trimmingCharacters(in: .whitespaces)] = parts[1].trimmingCharacters(in: .whitespaces)
            }
        }
        for cookie in new { map[cookie.name] = cookie.value }
        return map.map { "\($0.key)=\($0.value)" }.sorted().joined(separator: "; ")
    }
}

// MARK: - JSON helpers

extension Dictionary where Key == String, Value == Any {
    func string(_ keys: String...) -> String {
        for key in keys {
            if let value = self[key] as? String, !value.isEmpty { return value }
            if let value = self[key] as? NSNumber { return value.stringValue }
        }
        return ""
    }

    func int(_ key: String, _ fallback: Int) -> Int {
        if let value = self[key] as? Int { return value }
        if let value = self[key] as? NSNumber { return value.intValue }
        if let value = self[key] as? String, let parsed = Int(value) { return parsed }
        return fallback
    }

    func int64(_ keys: String...) -> Int64 {
        for key in keys {
            if let value = self[key] as? Int64 { return value }
            if let value = self[key] as? NSNumber { return value.int64Value }
            if let value = self[key] as? String, let parsed = Int64(value) { return parsed }
        }
        return 0
    }

    func double(_ keys: String...) -> Double {
        for key in keys {
            if let value = self[key] as? Double { return value }
            if let value = self[key] as? NSNumber { return value.doubleValue }
            if let value = self[key] as? String, let parsed = Double(value) { return parsed }
        }
        return 0
    }
}

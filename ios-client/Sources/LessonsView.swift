import SwiftUI

struct ActiveLesson: Identifiable, Hashable {
    var id: String { entry.lessonId }
    var lesson: Lesson
    var entry: LessonEntry

    static func == (left: ActiveLesson, right: ActiveLesson) -> Bool {
        left.id == right.id
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }
}

struct LessonsView: View {
    @EnvironmentObject private var app: AppState
    @State private var active: ActiveLesson?
    @State private var geo: ActiveLesson?
    @State private var alertMessage: String?
    @State private var signingLesson: String?
    @State private var scanTarget: Lesson?
    @State private var scanEntry: LessonEntry?
    @State private var scanStatus = "对准屏幕上的动态二维码"
    @State private var scanning = false
    @State private var lastScannedCode = ""
    @State private var qrRounds = 0
    @State private var checkedInLesson: Lesson?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    HStack(alignment: .firstTextBaseline) {
                        Text("正在上课")
                            .font(.system(size: 22, weight: .bold))
                        Spacer()
                        Button("刷新") {
                            Task { await app.refreshLessons() }
                        }
                        .font(.system(size: 14, weight: .medium))
                    }
                    .padding(.top, 8)

                    Text(app.statusText.isEmpty ? "正在读取登录状态…" : app.statusText)
                        .font(.system(size: 13))
                        .foregroundStyle(Theme.onSurfaceVariant)

                    if let account = app.active {
                        Text("\(account.display) · \(account.uid)")
                            .font(.system(size: 12))
                            .foregroundStyle(Theme.onSurfaceVariant)
                    }

                    if app.busy {
                        ProgressView()
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 24)
                    }

                    ForEach(app.lessons) { lesson in
                        Card {
                            VStack(alignment: .leading, spacing: 12) {
                                Text(lesson.title)
                                    .font(.system(size: 17, weight: .semibold))
                                Text(lesson.id)
                                    .font(.system(size: 12, design: .monospaced))
                                    .foregroundStyle(Theme.onSurfaceVariant)
                                ScrollView(.horizontal, showsIndicators: false) {
                                    HStack(spacing: 10) {
                                        Button(signingLesson == lesson.id ? "签到中…" : "进入课堂") {
                                            Task { await enter(lesson) }
                                        }
                                        .buttonStyle(FilledButtonStyle())
                                        .disabled(app.busy || signingLesson != nil)

                                        Button("仅签到") {
                                            Task { await signIn(lesson) }
                                        }
                                        .buttonStyle(TonalButtonStyle())
                                        .disabled(app.busy || signingLesson != nil)

                                        Button("位置签到（实验性）") {
                                            Task { await openGeo(lesson) }
                                        }
                                        .buttonStyle(TonalButtonStyle())
                                        .disabled(app.busy || signingLesson != nil)
                                    }
                                }
                            }
                        }
                    }

                    if app.lessons.isEmpty && !app.busy {
                        Card {
                            VStack(alignment: .leading, spacing: 8) {
                                Text("没有进行中的课堂")
                                    .font(.system(size: 16, weight: .semibold))
                                Text("请确认已扫码登录，且老师已经开始授课。")
                                    .font(.system(size: 13))
                                    .foregroundStyle(Theme.onSurfaceVariant)
                            }
                        }
                    }
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 24)
            }
            .background(Theme.background)
            .navigationDestination(item: $active) { item in
                LessonView(lesson: item.lesson, entry: item.entry, offline: false)
                    .environmentObject(app)
            }
            .sheet(item: $geo) { item in
                GeoCheckinView(lesson: item.lesson, entry: item.entry)
                    .environmentObject(app)
            }
            .sheet(item: $scanTarget) { lesson in
                QRScannerView(title: "扫码签到", status: scanStatus,
                              onCode: { code in handleScan(code, lesson: lesson) },
                              onClose: { closeScan() })
            }
            // iPad 上 confirmationDialog 会退化成顶部一条很窄的气泡，这里统一用 alert。
            .alert("已签到", isPresented: Binding(
                get: { checkedInLesson != nil },
                set: { if !$0 { checkedInLesson = nil } }
            )) {
                Button("仍要扫码签到") {
                    if let lesson = checkedInLesson { openScan(lesson) }
                }
                Button("知道了", role: .cancel) { checkedInLesson = nil }
            } message: {
                Text("云端已为当前账号完成签到。")
            }
            .task {
                if app.lessons.isEmpty { await app.refreshLessons() }
            }
            .alert("提示", isPresented: Binding(
                get: { alertMessage != nil },
                set: { if !$0 { alertMessage = nil } }
            )) {
                Button("好", role: .cancel) {}
            } message: {
                Text(alertMessage ?? "")
            }
        }
    }

    private func enter(_ lesson: Lesson) async {
        guard let account = app.active else {
            alertMessage = "请先在设置里扫码登录"
            return
        }
        signingLesson = lesson.id
        defer { signingLesson = nil }
        app.busy = true
        do {
            var entry = try await YktAPI.shared.enterLesson(lesson, account: account)
            let presentation = try? await YktAPI.shared.presentation(
                id: entry.activePresentationId, entry: entry, account: account)
            entry.presentation = presentation
            active = ActiveLesson(lesson: lesson, entry: entry)
        } catch YktError.dynamicQr {
            openScan(lesson)
        } catch {
            alertMessage = error.localizedDescription
        }
        app.busy = false
    }

    private func signIn(_ lesson: Lesson) async {
        guard let account = app.active else {
            alertMessage = "请先在设置里扫码登录"
            return
        }
        signingLesson = lesson.id
        defer { signingLesson = nil }
        if let checkin = try? await CloudClient.shared.lastCheckin(uid: account.uid),
           checkin.ok, checkin.classroomId == lesson.id,
           Date().timeIntervalSince1970 * 1000 - Double(checkin.at) < 15 * 60 * 1000 {
            checkedInLesson = lesson
            return
        }
        do {
            _ = try await YktAPI.shared.enterLesson(lesson, account: account)
            alertMessage = "签到成功"
        } catch YktError.dynamicQr {
            openScan(lesson)
        } catch {
            alertMessage = error.localizedDescription
        }
    }

    private func openScan(_ lesson: Lesson) {
        scanEntry = nil
        scanning = false
        lastScannedCode = ""
        qrRounds = 0
        scanStatus = "对准屏幕上的动态二维码"
        scanTarget = lesson
        // 在打开取景框之前预同步课堂池：动态码只有约 8 秒有效，
        // 绝不能等到扫到码之后再发同步请求，否则会白白耗掉有效窗口。
        Task { await app.presync(lesson) }
    }

    private func closeScan() {
        let entry = scanEntry
        let lesson = scanTarget
        scanTarget = nil
        scanning = false
        if entry != nil, let lesson {
            finishScan(lesson: lesson)
        } else {
            scanEntry = nil
        }
    }

    private func handleScan(_ code: String, lesson: Lesson) {
        guard let account = app.active, !scanning else { return }
        guard code.contains("/api/v3/lesson/check-in/dynamic-qr-code"),
              code != lastScannedCode else { return }
        lastScannedCode = code
        scanning = true
        scanStatus = "签到中…"
        Task {
            let uid = account.uid
            let registered = CloudClient.shared.registered(uid)
            var jobId: String?
            jobId = try? await CloudClient.shared.postQr(
                uid: uid, classroomId: lesson.id, qrContent: code)
            // 本机账号没进云端代签池时，云端任务里不会有它，必须自己直接签；
            // 同时云端仍按课堂池给其他账号代签，保证「一人扫码，全课堂受益」。
            let localEntry: LessonEntry? = registered
                ? nil
                : (try? await YktAPI.shared.joinByDynamicQr(account: account, qrContent: code))
            var job: CloudJob?
            if let jobId {
                for _ in 0..<15 {
                    try? await Task.sleep(nanoseconds: 500_000_000)
                    job = try? await CloudClient.shared.job(uid: uid, id: jobId)
                    if job?.status != "running" { break }
                }
            }
            let total = job?.total ?? 0
            let ok = job?.ok ?? 0
            if job != nil, total == 0 || ok >= total {
                await MainActor.run {
                    if let localEntry { scanEntry = localEntry }
                    scanStatus = total > 0 ? "扫码完成 · 云端 \(ok)/\(total)" : "扫码完成"
                    finishScan(lesson: lesson)
                }
                return
            }
            if job == nil {
                // 云端不可用：本机兜底签到
                var entry = localEntry
                if entry == nil {
                    entry = try? await YktAPI.shared.joinByDynamicQr(account: account, qrContent: code)
                }
                if let entry {
                    await MainActor.run {
                        scanEntry = entry
                        scanStatus = "扫码完成"
                        finishScan(lesson: lesson)
                    }
                    return
                }
            }
            // 本轮还有账号未签到：保持取景，等老师二维码轮换后补扫
            await MainActor.run {
                scanning = false
                qrRounds += 1
                let canRetry = qrRounds < 5
                if total > 0 {
                    scanStatus = canRetry
                        ? "云端 \(ok)/\(total)，请扫下一张新二维码…"
                        : "云端 \(ok)/\(total)，可进入课堂"
                } else {
                    scanStatus = canRetry ? "二维码已过期，请扫下一张…" : "二维码已过期"
                }
            }
        }
    }

    private func finishScan(lesson: Lesson) {
        guard let account = app.active else { return }
        let entry = scanEntry
        scanEntry = nil
        scanTarget = nil
        scanning = false
        Task {
            var ready = entry
            if ready == nil {
                ready = try? await YktAPI.shared.enterLesson(lesson, account: account)
            }
            guard let ready else {
                await MainActor.run {
                    alertMessage = "已签到，请回到列表重新进入课堂"
                }
                await app.refreshLessons()
                return
            }
            await MainActor.run {
                active = ActiveLesson(lesson: lesson, entry: ready)
            }
        }
    }

    private func openGeo(_ lesson: Lesson) async {
        guard let account = app.active else {
            alertMessage = "请先在设置里扫码登录"
            return
        }
        signingLesson = lesson.id
        defer { signingLesson = nil }
        do {
            let entry = try await YktAPI.shared.enterLesson(lesson, account: account)
            geo = ActiveLesson(lesson: lesson, entry: entry)
        } catch {
            alertMessage = error.localizedDescription
        }
    }
}

import SwiftUI

struct SettingsView: View {
    @EnvironmentObject private var app: AppState
    @State private var showLogin = false
    @State private var showSwitch = false
    @State private var showConsent = false
    @State private var aiAuto = false
    @State private var alertMessage: String?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Text("设置")
                        .font(.system(size: 22, weight: .bold))
                        .padding(.top, 8)

                    SectionTitle(text: "账号")
                    Card {
                        VStack(alignment: .leading, spacing: 10) {
                            Text(app.active?.display ?? "未登录")
                                .font(.system(size: 17, weight: .semibold))
                            Text(accountDetail)
                                .font(.system(size: 13))
                                .foregroundStyle(Theme.onSurfaceVariant)
                            HStack(spacing: 10) {
                                Button("扫码登录") { showLogin = true }
                                    .buttonStyle(FilledButtonStyle())
                                Button("切换账号") { showSwitch = true }
                                    .buttonStyle(TonalButtonStyle())
                                    .disabled(app.accounts.count <= 1)
                                Button("退出登录") { logout() }
                                    .buttonStyle(TonalButtonStyle())
                            }
                            .padding(.top, 4)
                        }
                    }

                    SectionTitle(text: "服务器")
                    Card {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(app.site)
                                .font(.system(size: 14, design: .monospaced))
                            Text("当前固定使用雨课堂官方节点")
                                .font(.system(size: 12))
                                .foregroundStyle(Theme.onSurfaceVariant)
                        }
                    }

                    SectionTitle(text: "云端共享")
                    Card {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(cloudStatus)
                                .font(.system(size: 15, weight: .medium))
                            Text("共享后，当前账号的雨课堂会话会加密保存在自建服务；"
                                 + "同学扫到动态码时，云端会为同课堂成员自动签到，同时解锁 AI 辅助。"
                                 + "可随时撤回，撤回后只保留本地功能。")
                                .font(.system(size: 12))
                                .foregroundStyle(Theme.onSurfaceVariant)
                            HStack(spacing: 10) {
                                Button("隐私说明") { showConsent = true }
                                    .buttonStyle(FilledButtonStyle())
                                    .disabled(app.active == nil)
                                Button("撤回共享") { revokeCloud() }
                                    .buttonStyle(TonalButtonStyle())
                                    .disabled(app.active == nil)
                            }
                        }
                    }

                    SectionTitle(text: "AI 辅助")
                    Card {
                        VStack(alignment: .leading, spacing: 8) {
                            Toggle("自动答题", isOn: $aiAuto)
                                .disabled(!cloudReady)
                                .onChange(of: aiAuto) { _, value in setAiAuto(value) }
                            Text("开启后，云端会在你未打开风信子时用本账号自动作答。"
                                 + "需要云端 AI 权限（用动态码扫码入课后自动获得）。"
                                 + "可能答错、提交过快或触发风控，请自行评估风险。")
                                .font(.system(size: 12))
                                .foregroundStyle(Theme.onSurfaceVariant)
                        }
                    }

                    SectionTitle(text: "存储")
                    Card {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("课件图片保留 12 小时，最多约 5 份课件。")
                                .font(.system(size: 13))
                                .foregroundStyle(Theme.onSurfaceVariant)
                            Button("清空课件缓存") {
                                Task {
                                    await SlideCache.shared.clear()
                                    await PresentationCache.shared.clear()
                                    alertMessage = "课件缓存已清空"
                                }
                            }
                            .buttonStyle(TonalButtonStyle())
                        }
                    }

                    SectionTitle(text: "网页")
                    Card {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("官方网页仅用于查看原始页面，日常功能都在本应用内。")
                                .font(.system(size: 13))
                                .foregroundStyle(Theme.onSurfaceVariant)
                            Link("打开雨课堂网页", destination: URL(string: "https://www.yuketang.cn/web")!)
                                .font(.system(size: 14, weight: .medium))
                        }
                    }

                    SectionTitle(text: "关于")
                    Card {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("风信子 1.1.2（5）")
                                .font(.system(size: 14, weight: .medium))
                            Text("GitHub 开源：ZYTEric/hyacinthus（AGPL-3.0）\n"
                                 + "公开版不含自建服务、私密密钥与答题密钥。")
                                .font(.system(size: 12))
                                .foregroundStyle(Theme.onSurfaceVariant)
                            Text("第三方组件：Apple 系统框架（AVFoundation 等）。\n"
                                 + "图标：Rednotes Moonlight。\n"
                                 + "雨课堂为学堂在线旗下产品，本项目与其无隶属关系。")
                                .font(.system(size: 12))
                                .foregroundStyle(Theme.onSurfaceVariant)
                            Link("打开开源项目",
                                 destination: URL(string: "https://github.com/ZYTEric/hyacinthus")!)
                                .font(.system(size: 14, weight: .medium))
                        }
                    }
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 24)
            }
            .background(Theme.background)
            .sheet(isPresented: $showLogin) {
                LoginView { account in
                    app.save(account)
                    showLogin = false
                    alertMessage = "登录成功：\(account.display)"
                }
            }
            .sheet(isPresented: $showSwitch) {
                AccountSwitchSheet()
                    .environmentObject(app)
            }
            .alert("提示", isPresented: Binding(
                get: { alertMessage != nil },
                set: { if !$0 { alertMessage = nil } }
            )) {
                Button("好", role: .cancel) {}
            } message: {
                Text(alertMessage ?? "")
            }
            .alert("云端共享说明", isPresented: $showConsent) {
                Button("同意共享") { agreeCloud() }
                Button("仅本地", role: .cancel) { declineCloud() }
            } message: {
                Text("开启共享后：\n\n"
                     + "• 当前账号的雨课堂会话会被加密保存在自建服务；\n"
                     + "• 同学扫到动态码时，云端会为同课堂成员自动签到；\n"
                     + "• 共享会话可解锁 AI 辅助答题；\n"
                     + "• 每次登录或切换账号都会自动同步最新会话；\n"
                     + "• 可随时撤回，撤回后只保留本地功能。\n\n"
                     + "不同意也可以继续使用本机签到、课件和 PDF 导出。")
            }
            .onAppear { refreshAi() }
            .onChange(of: app.activeUID) { _, _ in
                refreshAi()
                // 登录或切换账号后立刻补问一次云端共享：否则新账号永远不会进代签池。
                if let account = app.active, !CloudClient.shared.consentDecided(account.uid) {
                    showConsent = true
                }
            }
            .task {
                if let account = app.active,
                   !CloudClient.shared.consentDecided(account.uid) {
                    showConsent = true
                }
            }
        }
    }

    private var cloudStatus: String {
        guard let account = app.active else { return "未登录" }
        if CloudClient.shared.consentAgreed(account.uid) {
            if CloudClient.shared.registered(account.uid) { return "已共享到云端" }
            let error = CloudClient.shared.syncError(account.uid)
            return error.isEmpty ? "已同意共享，等待同步…" : "同步失败：\(error)"
        }
        if CloudClient.shared.consentDecided(account.uid) { return "仅本地模式" }
        return "尚未选择共享方式"
    }

    private var cloudReady: Bool {
        guard let account = app.active else { return false }
        return CloudClient.shared.consentAgreed(account.uid)
            && CloudClient.shared.registered(account.uid)
    }

    private func agreeCloud() {
        guard let account = app.active else { return }
        CloudClient.shared.setConsent(account.uid, agree: true)
        Task { await app.cloudSyncAll() }
        alertMessage = "已开启云端共享"
    }

    private func declineCloud() {
        guard let account = app.active else { return }
        CloudClient.shared.setConsent(account.uid, agree: false)
        alertMessage = "已选择仅本地模式"
    }

    private func revokeCloud() {
        guard let account = app.active else { return }
        Task {
            try? await CloudClient.shared.setAutoAnswer(uid: account.uid, enabled: false)
            await CloudClient.shared.revokeServer(uid: account.uid)
            await MainActor.run {
                CloudClient.shared.revoke(account.uid)
                UserDefaults.standard.set(false, forKey: "aiAuto:\(account.uid)")
                aiAuto = false
                alertMessage = "已撤回云端共享"
            }
        }
    }

    private func refreshAi() {
        guard let uid = app.active?.uid else {
            aiAuto = false
            return
        }
        aiAuto = UserDefaults.standard.bool(forKey: "aiAuto:\(uid)")
    }

    private func setAiAuto(_ enabled: Bool) {
        guard let uid = app.active?.uid, cloudReady else { return }
        UserDefaults.standard.set(enabled, forKey: "aiAuto:\(uid)")
        Task { try? await CloudClient.shared.setAutoAnswer(uid: uid, enabled: enabled) }
    }

    private var accountDetail: String {
        guard let account = app.active else {
            return "扫码登录后可使用签到、实时课堂与答题"
        }
        let school = account.school.isEmpty ? "未绑定学校" : account.school
        let count = app.accounts.count > 1 ? " · 本机 \(app.accounts.count) 个账号" : ""
        return "\(school) · \(account.uid)\(count)"
    }

    private func logout() {
        guard app.active != nil else { return }
        app.removeActive()
        if let next = app.active {
            alertMessage = "已切换到 \(next.display)"
        } else {
            alertMessage = "已退出登录"
        }
    }
}

/// 账号切换面板：iPad 上不能再用 confirmationDialog（会被压成顶部一条细气泡）。
struct AccountSwitchSheet: View {
    @EnvironmentObject private var app: AppState
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                ForEach(app.accounts) { account in
                    Button {
                        app.activate(account.uid)
                        dismiss()
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(account.display)
                                    .font(.system(size: 16, weight: .medium))
                                    .foregroundStyle(Theme.onSurface)
                                Text(account.uid)
                                    .font(.system(size: 12, design: .monospaced))
                                    .foregroundStyle(Theme.onSurfaceVariant)
                            }
                            Spacer()
                            if account.uid == app.activeUID {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundStyle(Theme.primary)
                            }
                        }
                    }
                }
            }
            .navigationTitle("切换账号")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("关闭") { dismiss() }
                }
            }
            .presentationDetents([.medium, .large])
        }
    }
}

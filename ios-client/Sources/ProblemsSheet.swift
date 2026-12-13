import SwiftUI
import UIKit

struct ProblemsSheet: View {
    let problems: [Problem]
    let deadlines: [String: Date]
    /// 老师已收题/结束的题目，仍然可以补答。
    let closed: Set<String>
    let entry: LessonEntry
    let account: Account

    @Environment(\.dismiss) private var dismiss
    @State private var selections: [String: Set<String>] = [:]
    @State private var texts: [String: String] = [:]
    @State private var results: [String: String] = [:]
    @State private var submitting: String?
    @State private var aiBusy: String?
    @State private var aiMessage: String?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 14) {
                    if problems.isEmpty {
                        Text("当前没有待答题目")
                            .foregroundStyle(Theme.onSurfaceVariant)
                            .padding(.top, 40)
                    }
                    ForEach(problems) { problem in
                        card(problem)
                    }
                }
                .padding(16)
            }
            .background(Theme.background)
            .navigationTitle("待答题目")
            .navigationBarTitleDisplayMode(.inline)
            .alert("AI 辅助 · 仅供参考", isPresented: Binding(
                get: { aiMessage != nil },
                set: { if !$0 { aiMessage = nil } }
            )) {
                Button("知道了", role: .cancel) {}
            } message: {
                Text(aiMessage ?? "")
            }
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("关闭") { dismiss() }
                }
            }
        }
    }

    private func card(_ problem: Problem) -> some View {
        Card {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text(problem.typeLabel)
                        .font(.system(size: 12, weight: .semibold))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(Theme.primaryContainer)
                        .foregroundStyle(Theme.onPrimaryContainer)
                        .clipShape(Capsule())
                    Spacer()
                    countdown(problem)
                }

                if problem.body.isEmpty {
                    Text("题干见课件")
                        .font(.system(size: 15, weight: .medium))
                    if !problem.cover.isEmpty {
                        SlideImageView(url: problem.cover)
                            .frame(height: 170)
                            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }
                } else {
                    Text(problem.body)
                        .font(.system(size: 16, weight: .medium))
                        .fixedSize(horizontal: false, vertical: true)
                    if !problem.cover.isEmpty && problem.options.isEmpty {
                        SlideImageView(url: problem.cover)
                            .frame(height: 150)
                            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }
                }

                if problem.type >= 4 {
                    TextField("填写答案", text: bindingText(problem.id), axis: .vertical)
                        .textFieldStyle(.roundedBorder)
                        .lineLimit(2...4)
                } else {
                    ForEach(problem.options) { option in
                        optionRow(problem, option)
                    }
                }

                HStack {
                    Button(aiBusy == problem.id ? "AI 作答中…" : "AI辅助") {
                        askAi(problem)
                    }
                    .buttonStyle(TonalButtonStyle())
                    .disabled(aiBusy != nil || submitting != nil)

                    Button(submitting == problem.id ? "提交中…" : "提交") {
                        submit(problem)
                    }
                    .buttonStyle(FilledButtonStyle())
                    .disabled(submitting != nil)

                    if let result = results[problem.id] {
                        Text(result)
                            .font(.system(size: 13))
                            .foregroundStyle(result.contains("成功") ? .green : Theme.onSurfaceVariant)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func countdown(_ problem: Problem) -> some View {
        if closed.contains(problem.id) {
            Text("已收题 · 可补答")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Color.red)
        } else if let deadline = deadlines[problem.id] {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                let remain = Int(deadline.timeIntervalSince(context.date).rounded())
                Text(remain >= 0 ? "剩余 \(remain)s" : "已超时 · 可补答")
                    .font(.system(size: 12, weight: .medium, design: .monospaced))
                    .foregroundStyle(remain >= 0 ? Color.orange : Color.red)
            }
        } else {
            Text("等待发布")
                .font(.system(size: 12))
                .foregroundStyle(Theme.onSurfaceVariant)
        }
    }

    private func optionRow(_ problem: Problem, _ option: ProblemOption) -> some View {
        let selected = selections[problem.id]?.contains(option.label) ?? false
        return Button {
            var set = selections[problem.id] ?? []
            if problem.type == 2 {
                if set.contains(option.label) { set.remove(option.label) } else { set.insert(option.label) }
            } else {
                set = [option.label]
            }
            selections[problem.id] = set
        } label: {
            HStack(alignment: .top, spacing: 10) {
                Text(option.label)
                    .font(.system(size: 13, weight: .bold))
                    .frame(width: 26, height: 26)
                    .background(selected ? Theme.primary : Theme.primaryContainer.opacity(0.6))
                    .foregroundStyle(selected ? .white : Theme.onPrimaryContainer)
                    .clipShape(Circle())
                Text(option.text.isEmpty ? option.label : option.text)
                    .font(.system(size: 15))
                    .foregroundStyle(Theme.onSurface)
                    .multilineTextAlignment(.leading)
                Spacer(minLength: 0)
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(selected ? Theme.primaryContainer : Color.clear)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    private func bindingText(_ id: String) -> Binding<String> {
        Binding(
            get: { texts[id] ?? "" },
            set: { texts[id] = $0 }
        )
    }

    /// 用云端 AI 给出推荐答案并回填；结果仅供参考。
    private func askAi(_ problem: Problem) {
        guard CloudClient.shared.consentAgreed(account.uid),
              CloudClient.shared.registered(account.uid) else {
            results[problem.id] = "请先在设置开启云端共享"
            return
        }
        aiBusy = problem.id
        Task {
            do {
                // 题干是图片时把课件页一起发给 AI。
                var image = ""
                if problem.body.isEmpty, !problem.cover.isEmpty,
                   let picture = try? await SlideCache.shared.image(for: problem.cover),
                   let data = picture.jpegData(compressionQuality: 0.8) {
                    image = "data:image/jpeg;base64," + data.base64EncodedString()
                }
                let answer = try await CloudClient.shared.aiAnswer(
                    uid: account.uid,
                    question: problem.body,
                    options: problem.options.map { $0.text },
                    type: problem.typeLabel,
                    imageBase64: image,
                    lessonId: entry.lessonId)
                await MainActor.run {
                    aiBusy = nil
                    apply(answer, to: problem)
                }
            } catch {
                await MainActor.run {
                    aiBusy = nil
                    results[problem.id] = error.localizedDescription
                }
            }
        }
    }

    private func apply(_ answer: AiAnswer, to problem: Problem) {
        let choice = answer.choice.trimmingCharacters(in: .whitespaces).uppercased()
        if problem.type >= 4 {
            if !answer.text.isEmpty { texts[problem.id] = answer.text.trimmingCharacters(in: .whitespaces) }
        } else {
            var picked: Set<String> = []
            if !choice.isEmpty { picked.insert(choice) }
            if problem.type == 2 {
                for alt in answer.alternatives {
                    let label = alt.trimmingCharacters(in: .whitespaces).uppercased()
                    if !label.isEmpty { picked.insert(label) }
                }
            }
            selections[problem.id] = picked
        }
        aiMessage = answer.explain.isEmpty ? "AI 没有返回解析。" : answer.explain
    }

    private func submit(_ problem: Problem) {
        submitting = problem.id
        let labels = Array(selections[problem.id] ?? []).sorted()
        let text = texts[problem.id] ?? ""
        Task {
            do {
                let result = try await YktAPI.shared.answer(
                    entry: entry, account: account, problem: problem,
                    labels: labels, text: text)
                await MainActor.run {
                    submitting = nil
                    results[problem.id] = result.message
                }
            } catch {
                await MainActor.run {
                    submitting = nil
                    results[problem.id] = error.localizedDescription
                }
            }
        }
    }
}

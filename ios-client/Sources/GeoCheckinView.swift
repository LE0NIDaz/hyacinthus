import SwiftUI

/// Location check-in: fetch teacher state, verify eligibility, locate, range check, submit.
struct GeoCheckinView: View {
    @EnvironmentObject private var app: AppState
    @Environment(\.dismiss) private var dismiss

    let lesson: Lesson
    let entry: LessonEntry

    @State private var status = "准备中…"
    @State private var detail = ""
    @State private var running = false
    @State private var succeeded = false
    @State private var failed = false
    @State private var provider: LocationProvider?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Card {
                        VStack(alignment: .leading, spacing: 10) {
                            HStack(spacing: 8) {
                                if succeeded {
                                    Image(systemName: "checkmark.circle.fill")
                                        .foregroundStyle(.green)
                                } else if failed {
                                    Image(systemName: "exclamationmark.circle.fill")
                                        .foregroundStyle(.orange)
                                }
                                Text(status)
                                    .font(.system(size: 17, weight: .semibold))
                            }
                            Text(lesson.title)
                                .font(.system(size: 13))
                                .foregroundStyle(Theme.onSurfaceVariant)
                            if !detail.isEmpty {
                                Text(detail)
                                    .font(.system(size: 13))
                                    .foregroundStyle(Theme.onSurfaceVariant)
                            }
                            if running {
                                ProgressView()
                                    .padding(.top, 4)
                            }
                        }
                    }

                    HStack(spacing: 12) {
                        Button(running ? "签到中…" : "重新签到") {
                            Task { await start() }
                        }
                        .buttonStyle(FilledButtonStyle())
                        .disabled(running)

                        Button("关闭") { dismiss() }
                            .buttonStyle(TonalButtonStyle())
                    }
                }
                .padding(20)
            }
            .background(Theme.background)
            .navigationTitle("位置签到（实验性）")
            .navigationBarTitleDisplayMode(.inline)
            .task { await start() }
        }
    }

    @MainActor
    private func start() async {
        guard !running else { return }
        guard let account = app.active else {
            failed = true
            status = "请先在设置里扫码登录"
            return
        }
        running = true
        succeeded = false
        failed = false
        detail = ""
        defer { running = false }

        do {
            status = "正在获取签到状态…"
            let state = try await YktAPI.shared.geoState(entry: entry, account: account)
            guard state.active else {
                failed = true
                status = state.message
                return
            }

            status = "正在检查签到资格…"
            let eligibility = try await YktAPI.shared.geoEligibility(entry: entry, account: account)
            guard eligibility.code == 0 else {
                failed = true
                status = eligibility.message.isEmpty
                    ? "签到资格校验失败（\(eligibility.code)）" : eligibility.message
                return
            }

            status = "正在获取定位…"
            let locationProvider = provider ?? LocationProvider()
            provider = locationProvider
            let location = try await locationProvider.current()
            let lat = location.coordinate.latitude
            let lng = location.coordinate.longitude
            let accuracy = location.horizontalAccuracy
            let distance = Self.distance(lat, lng, state.centerLat, state.centerLng)
            detail = String(format: "当前位置 %.6f, %.6f（精度约 %.0f 米）\n距签到中心约 %.0f 米，允许范围 %d 米",
                            lat, lng, accuracy, distance, state.radius)

            status = "正在校验签到范围…"
            _ = try await YktAPI.shared.geoPreview(entry: entry, account: account, lat: lat, lng: lng)

            guard distance <= Double(state.radius) else {
                failed = true
                status = String(format: "未进入签到范围（距离 %.0f 米，范围 %d 米）", distance, state.radius)
                return
            }

            status = "正在提交签到…"
            let result = try await YktAPI.shared.geoSubmit(
                entry: entry, account: account, lat: lat, lng: lng, accuracy: accuracy, address: "")
            if result.code == 0 {
                succeeded = true
                status = "签到成功"
                detail = String(format: "位置 %.6f, %.6f\n距中心 %.0f 米", lat, lng, distance)
            } else {
                failed = true
                status = result.message.isEmpty ? "签到失败（HTTP \(result.status)）" : result.message
            }
        } catch {
            failed = true
            status = error.localizedDescription
        }
    }

    private static func distance(_ lat1: Double, _ lng1: Double,
                                 _ lat2: Double, _ lng2: Double) -> Double {
        let earth = 6_371_000.0
        let dLat = (lat2 - lat1) * .pi / 180
        let dLng = (lng2 - lng1) * .pi / 180
        let a = sin(dLat / 2) * sin(dLat / 2)
            + cos(lat1 * .pi / 180) * cos(lat2 * .pi / 180) * sin(dLng / 2) * sin(dLng / 2)
        return earth * 2 * atan2(sqrt(a), sqrt(1 - a))
    }
}

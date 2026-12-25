import SwiftUI

// MARK: - 室內測功儀手錶畫面（watchOS 10+）

@MainActor
struct ErgWatchView: View {
    @ObservedObject var manager: ErgWatchSessionManager
    @State private var showStopConfirmation = false

    var body: some View {
        NavigationStack {
            Group {
                if manager.state == .idle {
                    standbyView
                } else {
                    activeView
                }
            }
            .onAppear {
                manager.activate()
            }
            .confirmationDialog("結束本次訓練？",
                                isPresented: $showStopConfirmation,
                                titleVisibility: .visible) {
                Button("結束", role: .destructive) {
                    manager.stopSession()
                }
                Button("取消", role: .cancel) {}
            }
        }
    }

    // MARK: Standby View（待機：開始 / 連線狀態 / 靈敏度 / 左右手 / 戴法提示）

    private var standbyView: some View {
        List {
            Section {
                HStack(spacing: 6) {
                    Image(systemName: manager.isPhoneReachable ? "checkmark.circle.fill" : "iphone")
                        .foregroundStyle(manager.isPhoneReachable ? Color.green : Color.secondary)
                    Text(manager.isPhoneReachable ? "已連線手機" : "獨立模式（手機未連線）")
                        .font(.caption)
                        .foregroundStyle(manager.isPhoneReachable ? Color.green : Color.secondary)
                }

                Button {
                    manager.startStandalone()
                } label: {
                    Label("開始划槳", systemImage: "play.fill")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                }
                .tint(.orange)
            }

            if let warning = manager.motionWarning ?? manager.healthKitWarning {
                Section {
                    Label(warning, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption2)
                        .foregroundStyle(.yellow)
                }
            }

            Section("感測設定") {
                Picker("靈敏度", selection: $manager.sensitivity) {
                    ForEach(ErgSensitivity.allCases) { level in
                        Text(level.displayName).tag(level)
                    }
                }
                Picker("配戴手別", selection: $manager.wrist) {
                    ForEach(ErgWristSide.allCases) { side in
                        Text(side.displayName).tag(side)
                    }
                }
                Picker("槳側", selection: $manager.paddleSide) {
                    ForEach(ErgPaddleSide.allCases) { side in
                        Text(side.displayName).tag(side)
                    }
                }
                Text(manager.calibration.displayText)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            Section {
                Text("請戴緊手錶並讓錶面朝外，並確認槳側設定與實際划槳側一致。若漏計調高靈敏度、誤計調低。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .navigationTitle("室內測功儀")
    }

    // MARK: Active / Paused View（進行中：大字 SPM / 槳數 / 心率 / 時間 / 暫停繼續 / 結束）

    private var activeView: some View {
        ScrollView {
            VStack(spacing: 8) {
                // 頂部狀態與時間
                HStack {
                    HStack(spacing: 4) {
                        Circle()
                            .fill(manager.isPhoneReachable ? Color.green : Color.gray)
                            .frame(width: 7, height: 7)
                        Text(manager.state == .running ? "進行中" : "已暫停")
                            .font(.caption2.bold())
                            .foregroundStyle(manager.state == .running ? Color.green : Color.yellow)
                    }
                    Spacer()
                    Text(formatElapsed(manager.elapsedSec))
                        .font(.system(.caption, design: .rounded).bold().monospacedDigit())
                        .foregroundStyle(.white)
                }

                // 主數字：即時槳頻 SPM
                VStack(spacing: 0) {
                    Text(formattedSPM)
                        .font(.system(size: 46, weight: .bold, design: .rounded).monospacedDigit())
                        .foregroundStyle(.orange)
                        .minimumScaleFactor(0.7)
                        .lineLimit(1)
                    Text("SPM")
                        .font(.caption2.bold())
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 2)

                // 次指標：槳數 & 心率
                HStack(spacing: 8) {
                    VStack(spacing: 2) {
                        Text("\(manager.strokeCount)")
                            .font(.system(.title3, design: .rounded).bold().monospacedDigit())
                            .foregroundStyle(.white)
                        Text("槳數")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity)

                    VStack(spacing: 2) {
                        HStack(spacing: 3) {
                            Image(systemName: "heart.fill")
                                .font(.caption2)
                                .foregroundStyle(.red)
                            Text(manager.heartRateBpm.map(String.init) ?? "--")
                                .font(.system(.title3, design: .rounded).bold().monospacedDigit())
                                .foregroundStyle(.white)
                        }
                        Text("心率")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity)
                }

                // 控制鈕：暫停/繼續 & 結束
                HStack(spacing: 8) {
                    Button {
                        if manager.state == .running {
                            manager.pauseSession()
                        } else {
                            manager.resumeSession()
                        }
                    } label: {
                        Image(systemName: manager.state == .running ? "pause.fill" : "play.fill")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(manager.state == .running ? .yellow : .green)
                    .accessibilityLabel(manager.state == .running ? "暫停" : "繼續")

                    Button {
                        showStopConfirmation = true
                    } label: {
                        Image(systemName: "stop.fill")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                    .accessibilityLabel("結束")
                }
                .padding(.top, 4)

                if let warning = manager.motionWarning ?? manager.healthKitWarning {
                    Text(warning)
                        .font(.caption2)
                        .foregroundStyle(.yellow)
                        .multilineTextAlignment(.center)
                }
            }
            .padding(.horizontal, 6)
        }
        .navigationBarBackButtonHidden(true)
    }

    // MARK: Formatting

    private var formattedSPM: String {
        guard let spm = manager.currentSPM, spm.isFinite else { return "--" }
        return "\(Int(spm.rounded()))"
    }

    private func formatElapsed(_ sec: Double) -> String {
        let total = max(0, Int(sec.isFinite ? sec : 0))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let seconds = total % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, seconds)
        }
        return String(format: "%02d:%02d", minutes, seconds)
    }
}

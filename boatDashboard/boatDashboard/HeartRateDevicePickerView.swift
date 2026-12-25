import SwiftUI

// MARK: - Device Picker Sheet

struct HeartRateDevicePickerView: View {
    @ObservedObject var hrManager: BluetoothHeartRateManager
    @Environment(\.dismiss) private var dismiss
    /// 共用於三模式：accent 取呈現端注入的環境模式色（未注入時為龍舟色）
    @Environment(\.dsAccent) private var accent

    var body: some View {
        NavigationStack {
            ZStack {
                DSColor.background.ignoresSafeArea()

                VStack(spacing: 0) {

                    // ── Garmin pairing instructions ─────────────────────────
                    VStack(alignment: .leading, spacing: DSSpacing.xs) {
                        Label("如何開啟 Garmin 心率廣播", systemImage: "info.circle")
                            .font(DSFont.label)
                            .foregroundStyle(accent.color)
                        Text("手錶 → 活動選單 → 廣播心率\n或長按上鍵 → 感應器與配件 → 廣播心率")
                            .font(DSFont.caption)
                            .foregroundStyle(DSColor.secondaryText)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .bonkCard()
                    .padding(DSSpacing.md)

                    DSDivider()

                    // ── Currently connected ──────────────────────────────────
                    if hrManager.connectionState.isConnected {
                        ConnectedBanner(state: hrManager.connectionState, bpm: hrManager.heartRate) {
                            hrManager.disconnect()
                        }
                        .padding(DSSpacing.md)
                    }

                    // ── Scan controls ────────────────────────────────────────
                    HStack {
                        Text(scanStatusText)
                            .font(DSFont.caption)
                            .foregroundStyle(DSColor.secondaryText)
                        Spacer()
                        if case .scanning = hrManager.connectionState {
                            ProgressView().tint(accent.color)
                                .padding(.trailing, DSSpacing.xxs)
                            scanActionButton("停止") { hrManager.stopScanning() }
                        } else if !hrManager.connectionState.isConnected {
                            scanActionButton("掃描裝置") { hrManager.startScanning() }
                        }
                    }
                    .padding(.horizontal, DSSpacing.md)
                    .padding(.vertical, DSSpacing.xxs)

                    // ── Device list ──────────────────────────────────────────
                    if hrManager.discoveredDevices.isEmpty {
                        Spacer()
                        VStack(spacing: DSSpacing.sm) {
                            Image(systemName: "heart.circle")
                                .font(.largeTitle)
                                .foregroundStyle(DSColor.tertiaryText)
                                .accessibilityHidden(true)
                            Text("尚未發現裝置")
                                .font(DSFont.bodySmall)
                                .foregroundStyle(DSColor.secondaryText)
                            Text("請確認 Garmin 手錶已開啟心率廣播")
                                .font(DSFont.caption)
                                .foregroundStyle(DSColor.tertiaryText)
                                .multilineTextAlignment(.center)
                        }
                        .padding(.horizontal, DSSpacing.md)
                        Spacer()
                    } else {
                        List(hrManager.discoveredDevices) { device in
                            DeviceRow(device: device, accent: accent) {
                                hrManager.connect(device)
                                dismiss()
                            }
                            .listRowBackground(DSColor.surface)
                            .listRowSeparatorTint(DSColor.hairline)
                        }
                        .listStyle(.plain)
                        .scrollContentBackground(.hidden)
                    }
                }
            }
            .navigationTitle("連接心率裝置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }
                        .foregroundStyle(accent.color)
                }
            }
        }
        .onAppear {
            if !hrManager.connectionState.isConnected {
                hrManager.startScanning()
            }
        }
        .onDisappear { hrManager.stopScanning() }
    }

    /// 掃描列文字按鈕（模式色、44pt 觸控高度）
    private func scanActionButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(DSFont.label).foregroundStyle(accent.color)
                .frame(minWidth: DSSize.minTouchTarget, minHeight: DSSize.minTouchTarget)
                .contentShape(Rectangle())
        }
    }

    private var scanStatusText: String {
        switch hrManager.connectionState {
        case .scanning:    return "掃描附近心率裝置中…"
        case .connecting:  return "連線中…"
        case .bluetoothOff: return "請開啟藍牙"
        default:           return "附近裝置（\(hrManager.discoveredDevices.count) 個）"
        }
    }
}

// MARK: - Connected Banner

private struct ConnectedBanner: View {
    let state: HRConnectionState
    let bpm: Int
    let onDisconnect: () -> Void

    var body: some View {
        HStack(spacing: DSSpacing.sm) {
            // 心率圖示固定紅色語意（danger，與心率圖表一致）
            Image(systemName: "heart.fill")
                .foregroundStyle(DSColor.danger)
                .font(.title3)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: DSSpacing.xxs / 2) {
                Text(state.label)
                    .font(DSFont.headline)
                    .foregroundStyle(DSColor.onSurface)
                Text(bpm > 0 ? "\(bpm) bpm" : "等待數據…")
                    .font(DSFont.caption.monospacedDigit())
                    .foregroundStyle(DSColor.secondaryText)
            }

            Spacer()

            Button(action: onDisconnect) {
                Text("斷開")
            }
            .buttonStyle(SecondaryPillButtonStyle(tint: DSColor.danger,
                                                  fullWidth: false,
                                                  height: DSSize.pillButtonHeightCompact))
        }
        .bonkCard(level: .elevated)
        .overlay(RoundedRectangle(cornerRadius: DSRadius.md, style: .continuous)
            .strokeBorder(DSColor.success, lineWidth: 1))
    }
}

// MARK: - Device Row

private struct DeviceRow: View {
    let device: DiscoveredHRDevice
    let accent: DSAccent
    let onConnect: () -> Void

    var body: some View {
        HStack(spacing: DSSpacing.sm) {
            Image(systemName: "heart.circle.fill")
                .font(.title2)
                .foregroundStyle(DSColor.danger)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: DSSpacing.xxs / 2) {
                Text(device.name)
                    .font(DSFont.headline)
                    .foregroundStyle(DSColor.onSurface)
                Text("訊號強度 \(device.rssi) dBm")
                    .font(DSFont.caption)
                    .foregroundStyle(DSColor.secondaryText)
            }

            Spacer()

            Button(action: onConnect) {
                Text("連接")
            }
            .buttonStyle(PrimaryPillButtonStyle(tint: accent.color,
                                                onTint: accent.onColor,
                                                fullWidth: false,
                                                height: DSSize.pillButtonHeightCompact))
        }
        .padding(.vertical, DSSpacing.xxs)
    }
}

import SwiftUI

// MARK: - Sweet Spot Card

/// 首頁與紀錄頁共用的「輸出甜蜜點」摘要卡片。
/// - 僅在跑步與公路車模式顯示；龍舟模式不顯示。
/// - 補算與推估僅在 `.task(id:)` 觸發並以 `lastLoadedKey` 防重複，絕不在 `body` 裡直接計算或存取資料庫。
struct SweetSpotCardView: View {
    @EnvironmentObject var dataStore: DataStore

    let mode: SportMode
    /// 用於偵測活動列表變更（新增 / 刪除紀錄後重新整理推估）
    var activityCount: Int = 0
    var latestActivityID: UUID? = nil
    /// 測試 / Preview 用：若提供則直接使用，不觸發 DataStore 查詢
    var precomputedResult: SweetSpotEstimateResult? = nil

    @State private var loadedResult: SweetSpotEstimateResult? = nil
    @State private var lastLoadedKey: String? = nil
    @State private var showGuide = false

    private var loadKey: String {
        "\(mode.rawValue)|\(activityCount)|\(latestActivityID?.uuidString ?? "none")|\(dataStore.modelContext != nil)"
    }

    private var activeResult: SweetSpotEstimateResult? {
        precomputedResult ?? loadedResult
    }

    var body: some View {
        if mode == .running || mode == .roadCycling {
            cardContent
                .task(id: loadKey) {
                    guard precomputedResult == nil else { return }
                    guard lastLoadedKey != loadKey else { return }
                    if let result = dataStore.sweetSpotEstimateResult(for: mode) {
                        loadedResult = result
                        lastLoadedKey = loadKey
                    } else {
                        loadedResult = nil
                    }
                }
                .sheet(isPresented: $showGuide) {
                    SweetSpotGuideSheet(mode: mode)
                }
        }
    }

    private var cardContent: some View {
        VStack(alignment: .leading, spacing: DSSpacing.sm) {
            HStack {
                Label("輸出甜蜜點", systemImage: "gauge.with.dots.needle.67percent")
                    .font(DSFont.label)
                    .foregroundStyle(mode.accentColor)
                Spacer()
                Button {
                    showGuide = true
                } label: {
                    Image(systemName: "questionmark.circle")
                        .font(DSFont.bodySmall)
                        .foregroundStyle(DSColor.secondaryText)
                        .frame(minWidth: DSSize.minTouchTarget, minHeight: DSSize.minTouchTarget)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("甜蜜點說明")
            }

            DSDivider()

            switch activeResult {
            case .available(let estimate):
                availableContent(estimate)
            case .insufficient(let needed, _):
                insufficientContent(neededCount: needed)
            case nil:
                Text("整理歷史紀錄中…")
                    .font(DSFont.caption)
                    .foregroundStyle(DSColor.secondaryText)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .bonkCard()
    }

    /// 卡片內分區（elevated 層 + 小圓角）
    private func innerSection<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        content()
            .frame(maxWidth: .infinity, alignment: .leading)
            .bonkCard(padding: DSSpacing.sm, radius: DSRadius.sm, level: .elevated)
    }

    @ViewBuilder
    private func availableContent(_ estimate: SweetSpotEstimate) -> some View {
        let cap60 = estimate.cap(forDurationMin: 60)

        if mode == .running {
            let cap105 = estimate.cap(forDurationMin: 105)
            HStack(spacing: DSSpacing.sm) {
                capTile(title: "60 分鐘上限",
                        value: "約 \(SweetSpotCopy.roundedInt(cap60.bpm))",
                        unit: "bpm",
                        rangeText: "區間 \(SweetSpotCopy.roundedInt(cap60.lower))–\(SweetSpotCopy.roundedInt(cap60.upper))",
                        accent: mode.accentColor)
                capTile(title: "105 分鐘上限",
                        value: "約 \(SweetSpotCopy.roundedInt(cap105.bpm))",
                        unit: "bpm",
                        rangeText: "區間 \(SweetSpotCopy.roundedInt(cap105.lower))–\(SweetSpotCopy.roundedInt(cap105.upper))",
                        accent: DSColor.onSurface)
            }
        } else {
            capTile(title: "60 分鐘心率上限",
                    value: "約 \(SweetSpotCopy.roundedInt(cap60.bpm))",
                    unit: "bpm",
                    rangeText: "區間 \(SweetSpotCopy.roundedInt(cap60.lower))–\(SweetSpotCopy.roundedInt(cap60.upper))",
                    accent: mode.accentColor)

            if let power = estimate.powerCurve {
                let p60 = power.cap(forDurationMin: 60)
                innerSection {
                    VStack(alignment: .leading, spacing: DSSpacing.xxs) {
                        // 標題較長，獨立成可換行文字（不放進 MetricTile 單行標籤以免截斷）
                        Text(SweetSpotCopy.powerCurveTitle)
                            .font(DSFont.caption)
                            .foregroundStyle(DSColor.secondaryText)
                            .fixedSize(horizontal: false, vertical: true)
                        HStack(alignment: .lastTextBaseline, spacing: DSSpacing.xxs) {
                            Text("約 \(SweetSpotCopy.roundedInt(p60.watts))")
                                .font(DSFont.displayScaled)
                                .foregroundStyle(mode.accentColor)
                                .lineLimit(1)
                                .minimumScaleFactor(0.6)
                            Text("W")
                                .font(DSFont.unit)
                                .foregroundStyle(DSColor.secondaryText)
                            Spacer()
                            Text("區間 \(SweetSpotCopy.roundedInt(p60.lower))–\(SweetSpotCopy.roundedInt(p60.upper)) W")
                                .font(DSFont.caption.monospacedDigit())
                                .foregroundStyle(DSColor.secondaryText)
                                .lineLimit(1)
                                .minimumScaleFactor(0.7)
                        }
                        if let pTrend = power.trend {
                            trendRow(title: "功率趨勢",
                                     trend: pTrend,
                                     description: SweetSpotCopy.powerTrendDescription(pTrend))
                        }
                    }
                }
            }
        }

        // 樣本數與信心度
        VStack(alignment: .leading, spacing: DSSpacing.xxs) {
            HStack(spacing: DSSpacing.xs) {
                Text("依據 \(estimate.sampleCount) 場有效紀錄")
                    .font(DSFont.caption)
                    .foregroundStyle(DSColor.secondaryText)
                Spacer()
                confidenceBadge(estimate.confidence)
            }
            Text(SweetSpotCopy.confidenceSummary(estimate.confidence))
                .font(DSFont.caption)
                .foregroundStyle(DSColor.secondaryText)
        }

        // 心率趨勢（有才顯示趨勢方向；不足時白話標註資料不足，不顯示假趨勢）
        if let hrTrend = estimate.trend {
            trendRow(title: "心率上限趨勢",
                     trend: hrTrend,
                     description: SweetSpotCopy.hrTrendDescription(hrTrend))
        } else {
            HStack(spacing: DSSpacing.xs) {
                Image(systemName: "chart.line.uptrend.xyaxis")
                    .font(DSFont.caption)
                    .foregroundStyle(DSColor.secondaryText)
                Text("趨勢：\(SweetSpotCopy.hrTrendDescription(nil))")
                    .font(DSFont.caption)
                    .foregroundStyle(DSColor.secondaryText)
            }
        }
    }

    private func capTile(title: String, value: String, unit: String,
                         rangeText: String, accent: Color) -> some View {
        innerSection {
            MetricTile(label: title, value: value, unit: unit,
                       accent: accent, caption: rangeText,
                       size: .compact, showsBackground: false)
        }
    }

    private func confidenceBadge(_ confidence: SweetSpotConfidence) -> some View {
        let color: Color = {
            switch confidence {
            case .low:    return DSColor.warning
            case .medium: return DSColor.info
            case .high:   return DSColor.success
            }
        }()
        return DSTag(text: "信心度：\(SweetSpotCopy.confidenceLabel(confidence))", tint: color)
    }

    private func trendRow(title: String, trend: SweetSpotTrend, description: String) -> some View {
        let (icon, color): (String, Color) = {
            switch trend.direction {
            case .up:   return ("arrow.up.right", DSColor.success)
            case .down: return ("arrow.down.right", DSColor.warning)
            case .flat: return ("arrow.right", DSColor.secondaryText)
            }
        }()
        return HStack(spacing: DSSpacing.xs) {
            Image(systemName: icon)
                .font(DSFont.label)
                .foregroundStyle(color)
            Text("\(title)：\(description)")
                .font(DSFont.caption)
                .foregroundStyle(trend.direction == .flat ? DSColor.secondaryText : DSColor.onSurface)
        }
    }

    private func insufficientContent(neededCount: Int) -> some View {
        VStack(alignment: .leading, spacing: DSSpacing.xs) {
            Text(SweetSpotCopy.insufficientMessage(mode: mode, neededCount: neededCount))
                .font(DSFont.headline)
                .foregroundStyle(DSColor.onSurface)
            Text("完成足夠場次後，會依你的前後半心率穩定度推估不同時長的合理心率上限。間歇課表、沒心率或資料缺太多場次不算。點右上角「?」看完整說明。")
                .font(DSFont.caption)
                .foregroundStyle(DSColor.secondaryText)
        }
    }
}

// MARK: - Guide Sheet

/// 輸出甜蜜點 App 內白話說明頁（點卡片右上角「?」開啟）。
struct SweetSpotGuideSheet: View {
    let mode: SportMode
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: DSSpacing.md) {
                    guideSection(
                        icon: "heart.circle.fill",
                        color: mode.accentColor,
                        title: "1. 什麼是輸出甜蜜點？",
                        body: "就是「能穩穩撐完整場、不會後半爆掉」的心率上限。運動時間越長，身體能穩定維持的心率上限就會越低。舉例來說：撐 60 分鐘上限約 168 bpm，拉長到半馬 105 分鐘上限約 162 bpm（以上數字僅為範例量級，實際依個人體能而異）。"
                    )

                    guideSection(
                        icon: "chart.xyaxis.line",
                        color: mode.accentColor,
                        title: "2. 怎麼推估出來的？",
                        body: "每場移動時間 20 分鐘以上的紀錄，會先排除前 10 分鐘熱身，把剩下的時間切成前半與後半比較：在同樣配速（或公路車同樣功率）下，後半心率漲了多少？漲幅很小表示還在甜蜜點內、還有餘裕；漲幅太大表示對這個時長來說太硬了。累積多場不同長度的紀錄後，就能畫出專屬於你的「時長 → 心率上限」曲線。"
                    )

                    guideSection(
                        icon: "calendar.badge.checkmark",
                        color: mode.accentColor,
                        title: "3. 需要累積幾場？",
                        body: "至少累積 3 場（每場 20 分鐘以上）就會開始顯示初步推估；6 場以上會比較穩定；12 場以上、而且有短有長、近期也有訓練紀錄時，參考度最高。間歇課表、沒心率或資料缺太多場次不算。"
                    )

                    guideSection(
                        icon: "slider.horizontal.3",
                        color: mode.accentColor,
                        title: "4. 信心度與區間怎麼看？",
                        body: "卡片會標示「信心度（低／中／高）」以及可能的上下區間。區間越寬代表資料還不夠多、不確定性較大；開賽或長距離配速時，照區間下緣抓會更保險。"
                    )

                    guideSection(
                        icon: "sun.max.fill",
                        color: DSColor.warning,   // 風險因子提示：功能色 warning
                        title: "5. 天氣、睡眠與補水的影響",
                        body: "高溫、潮濕、沒睡好、累積疲勞或補水不足，都會讓心率提早往上飄，當天真正撐得住的上限會比歷史推估低。推估只是參考，請永遠以當下體感優先。"
                    )

                    guideSection(
                        icon: "speaker.wave.2.fill",
                        color: mode.accentColor,
                        title: "6. 賽中提醒代表什麼？該怎麼做？",
                        body: "開跑或騎乘 10 分鐘後，當最近 1 分鐘平均心率持續高於「對應剩餘時長」的上限時，語音會提醒你稍微降一點配速（或公路車降一點功率），並順便補水讓心率回落。有賽事計畫時，最後 10 分鐘不提醒，讓你衝刺（若超過原定完賽時間則會恢復提醒）；若同時觸發高心率警報、超功率警戒，或剛播過心率漂移提醒，也不會重複打擾。"
                    )

                    guideSection(
                        icon: "bolt.fill",
                        color: mode.accentColor,
                        title: "7. 公路車功率版說明",
                        body: "公路車模式會用功率與心率的效率比計算（需要連接功率計）。累積滿 6 場有功率計的有效紀錄後，會額外顯示「推估 60 分鐘可持續功率」——量級近似 FTP，但由日常騎乘推估而來，並非實測 FTP。"
                    )
                }
                .padding(DSSpacing.md)
            }
            .background(DSColor.background.ignoresSafeArea())
            .navigationTitle("輸出甜蜜點說明")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                        .foregroundStyle(mode.accentColor)
                }
            }
        }
        .dsAccent(mode)
    }

    private func guideSection(icon: String, color: Color, title: String, body: String) -> some View {
        VStack(alignment: .leading, spacing: DSSpacing.xs) {
            Label {
                Text(title).foregroundStyle(DSColor.onSurface)
            } icon: {
                Image(systemName: icon).foregroundStyle(color)
            }
            .font(DSFont.headline)
            Text(body)
                .font(DSFont.bodySmall)
                .foregroundStyle(DSColor.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .bonkCard()
    }
}

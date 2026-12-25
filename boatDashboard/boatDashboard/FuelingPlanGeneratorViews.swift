import SwiftUI

// MARK: - Fueling Plan Generator

/// 補給計畫產生器：輸入賽事 / 目標時間 / 體重 / 氣溫 / 水站，即時預覽並存成一般補給計畫。
/// 輸入於變更時寫入 `FuelingGeneratorPreferences`（獨立 key），下次開啟沿用。
struct FuelingPlanGeneratorView: View {
    @EnvironmentObject var fuelingStore: FuelingPlanStore
    @Environment(\.dismiss) private var dismiss
    /// 呈現端注入的模式色（sheet 繼承環境）
    @Environment(\.dsAccent) private var accent

    @State private var prefs: FuelingGeneratorPreferences
    /// 自訂距離輸入文字；每次變更即時解析寫回 `prefs.customDistanceKm`。
    /// 只由使用者輸入改動（prefs 變更不回寫文字），避免覆寫輸入中的「21.」等中間狀態。
    @State private var customDistanceText: String
    @State private var showAdvanced = false

    init() {
        var loaded = FuelingGeneratorPreferences.load()
        let text = Self.distanceText(loaded.customDistanceKm)
        // 讓 prefs 與顯示文字一致（例如舊偏好存了非法值 → 文字為空、距離 0）
        loaded.customDistanceKm = Self.parseDistance(text)
        _prefs = State(initialValue: loaded)
        _customDistanceText = State(initialValue: text)
    }

    /// 公里數 → 輸入框文字；非有限或 ≤ 0 視為未填
    private static func distanceText(_ km: Double) -> String {
        guard km.isFinite, km > 0 else { return "" }
        return String(format: "%g", km)
    }

    /// 輸入框文字 → 公里數；空字串 / 非法 / 超出範圍回 0，讓 validate() 即時顯示距離錯誤
    private static func parseDistance(_ text: String) -> Double {
        KmInput.parse(text) ?? 0
    }

    /// 可沿用水站的既有計畫（排除無站點或只有非水站補給點的計畫）
    private var reusablePlans: [ReusableStationPlan] {
        fuelingStore.plans.compactMap { (plan: FuelingPlan) -> ReusableStationPlan? in
            let kms = FuelingPlanGenerator.reusableAidStationKms(from: plan)
            return kms.isEmpty ? nil : ReusableStationPlan(plan: plan, kms: kms)
        }
    }

    private struct ReusableStationPlan: Identifiable {
        let plan: FuelingPlan
        let kms: [Double]
        var id: UUID { plan.id }
    }

    var body: some View {
        let built = prefs.makeInput()
        let generation = FuelingPlanGenerator.generate(built.input)

        NavigationStack {
            Form {
                raceSection(input: built.input)
                bodySection
                supplySection
                stationSection(parse: built.stationParse)

                switch generation {
                case .failure(let failure):
                    Section {
                        ForEach(Array(failure.errors.enumerated()), id: \.offset) { _, error in
                            Label(error.message, systemImage: "xmark.octagon.fill")
                                .font(DSFont.caption)
                                .foregroundStyle(DSColor.danger)
                        }
                    } header: {
                        Text("請修正輸入")
                    }
                    .listRowBackground(DSColor.surface)
                case .success(let result):
                    FuelingGeneratorResultSections(result: result)
                    saveSection(result: result, parse: built.stationParse)
                }

                Section {
                    NavigationLink {
                        FuelingGeneratorExplanationView()
                    } label: {
                        Label("計算依據與注意事項", systemImage: "info.circle")
                    }
                } footer: {
                    Text("本工具為一般性估算，不是醫療建議。")
                }
                .listRowBackground(DSColor.surface)
            }
            .scrollContentBackground(.hidden)
            .background(DSColor.background.ignoresSafeArea())
            .navigationTitle("補給計畫產生器")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("關閉") { dismiss() }
                }
            }
            .onChange(of: prefs) { _, newValue in
                newValue.save()
            }
        }
        .tint(accent.color)
    }

    // MARK: Race

    @ViewBuilder
    private func raceSection(input: FuelingGeneratorInput) -> some View {
        Section {
            Picker("賽事類型", selection: $prefs.raceKind) {
                ForEach(FuelingRaceKind.allCases) { kind in
                    Text(kind.displayName).tag(kind)
                }
            }
            .pickerStyle(.segmented)

            if prefs.raceKind == .custom {
                HStack {
                    Text("賽事距離")
                    Spacer()
                    TextField("公里", text: $customDistanceText)
                        .keyboardType(.decimalPad)
                        .multilineTextAlignment(.trailing)
                        .frame(width: 100)
                        .onChange(of: customDistanceText) { _, newText in
                            let km = Self.parseDistance(newText)
                            if km != prefs.customDistanceKm {
                                prefs.customDistanceKm = km
                            }
                        }
                    Text("km").foregroundStyle(DSColor.secondaryText)
                }
            }

            Stepper(value: hoursBinding, in: 0...24) {
                HStack {
                    Text("目標時間・時")
                    Spacer()
                    Text("\(prefs.targetSeconds / 3600) 小時")
                        .foregroundStyle(accent.color).monospacedDigit()
                }
            }
            Stepper(value: minutesBinding, in: 0...59) {
                HStack {
                    Text("目標時間・分")
                    Spacer()
                    Text("\((prefs.targetSeconds % 3600) / 60) 分")
                        .foregroundStyle(accent.color).monospacedDigit()
                }
            }
        } header: {
            Text("賽事與目標")
        } footer: {
            let d = input.raceDistanceMeters
            if d.isFinite, d > 0, prefs.targetSeconds > 0 {
                Text("距離 \(RunFormat.kmLabel(d)) km・目標 \(FuelingPlanGenerator.hoursMinutes(Double(prefs.targetSeconds)))・平均配速 \(FuelingPlanGenerator.paceLabel(FuelingPlanGenerator.paceSecPerKm(input)))/km")
            }
        }
        .listRowBackground(DSColor.surface)
    }

    private var hoursBinding: Binding<Int> {
        Binding(
            get: { prefs.targetSeconds / 3600 },
            set: { prefs.targetSeconds = $0 * 3600 + ((prefs.targetSeconds % 3600) / 60) * 60 }
        )
    }

    private var minutesBinding: Binding<Int> {
        Binding(
            get: { (prefs.targetSeconds % 3600) / 60 },
            set: { prefs.targetSeconds = (prefs.targetSeconds / 3600) * 3600 + $0 * 60 }
        )
    }

    // MARK: Body & Environment

    private var bodySection: some View {
        Section {
            Stepper(value: $prefs.bodyWeightKg, in: 20...250, step: 1) {
                HStack {
                    Text("體重")
                    Spacer()
                    Text(String(format: "%.0f kg", prefs.bodyWeightKg))
                        .foregroundStyle(accent.color).monospacedDigit()
                }
            }
            Toggle("填入比賽時段氣溫", isOn: $prefs.temperatureEnabled)
            if prefs.temperatureEnabled {
                Stepper(value: $prefs.temperatureC, in: -10...45, step: 1) {
                    HStack {
                        Text("氣溫")
                        Spacer()
                        Text(String(format: "%.0f°C", prefs.temperatureC))
                            .foregroundStyle(accent.color).monospacedDigit()
                    }
                }
            }
        } header: {
            Text("身體與環境")
        } footer: {
            if !prefs.temperatureEnabled {
                Text("未填氣溫時以 22°C 估算鈉與飲水量。")
            }
        }
        .listRowBackground(DSColor.surface)
    }

    // MARK: Supplies

    private var supplySection: some View {
        Section {
            Stepper(value: $prefs.gelCarbGrams, in: 10...60, step: 1) {
                HStack {
                    Text("每支膠碳水")
                    Spacer()
                    Text(String(format: "%.0f g", prefs.gelCarbGrams))
                        .foregroundStyle(accent.color).monospacedDigit()
                }
            }
            DisclosureGroup("進階", isExpanded: $showAdvanced) {
                Stepper(value: $prefs.saltSodiumMg, in: 50...1000, step: 10) {
                    HStack {
                        Text("每顆鹽錠鈉")
                        Spacer()
                        Text(String(format: "%.0f mg", prefs.saltSodiumMg))
                            .foregroundStyle(accent.color).monospacedDigit()
                    }
                }
            }
        } header: {
            Text("補給品")
        } footer: {
            Text("碳水與鈉含量請看包裝營養標示（鈉不是「鹽」的重量）。")
        }
        .listRowBackground(DSColor.surface)
    }

    // MARK: Aid Stations

    @ViewBuilder
    private func stationSection(parse: AidStationTextParser.Output) -> some View {
        Section {
            TextField("例：5, 10, 15, 17.5", text: $prefs.aidStationText, axis: .vertical)
                .lineLimit(2...6)
                .keyboardType(.numbersAndPunctuation)
                .autocorrectionDisabled()

            let reusable = reusablePlans
            Menu {
                ForEach(reusable) { item in
                    Button("\(item.plan.name)（\(item.kms.count) 站）") {
                        prefs.aidStationText = AidStationTextParser.format(kms: item.kms)
                    }
                }
            } label: {
                Label("沿用既有計畫水站", systemImage: "square.and.arrow.down")
            }
            .disabled(reusable.isEmpty)

            if !parse.kms.isEmpty {
                Text("辨識 \(parse.kms.count) 站：\(AidStationTextParser.format(kms: parse.kms)) km")
                    .font(DSFont.caption).foregroundStyle(DSColor.secondaryText)
            }
            if parse.duplicatesRemoved > 0 {
                Text("已合併 \(parse.duplicatesRemoved) 個 100 m 內重複的里程")
                    .font(DSFont.caption).foregroundStyle(DSColor.warning)
            }
            if !parse.invalidTokens.isEmpty {
                Text("無法辨識：\(parse.invalidTokens.joined(separator: "、"))（請修正後才能儲存）")
                    .font(DSFont.caption).foregroundStyle(DSColor.danger)
            }
        } header: {
            Text("水站里程（公里）")
        } footer: {
            Text("可直接貼上大會公告，用逗號、頓號、空白或換行分隔，可帶 km。里程以大會最新公告為準；留空則全部以自備補給點提醒。")
        }
        .listRowBackground(DSColor.surface)
    }

    // MARK: Save

    private func saveSection(result: FuelingGeneratorResult, parse: AidStationTextParser.Output) -> some View {
        let hasStations = !result.plan.stations.isEmpty
        let canSave = hasStations && parse.invalidTokens.isEmpty
        return Section {
            Button {
                fuelingStore.save(result.plan)
                dismiss()
            } label: {
                Label("儲存為補給計畫", systemImage: "square.and.arrow.down.fill")
            }
            .buttonStyle(PrimaryPillButtonStyle(tint: accent.color, onTint: accent.onColor))
            .disabled(!canSave)
            .listRowInsets(EdgeInsets(top: DSSpacing.xs, leading: DSSpacing.md,
                                      bottom: DSSpacing.xs, trailing: DSSpacing.md))
        } footer: {
            if !hasStations {
                Text("此計畫沒有任何站點（未滿 1 小時且未填水站），不需建立補給計畫，依建議量喝水即可。")
            } else if !parse.invalidTokens.isEmpty {
                Text("水站里程有無法辨識的文字（\(parse.invalidTokens.joined(separator: "、"))），請先修正或刪除後才能儲存。")
            } else {
                Text("儲存後可在清單中編輯；水站預告沿用預設 \(FuelingPlan.defaultPreAlertMeters) m。")
            }
        }
        .listRowBackground(DSColor.surface)
    }
}

// MARK: - Result Sections

struct FuelingGeneratorResultSections: View {
    let result: FuelingGeneratorResult
    @Environment(\.dsAccent) private var accent

    var body: some View {
        Section {
            HStack(spacing: DSSpacing.xs) {
                statTile(value: "\(result.gelCount)", unit: "支", title: "能量膠", tint: FuelingAction.gel.tint)
                statTile(value: "\(result.saltCount)", unit: "顆", title: "鹽錠", tint: FuelingAction.salt.tint)
                statTile(value: "\(FuelingPlanGenerator.roundedMl(result.totalWaterMl))", unit: "ml", title: "總水量", tint: FuelingAction.water.tint)
                if let per = result.waterPerStationMl {
                    statTile(value: "\(FuelingPlanGenerator.roundedMl(per))", unit: "ml", title: "每站", tint: FuelingAction.water.tint)
                } else if let sip = result.sipMlPer15Min {
                    statTile(value: "\(FuelingPlanGenerator.roundedMl(sip))", unit: "ml", title: "每15分", tint: FuelingAction.water.tint)
                }
            }
            .listRowBackground(DSColor.surface)

            VStack(alignment: .leading, spacing: DSSpacing.xxs) {
                Text("碳水分級：\(result.carbTier.displayName)")
                Text(String(format: "目標 %.0f g/h・實際 %.0f g（%.0f g/h）",
                            result.targetCarbsPerHour, result.totalCarbsGrams, result.actualCarbsPerHour))
                Text(String(format: "鈉補充目標 %.0f mg/h・鹽錠合計 %.0f mg",
                            result.targetSodiumPerHour, result.totalSodiumMg))
                Text(String(format: "出汗率約 %.0f ml/h・建議飲水 %.0f ml/h（以 %.0f°C 估）",
                            result.sweatRateMlPerHour, result.drinkRateMlPerHour, result.temperatureUsedC))
            }
            .font(DSFont.caption)
            .foregroundStyle(DSColor.secondaryText)
            .listRowBackground(DSColor.surface)
        } header: {
            Text("建議總量")
        }

        if !result.warnings.isEmpty {
            Section {
                ForEach(Array(result.warnings.enumerated()), id: \.offset) { _, warning in
                    Label(warning.message, systemImage: "exclamationmark.triangle.fill")
                        .font(DSFont.caption)
                        .foregroundStyle(DSColor.warning)
                }
            } header: {
                Text("提醒")
            }
            .listRowBackground(DSColor.surface)
        }

        if !(result.gels.isEmpty && result.salts.isEmpty) {
            Section {
                ForEach(result.gels + result.salts) { dose in
                    doseRow(dose)
                }
            } header: {
                Text("理想時間 → 實際提醒位置")
            } footer: {
                Text("理想里程以等速推估；能對齊水站（±2.5 km 且 ±15 分鐘內）就改在水站服用。")
            }
            .listRowBackground(DSColor.surface)
        }

        Section {
            if result.plan.stations.isEmpty {
                Text("無站點").foregroundStyle(DSColor.secondaryText)
            }
            ForEach(result.plan.sortedStations) { station in
                AidStationRow(station: station)
            }
        } header: {
            Text("站點預覽（\(result.plan.stations.count) 站）")
        }
        .listRowBackground(DSColor.surface)
    }

    private func statTile(value: String, unit: String, title: String, tint: Color) -> some View {
        VStack(spacing: DSSpacing.xxs / 2) {
            HStack(alignment: .firstTextBaseline, spacing: 2) {
                Text(value).font(DSFont.numeric).foregroundStyle(tint)
                    .lineLimit(1).minimumScaleFactor(0.6)
                Text(unit).font(DSFont.caption).foregroundStyle(DSColor.secondaryText)
                    .lineLimit(1).fixedSize()
            }
            Text(title).font(DSFont.caption).foregroundStyle(DSColor.secondaryText)
                .lineLimit(1).minimumScaleFactor(0.7)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, DSSpacing.xs)
        .accessibilityElement(children: .combine)
    }

    private func doseRow(_ dose: FuelingDoseItem) -> some View {
        HStack(spacing: DSSpacing.sm) {
            FuelingActionIcons(actions: [dose.kind])
                .frame(width: 20)
            VStack(alignment: .leading, spacing: DSSpacing.xxs / 2) {
                Text(dose.label).font(DSFont.bodySmall).foregroundStyle(DSColor.onSurface)
                Text(String(format: "約第 %.0f 分・理想 %@ km",
                            dose.idealMinute, FuelingPlanGenerator.oneDecimalKm(dose.idealMeters)))
                    .font(DSFont.caption).foregroundStyle(DSColor.secondaryText)
            }
            Spacer()
            VStack(alignment: .trailing, spacing: DSSpacing.xxs / 2) {
                Text("\(RunFormat.kmLabel(dose.actualMeters)) km")
                    .font(DSFont.headline.monospacedDigit())
                    .foregroundStyle(accent.color)
                Text(dose.isAlignedToWaterStation ? "對齊水站" : "補給點・自備水")
                    .font(DSFont.caption)
                    .foregroundStyle(dose.isAlignedToWaterStation ? DSColor.info : DSColor.warning)
            }
        }
    }
}

// MARK: - Explanation

struct FuelingGeneratorExplanationView: View {
    var body: some View {
        List {
            Section("碳水（能量膠）") {
                explain("依目標時長分級：未滿 1 小時不需補碳水；1–2.5 小時由 30 g/h 線性增加到 60 g/h；2.5–4 小時由 60 g/h 增加到 90 g/h；4 小時以上封頂 90 g/h。")
                explain("膠數 = 每小時目標 × 時長 ÷ 每支膠碳水，四捨五入。第一支約在開跑 30 分鐘（短賽事為時長 25%），最後一支距終點至少 10 分鐘，中間平均分配。")
                explain("超過 60 g/h 需要腸胃訓練：請在長距離課表中用同一款膠練習，比賽當天不要第一次嘗試新的補給品或新的量。")
            }
            .listRowBackground(DSColor.surface)
            Section("鈉（鹽錠）") {
                explain("這裡只算「賽中補充目標」，不是全部流失量；賽前飲食與運動飲料另計。")
                explain("氣溫低於 20°C 約 200 mg/h、20–28°C 約 300 mg/h、28°C 以上約 450 mg/h；時長超過 2.5 小時再加 50 mg/h。")
                explain("前 30 分鐘靠賽前攝取，鹽錠數 = 每小時目標 ×（時長 − 0.5 小時）÷ 每顆鈉含量。鈉含量請看包裝標示（是「鈉」不是「鹽」）。")
            }
            .listRowBackground(DSColor.surface)
            Section("喝水") {
                explain("出汗率 ≈ 體重 ×（5 + 超過 15°C 的度數 × 0.25）ml/h；建議喝回約七成，每小時最多 800 ml，避免喝太多造成低血鈉。")
                explain("未填氣溫時以 22°C 估算。有水站時把總量平均到每一站；沒有水站時建議每 15–20 分鐘小口喝。")
                explain("個人出汗差異很大，最準的是訓練前後量體重推算自己的出汗率。")
            }
            .listRowBackground(DSColor.surface)
            Section("里程與水站對齊") {
                explain("以「賽事距離 ÷ 目標時間」等速換算時間與里程，不考慮坡度與配速策略。")
                explain("每支膠、每顆鹽錠先算理想里程，若最近的水站在 ±2.5 km 且 ±15 分鐘內就改在該水站服用；同一水站最多 1 支膠、1 顆鹽錠（膠和鹽錠可同站）。")
                explain("對齊後與前後一支至少保留原本間隔的一半，避免兩支擠在一起或順序顛倒；對不上的就保留為「補給點」（非水站，要自備水）。")
                explain("所有站點都沿用水站預告機制，在站前 200 m 語音提醒。")
            }
            .listRowBackground(DSColor.surface)
            Section("注意") {
                Label("本工具為一般性估算，不是醫療建議；有慢性病、腎臟或心血管疾病、正在服藥者請先諮詢醫師。", systemImage: "cross.case")
                    .foregroundStyle(DSColor.warning)
                Label("水站里程以大會最新正式公告為準。", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(DSColor.warning)
                Label("鹽錠與能量膠的實際含量請以包裝標示為準。", systemImage: "doc.text.magnifyingglass")
                    .foregroundStyle(DSColor.warning)
            }
            .font(DSFont.caption)
            .listRowBackground(DSColor.surface)
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(DSColor.background.ignoresSafeArea())
        .navigationTitle("計算依據")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func explain(_ text: String) -> some View {
        Text(text)
            .font(DSFont.bodySmall)
            .foregroundStyle(DSColor.onSurface)
            .fixedSize(horizontal: false, vertical: true)
    }
}

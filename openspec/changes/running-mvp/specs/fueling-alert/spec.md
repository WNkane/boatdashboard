## ADDED Requirements

### Requirement: 補給計畫模型
`FuelingPlan` SHALL 含計畫層級 `preAlertMeters`（預設 200，夾 100–500、步進 50）與 `stations: [AidStation]`；`AidStation` SHALL 含 `distanceMeters`、多動作 `actions: [FuelingAction]`（`.gel` / `.water` / `.salt` / `.bar`）與 `note` [[PLAN.md#4.3.1]]。計畫以 UserDefaults `savedFuelingPlans_v1` 儲存。

#### Scenario: 多動作水站
- **WHEN** 建立 10km 水站 `actions = [.gel, .water, .salt]` 並 encode / decode
- **THEN** 解碼後動作順序與內容不變

#### Scenario: 跨實例保存
- **WHEN** `FuelingPlanStore.save()` 後以同一 UserDefaults 建立新 store
- **THEN** 讀回相同計畫

---

### Requirement: 水站預告狀態機（正常前進）
系統 SHALL 以 `remain = distanceMeters − effectiveDistance` 推進狀態：`remain ≤ preAlertMeters` → preAlerted、`remain ≤ min(50, preAlert×0.25)` → arriving、`remain < −50` → passed；正常前進時狀態只能遞進 [[PLAN.md#4.3.3]]。

#### Scenario: 跨過預告門檻
- **WHEN** pending 站 remain 由 210 變 200
- **THEN** 輸出一次 `.preAlert(kind: .normal)`

#### Scenario: GPS 抖動
- **WHEN** remain 在 199 / 201 間來回
- **THEN** 不再輸出任何事件

---

### Requirement: 校正 / Undo 後零死區重導
里程牌校正或 Undo 造成有效距離跳變後，系統 SHALL 依 remain 對每站全量重導 [[PLAN.md#4.3.3]]。

#### Scenario: remain > preAlert
- **WHEN** 校正後 remain = 210（原為 preAlerted / arriving / passed）
- **THEN** 重導為 pending，再次跑進 preAlert 內時可再觸發

#### Scenario: 落入預告帶（原 pending）
- **WHEN** 校正後 remain = 150 且原為 pending
- **THEN** 重導為 preAlerted，輸出 `.preAlert(kind: .catchUp)`，距上次播報 ≥ 30 秒時 `shouldAnnounce = true`

#### Scenario: 退回預告帶（原 passed）
- **WHEN** 校正後 remain = 120 且原為 passed，距上次播報 < 30 秒
- **THEN** 重導為 preAlerted，`kind = .reminder`、`shouldAnnounce = false`

#### Scenario: 進站帶
- **WHEN** 校正後 remain = 30 且原為 pending
- **THEN** 重導為 arriving，輸出 `.arrived(shouldAnnounce: true)`

#### Scenario: 已過站
- **WHEN** 校正後 remain = −60
- **THEN** 原為 pending → skippedByCalibration（不補播）；其餘 → passed

#### Scenario: Undo
- **WHEN** 8 秒內 Undo
- **THEN** 還原校正前水站快照後依目前 remain 重導，`lastPreAlertedAt` 取較新者，30 秒內不重播

---

### Requirement: 里程牌校正
系統 SHALL 提供前後整數 km（`floorKm = max(1, ⌊d⌋)`、`ceilKm = ⌊d⌋ + 1`，d < 1km 僅 1 km）與三段限幅 [[PLAN.md#4.3.2]]。

#### Scenario: 正常範圍
- **WHEN** |delta| ≤ 350m
- **THEN** 立即套用，`isLimitOverride = false`，開啟 8 秒 Undo

#### Scenario: 超限需確認
- **WHEN** 350m < |delta| ≤ 1500m 且未確認
- **THEN** 回傳 `.requiresConfirmation`，offset 不變；確認後套用並 `isLimitOverride = true`

#### Scenario: 極端異常
- **WHEN** |delta| > 1500m
- **THEN** 快捷鍵一律 `.rejected`；僅 `.customKm` 且確認後可套用

#### Scenario: Undo 逾時
- **WHEN** 套用後第 8 秒（含）以後呼叫 Undo
- **THEN** 回傳 nil，offset 不變

#### Scenario: Undo 紀錄
- **WHEN** 8 秒內 Undo
- **THEN** offset 還原，`events` 新增 `kind = .undo` 的 `CalibrationEvent`

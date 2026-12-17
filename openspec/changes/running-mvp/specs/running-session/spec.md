## ADDED Requirements

### Requirement: 運動模式列舉
系統 SHALL 提供 `SportMode`（`dragonBoat`、`running`、`roadCycling`），可 Codable，並提供繁體中文顯示名稱「龍舟」「跑步」「公路車」[[PLAN.md#2.1]]。

#### Scenario: 顯示名稱
- **WHEN** 讀取 `SportMode.running.displayName`
- **THEN** 回傳「跑步」

---

### Requirement: Checkpoint 完整欄位
`ActiveSessionCheckpoint` SHALL 包含 [[PLAN.md#4.1.3]] 所列全部欄位：場次識別、時間與暫停累計、距離與起跑 / 定位狀態、補給計畫與水站 / 校正狀態、心率警報與漂移基準、`lastFlushedSequenceIndex`。

#### Scenario: 寫入後讀回
- **WHEN** 以 `SessionCheckpointStore.save(_:now:)` 寫入後呼叫 `load()`
- **THEN** 所有欄位與寫入值相同，且 `lastCheckpointAt == now`

#### Scenario: 結案清除
- **WHEN** 呼叫 `clear()`
- **THEN** `load()` 回傳 nil，`recoveryDecision` 為 `.none`

---

### Requirement: 崩潰復原判斷
系統 SHALL 依 `now − lastCheckpointAt` 判斷：`< 4 小時` 為可續錄，`≥ 4 小時` 為逾期 [[PLAN.md#4.1.2]]。

#### Scenario: 未逾期
- **WHEN** checkpoint 存在且 `now − lastCheckpointAt < 4h`
- **THEN** `recoveryDecision` 回傳 `.resumable`

#### Scenario: 逾期
- **WHEN** `now − lastCheckpointAt ≥ 4h`
- **THEN** 回傳 `.stale`

#### Scenario: 資料損毀
- **WHEN** 儲存內容無法解碼
- **THEN** 回傳 `.unreadable`

---

### Requirement: 30 秒落盤排程
系統 SHALL 提供由呼叫端驅動的 30 秒落盤判斷 API。

#### Scenario: 未滿 30 秒
- **WHEN** 上次寫入後經過 29.9 秒
- **THEN** `isDue` 為 false；經過 30 秒時為 true

---

### Requirement: GPS 距離過濾管線
每個定位點 SHALL 依序通過精度、異常跳點、靜止漂移、GPS 中斷處理後才累加 `rawDistanceMeters` [[PLAN.md#4.1.5]]。

#### Scenario: 精度不足
- **WHEN** `horizontalAccuracy < 0` 或 `> 25m`（最近 5 秒內有高精度點）
- **THEN** 丟棄該點

#### Scenario: 精度放寬
- **WHEN** 已超過 5 秒無 ≤ 25m 的點，且新點精度 ≤ 35m
- **THEN** 接受並標記 `lowConfidence`

#### Scenario: 跳點
- **WHEN** 推算速度超過模式上限（跑步 7.5、龍舟 7.0、公路車 28.0 m/s）
- **THEN** 剔除，參考點不變

#### Scenario: 原地漂移
- **WHEN** 速度 < 0.5 m/s 且位移 < 3m
- **THEN** 不累加距離

#### Scenario: 長中斷
- **WHEN** 與參考點 Δt > 15 秒
- **THEN** 不累加距離、Δt 計入 `gpsGapTotalSec`、`gpsGapNoticePending = true`

#### Scenario: Resume
- **WHEN** 暫停後呼叫 `resetReference()`
- **THEN** 下一個點只設為參考點，暫停期間位移不計入

#### Scenario: 崩潰復原
- **WHEN** 由 checkpoint 的 `lastValidLocation` 復原後收到第一個有效點
- **THEN** Δt 計入 `gpsGapTotalSec`，不做直線補距

## MODIFIED Requirements

### Requirement: 背景藍牙
App target Debug 與 Release build settings SHALL 宣告 `bluetooth-central` background mode，與既有 `audio`、`location` 並列 [[PLAN.md#4.1.4]]。

#### Scenario: 建置產物
- **WHEN** 於 Mac 建置 App
- **THEN** 產物 Info.plist 的 `UIBackgroundModes` 包含 `location`、`audio`、`bluetooth-central`（待 Mac 驗證）

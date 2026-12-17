## Why

2027/03/07 國道馬拉松半馬（sub-105）需要「語音水站管家 + 心率警戒」副系統；現有 App 僅支援龍舟模式，缺少跑步模式、水站預告、人工里程牌校正、崩潰復原與距離過濾等核心能力 [[PLAN.md#3.2 MVP]]。本 change 為跑步 MVP 的**階段 1：核心邏輯層**，先以純邏輯型別與單元測試鎖定行為，UI 與既有流程整合於後續階段處理。

## What Changes

- 新增 `SportMode` enum（`dragonBoat` / `running` / `roadCycling`，Codable，繁中顯示名）[[PLAN.md#2.1]]
- 新增補給計畫模型 `FuelingPlan`、`AidStation`、`FuelingAction`（多動作），以 UserDefaults `savedFuelingPlans_v1` 儲存 [[PLAN.md#4.3.1]]
- 新增水站預告狀態機 `AidStationAlertEngine`（`preAlertMeters` 統一門檻、校正 / Undo 後零死區全量重導、同站同事件不重複）[[PLAN.md#4.3.3]]
- 新增里程牌校正 `DistanceCalibrator`（前後整數 km、±350m 限幅與確認、>1500m 阻擋、8 秒 Undo、`CalibrationEvent`）[[PLAN.md#4.3.2]]
- 新增 `ActiveSessionCheckpoint` 完整欄位 + `SessionCheckpointStore`（UserDefaults 單 key 整份寫入）+ 30 秒排程 API + 崩潰復原判斷 [[PLAN.md#4.1.2]] [[PLAN.md#4.1.3]]
- 新增 `HighHeartRateAlertEngine`（單一門檻、30s 持續、80% 有效率、上坡 45s、3 分鐘冷卻、cadence lock 抑制）與 `CadenceLockDetector` [[PLAN.md#4.4.2]]
- 新增 `CardiacDriftTracker`（EF 漂移 Shadow Mode，只記錄不播報）[[PLAN.md#4.4.3]]
- 新增 `DistancePipeline`（精度 / 跳點 / 靜止漂移 / GPS 中斷四道濾波）[[PLAN.md#4.1.5]]
- M0：`project.pbxproj` Debug / Release 補 `bluetooth-central` background mode [[PLAN.md#4.1.4]]
- 新增單元測試 `RunningMVPTests.swift`

## Non-goals

- 任何 UI 畫面（跑步儀表板、補給計畫編輯器、校正按鈕、Undo 浮動條、復原提示）— 後續階段
- 修改 `LocationManager` / `LiveDashboardView` / `TrainingAudioManager` 既有龍舟流程（零回歸）
- `SchemaV1` / `SchemaV2` SwiftData 遷移、`sequenceIndex` 冪等 flush、`sessionStatusRaw` — 後續階段（MVP-1 / MVP-2）
- TTS 動態 `.duckOthers`、語音優先佇列、播報文案 — 後續階段（MVP-3）
- `UserPhysiologyProfile` — 後續階段
- GPX 匯入與路線投影（已移至 V1-2）
- 公路車功率、HealthKit 寫入、教練後台、隊友偵測
- 不更名 `DragonBoatActivity` / `ActivityDataPoint`

## Capabilities

### New Capabilities

- `running-session`: `SportMode`、Session checkpoint 與崩潰復原判斷、GPS 距離過濾管線
- `fueling-alert`: 補給計畫模型與儲存、水站預告狀態機、里程牌校正與 Undo
- `heart-rate-alert`: 單一門檻高心率警報、cadence lock 偵測、心率漂移 Shadow Mode

### Modified Capabilities

- `background-execution`: `UIBackgroundModes` 增加 `bluetooth-central`（需求條文併入 `specs/running-session/spec.md` 的 MODIFIED 區塊）

## Impact

| 項目 | 影響說明 |
|------|---------|
| 新增檔案（App target） | `SportMode.swift`、`FuelingPlan.swift`、`AidStationAlertEngine.swift`、`DistanceCalibration.swift`、`SessionCheckpoint.swift`、`HighHeartRateAlert.swift`、`CardiacDriftTracker.swift`、`DistancePipeline.swift` |
| 新增檔案（Test target） | `boatDashboardTests/RunningMVPTests.swift` |
| `project.pbxproj` | 登記上述 9 個檔案；App target Debug / Release 新增 `INFOPLIST_KEY_UIBackgroundModes_bluetooth_central` |
| UserDefaults keys | 新增 `savedFuelingPlans_v1`、`activeSessionCheckpoint_v1` |
| 既有檔案 | 未修改任何 `.swift`；龍舟行為不變 |
| 相依套件 | 無（僅 Foundation / Combine） |

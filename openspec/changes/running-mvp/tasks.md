## 1. 運動模式

- [x] 1.1 新增 `SportMode`（`dragonBoat` / `running` / `roadCycling`，Codable，繁中顯示名、跳點速度上限）— `boatDashboard/boatDashboard/SportMode.swift`

## 2. 補給計畫模型

- [x] 2.1 `FuelingAction`、`AidStation`、`FuelingPlan`（`preAlertMeters` 預設 200，100–500 / 步進 50）— `FuelingPlan.swift`
- [x] 2.2 `FuelingPlanStore`：UserDefaults `savedFuelingPlans_v1` CRUD — `FuelingPlan.swift`

## 3. 水站預告狀態機

- [x] 3.1 `AidStationAlertEngine.update()`：正常前進單調遞進 — `AidStationAlertEngine.swift`
- [x] 3.2 `redirectAfterCalibration()`：依 remain 全量重導（規則 1–4）
- [x] 3.3 `restoreAfterUndo()`：還原快照後重導、保留較新 `lastPreAlertedAt`

## 4. 里程牌校正

- [x] 4.1 `DistanceCalibrator.targets()`：前後整數 km — `DistanceCalibration.swift`
- [x] 4.2 `apply()`：±350m 限幅、確認、>1500m 快捷鍵阻擋
- [x] 4.3 8 秒 Undo 與 `CalibrationEvent` 紀錄

## 5. Session checkpoint

- [x] 5.1 `ActiveSessionCheckpoint` 完整欄位 — `SessionCheckpoint.swift`
- [x] 5.2 `SessionCheckpointStore` 寫入 / 讀取 / 清除 / `recoveryDecision()`
- [x] 5.3 `CheckpointWriteSchedule`（30 秒排程 API）

## 6. 心率警報與漂移

- [x] 6.1 `HighHeartRateAlertEngine`、`CadenceLockDetector` — `HighHeartRateAlert.swift`
- [x] 6.2 `CardiacDriftTracker`（Shadow，只記錄）— `CardiacDriftTracker.swift`

## 7. 距離過濾管線

- [x] 7.1 `DistancePipeline` 四道濾波、resume 重設、checkpoint 復原 — `DistancePipeline.swift`

## 8. M0 Background Modes

- [x] 8.1 `project.pbxproj` App target Debug / Release 新增 `INFOPLIST_KEY_UIBackgroundModes_bluetooth_central = "bluetooth-central"`
- [ ] 8.2 Mac 建置後以 `plutil -p` 檢查產物 Info.plist 的 `UIBackgroundModes` 含 `location`、`audio`、`bluetooth-central`

## 9. 單元測試

- [x] 9.1 撰寫 `boatDashboardTests/RunningMVPTests.swift` 並登記 pbxproj
- [ ] 9.2 Mac 執行 `xcodebuild test` 全綠（VM 無 Xcode，尚未執行）

## 10. 後續階段（本 change 範圍外，待另行授權）

- [ ] 10.1 `SchemaV1` / `SchemaV2` 遷移與 `sequenceIndex` 冪等 flush
- [x] 10.2 `LocationManager` 跑步模式整合（距離管線、checkpoint、警報接線）— `RunningSessionController.swift`、`LocationManager.swift`
- [x] 10.3 跑步儀表板、補給計畫編輯器、校正 / Undo UI、崩潰復原提示 — `RunningDashboardView.swift`、`FuelingPlanViews.swift`、`RunningSupportViews.swift`
- [x] 10.4 TTS 動態 `.duckOthers`、語音優先佇列、水站播報文案 — `TrainingAudioManager.swift`

## 11. 階段 2：跑步 UI 與整合

- [x] 11.1 `SportMode` 切換膠囊（SideMenu 頂端，運動中鎖定，公路車「開發中」不可選，UserDefaults 持久化）
- [x] 11.2 新 route `.runningLive` / `.fuelingPlans` / `.settings`
- [x] 11.3 `DragonBoatActivity` 新增 Optional 欄位（`sportModeRaw` 等），紀錄列表顯示模式標籤
- [x] 11.4 高心率門檻設定（預設 175 bpm，TBD）、每公里報時開關
- [x] 11.5 `boatDashboardTests/RunningIntegrationTests.swift` 並登記 pbxproj
- [ ] 11.6 Mac `xcodebuild build` + `test` 全綠（VM 無 Xcode，尚未執行）
- [ ] 11.7 以 TestFlight 舊版 store 驗證新增 Optional 欄位自動輕量遷移
- [ ] 11.8 實機：鎖屏 TTS 壓低 / 復原、殺 App 後復原提示、龍舟模式回歸

## 實作狀態（2026-12-17）
- [x] 階段1 核心邏輯 + review 修正
- [x] 階段2 UI/整合 + review 修正（PASS，附 Mac 驗證）
- [ ] Mac build/test、真機驗證（見規劃目錄 IMPLEMENTATION-LOG）

## Context

現有 App 為龍舟單一模式，`LocationManager` 直接以 `CLLocation.distance(from:)` 累加距離、無濾波；無 checkpoint，App 被殺即遺失整場資料；`UIBackgroundModes` 只宣告 `audio`、`location`。跑步 MVP 需要在不動龍舟流程的前提下，先建立可獨立測試的核心邏輯層 [[PLAN.md#3.2 MVP]]。

VM 開發環境無 Xcode，本階段無法 build / 執行測試，所有型別皆以純 Foundation 撰寫以利 Mac 上直接以單元測試驗證。

## Goals / Non-Goals

**Goals:**
- 所有核心規則以純邏輯型別（不依賴 SwiftUI / CoreLocation / SwiftData）實作，時間一律由呼叫端傳入 `now`，可決定性測試
- 型別可 Codable，直接嵌入 checkpoint
- 不修改任何既有 `.swift` 檔

**Non-Goals:** 見 proposal.md「Non-goals」。

## Decisions

### D1：純邏輯值型別 + 呼叫端驅動

所有引擎皆為 `struct` + `mutating func`，輸入樣本與 `now`，輸出事件 / 決策。計時（1Hz tick、30 秒落盤）由後續整合階段的呼叫端驅動 [[PLAN.md#4.1.3]]。

**理由**：可用固定時間序列做決定性測試，也可直接序列化進 checkpoint。

---

### D2：`preAlertMeters` 放在計畫層級

`FuelingPlan.preAlertMeters: Int = 200`（夾 100–500、步進 50），`AidStation` 不另設預告距離。

**理由**：PLAN 明定 `preAlertMeters` 為「全系統唯一的預告觸發基準」[[PLAN.md#4.3.1]]；`AidStation` 只含 `distanceMeters`、`actions`、`note`。

---

### D3：水站狀態機數線分割

`remain = station.distanceMeters − effectiveDistance`，`arriving = min(50, preAlert × 0.25)`，`passed = −50`：

| remain 區段 | 狀態 |
|---|---|
| `> preAlert` | pending |
| `(arriving, preAlert]` | preAlerted |
| `[−50, arriving]` | arriving |
| `< −50` | passed（校正時原為 pending → skippedByCalibration） |

- `update()`：正常前進，只允許單調遞進 → GPS 抖動不會重複觸發
- `redirectAfterCalibration()`：全量依 remain 重導（可退回 pending 重新武裝），規則 1–4 依 [[PLAN.md#4.3.3]]
- `restoreAfterUndo()`：先還原校正前快照，再全量重導；`lastPreAlertedAt` 取快照與目前較新者
- 事件只在狀態改變時輸出；語音是否播報以 `shouldAnnounce` 表示，受 30 秒 `ttsDebounceSec` 控制，不阻擋狀態更新

---

### D4：校正與水站狀態解耦

`DistanceCalibrator` 只管 offset、事件紀錄與 Undo 快照（含校正前水站狀態）；套用 / Undo 成功後由呼叫端呼叫 `AidStationAlertEngine` 重導。

**理由**：兩者各自可測；checkpoint 欄位 `calibrationEvents`、`lastUndoableCalibration` 可直接由 calibrator 取得。

---

### D5：Checkpoint 存 UserDefaults 單一 key

`SessionCheckpointStore` 先完整 encode 為 `Data`，再以 `activeSessionCheckpoint_v1` 單一 key 寫入；encode 失敗不覆寫舊資料。復原判斷：`now − lastCheckpointAt < 4h` → resumable，否則 stale；無法解碼或 schemaVersion 較新 → unreadable。

**與 PLAN 差異**：PLAN 寫的是 Application Support `ActiveSessionCheckpoint.json` + `.atomic` [[PLAN.md#4.1.3]]；本階段依任務指示改用 UserDefaults。

---

### D6：距離管線順序

精度 → 時間戳 → **GPS 中斷（Δt > 15s）** → 跳點 → 靜止漂移 → 累加 `min(Δd, vmax·Δt)`。

**與 PLAN 差異**：PLAN 列序為跳點在中斷之前 [[PLAN.md#4.1.5]]。中斷點本身不累加距離，因此先判斷中斷；若先判跳點，長中斷後合法的第一點可能被誤判為跳點而使參考點卡住。靜止漂移點會更新參考點（否則緩慢漂移累積到 3m 後會整段灌入）。

---

### D7：心率警報

- 視窗：最近 30 秒（`grade > 3%` 時 45 秒），涵蓋完整秒數、有效樣本 ≥ 80%、所有有效樣本皆 > 門檻
- 視窗內有 cadence lock 疑似樣本 → `suppressedByCadenceLock`，不播報、不進冷卻
- 冷卻 180 秒；冷卻中若 > 門檻 + 5 bpm 持續成立且距上次 ≥ 90 秒 → 二次提醒 [[PLAN.md#4.4.2]]
- `CadenceLockDetector`：10 秒內心率升幅 > 12 bpm 且 |HR − cadence| ≤ 3 → 疑似；|HR − cadence| > 3 即解除；每次進入疑似 +1

---

### D8：心率漂移 Shadow

- 排除：前 12 分鐘、暫停、v30 < 1.8 m/s 或 < 目標速度 75%、|grade| > 2.5%、無效心率、cadence lock
- 基準：自 12 分鐘起累計有效樣本，到 22 分鐘時若 ≥ 420 筆即建立 `EF_base`；未滿則持續累計（順延）直到 ≥ 420
- 滾動：每 60 秒取最近 5 分鐘（≥ 210 筆）計算 `Drift%`；只寫入 `records`，**無任何播報輸出**
- 前後半 Aerobic Decoupling 以每分鐘 bucket 依有效移動時間中點切分

## Risks / Trade-offs

| 風險 | 緩解策略 |
|------|---------|
| VM 無法 build，型別錯誤延後才發現 | 僅用 Foundation / Combine；Mac 上先跑 `xcodebuild test` |
| `INFOPLIST_KEY_UIBackgroundModes_*` 寫法是否被 Xcode 生成進 Info.plist 尚未在建置產物確認 | Mac 上以 `plutil -p` 檢查建置產物 Info.plist；`RunningBackgroundModesTests` 以 host app 驗證 |
| 漂移基準順延累計會混入較晚期樣本 | Shadow Mode 不播報；V1-2 回測再評估 |
| Decoupling 分鐘 bucket 未寫入 checkpoint，崩潰復原後前段資料遺失 | 不影響 `Drift%`（基準已持久化）；見 Open Questions |

## Open Questions

- [ ] 校正前後整數 km 兩側 |delta| 相等時主按鈕取哪一側：PLAN 未定義，目前取 ceilKm（TBD，需確認）
- [ ] 狀態機 `arrived` 自 pending 直接進入時的播報是否也受 30 秒去抖：PLAN 寫「立即播報」，目前實作套用去抖以符合「同站不重複」（需確認）
- [ ] Decoupling bucket 是否需納入 checkpoint 欄位（PLAN 欄位清單未列，需確認）
- [ ] Checkpoint 儲存位置最終採 UserDefaults 或 Application Support 檔案（需確認）

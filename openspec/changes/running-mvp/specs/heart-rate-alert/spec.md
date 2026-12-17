## ADDED Requirements

### Requirement: 單一門檻高心率警報
系統 SHALL 在最近 30 秒視窗涵蓋完整、有效樣本 ≥ 80%、且所有有效樣本 > `thresholdBpm` 時判定持續超標並播報 [[PLAN.md#4.4.2]]。

#### Scenario: 持續 30 秒
- **WHEN** 1Hz 連續 30 筆皆高於門檻
- **THEN** 第 30 筆時 `shouldAnnounce = true`

#### Scenario: 有效率不足
- **WHEN** 視窗內有效樣本 < 80%
- **THEN** 不播報

#### Scenario: 上坡放寬
- **WHEN** `gradePercent > 3`
- **THEN** 持續門檻改為 45 秒

#### Scenario: 冷卻
- **WHEN** 播報後 3 分鐘內持續超標（未高出門檻 > 5 bpm）
- **THEN** 不再播報；滿 180 秒後再次播報

#### Scenario: 冷卻中大幅超標
- **WHEN** 冷卻中高出門檻 > 5 bpm 且持續成立
- **THEN** 距上次播報 ≥ 90 秒時二次提醒

#### Scenario: Cadence lock 抑制
- **WHEN** 視窗內含 cadence lock 疑似樣本
- **THEN** `suppressedByCadenceLock = true`、不播報、不進入冷卻

---

### Requirement: Cadence lock 偵測
步頻有效，且 10 秒內心率升幅 > 12 bpm、同時 |HR − cadence| ≤ 3 時，系統 SHALL 標記疑似並累計 `suspectedCount` [[PLAN.md#4.4.2]]。

#### Scenario: 進入與持續
- **WHEN** HR 由 150 跳到 177、步頻 178
- **THEN** 標記疑似，計數 +1；持續吻合期間不重複計數

---

### Requirement: 心率漂移 Shadow Mode
系統 SHALL 計算並記錄 `Drift% = (EF_base − EF_curr) / EF_base × 100`，且 SHALL NOT 產生任何播報 [[PLAN.md#4.4.3]]。

#### Scenario: 基準建立
- **WHEN** 第 12–22 分鐘有效樣本 ≥ 420 筆
- **THEN** 於第 22 分鐘建立 `EF_base = mean(v30) / mean(HR)`

#### Scenario: 基準順延
- **WHEN** 第 22 分鐘時有效樣本 < 420
- **THEN** 持續累計，滿 420 筆時建立

#### Scenario: 排除條件
- **WHEN** 樣本位於前 12 分鐘、v30 < 1.8 m/s、低於目標速度 75%、|grade| > 2.5%、無效心率或 cadence lock
- **THEN** 不計入

#### Scenario: 滾動計算
- **WHEN** 基準建立後每 60 秒，最近 5 分鐘有效樣本 ≥ 210
- **THEN** 新增一筆 `CardiacDriftRecord`

#### Scenario: 無法計算
- **WHEN** 整場未建立基準
- **THEN** `isDriftUnavailable = true`、`summaryDriftPercent = nil`

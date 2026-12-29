# Implementation Log

## 2026-12-29 — 約騎：騎完團體摘要（iOS）

### 範圍
- 團長「結束約騎」（open / departed → finished，記錄結束時間）。
- 出發時記錄 `departed_at`。
- 隊友 / 團長標記完騎（可選填個人距離 km、個人用時分鐘）與取消標記。
- 「騎完摘要」頁：統計卡、路線與時間、名單分組、分享文字摘要。
- 伺服器尚未套用增量 SQL 時友善降級，不崩、不假裝成功。

### 檔案
| 檔案 | 變更 |
|---|---|
| `GroupRide.swift` | `GroupRide` 加 `departedAt` / `finishedAt`；`RideSignup` 加 `finishedAt` / `finishedByDeviceId` / `personalDistanceM` / `personalDurationS`（皆 nullable，缺欄位 / null / 型別異常 → nil） |
| `GroupRideCheckin.swift` | `GroupRideStatusPatch` 加 `departedAt` / `finishedAt`、`.depart(teamCode:departedAt:)`、`.finish(at:)`、`withoutSummaryFields` |
| `GroupRideSummary.swift`（新） | 摘要 domain：成員狀態、統計、排序、用時 / 距離推算、格式、分享文字、權限、標記表單解析、`RideFinishPayload`、樂觀覆蓋 |
| `GroupRideSupabaseClient.swift` | 選填欄位降級（group_rides select / PATCH）、`finishRide`、`setFinish`、`fetchAllSignups`、ride_signups 摘要欄位偵測 |
| `GroupRideController.swift` | 出發寫 `departed_at`；`finishRide`；摘要名單載入 / 輪詢；`setFinished`（樂觀更新 + 失敗回復）；`summaryFieldsAvailable` |
| `GroupRideViews.swift` | 詳情頁：出發 / 結束時間列、團長「結束約騎」（確認對話框）、「騎完摘要」入口（departed / finished） |
| `GroupRideSummaryView.swift`（新） | 摘要 sheet |
| `project.pbxproj` | 加入兩個新檔（app target） |
| `GroupRideTests.swift` | 新增 `GroupRideSummaryTests`（55 個測試）；`sqlRideColumns` 加入兩個新欄位並另列 `legacySqlRideColumns` |

### 摘要語意（Android 須一致）
- 成員狀態：`finished`（registered 且 finished_at 非空，未點名也算）/ `checkedInNotFinished` / `noShow`（registered、未點名、未完騎）/ `cancelled`。未知報名狀態不列入。同一 device_id（不分大小寫）只留一列，registered 優先。
- `registeredCount` = registered；`checkedInCount` = registered 且已點名（含已完騎）；`finishedCount` = registered 且已完騎。
- `attendanceRate = checkedIn / registered`，`completionRate = finished / checkedIn`，分母 0 → nil。**依公式不夾上限**：有人未點名但完騎時完騎率可 > 100%。
- 團體用時：`finished_at − (departed_at ?? start_at)`，負值 clamp 0；status=departed 且無 finished_at → 以注入的 now 推算（進行中）；其他（open、finished 但無 finished_at）→ nil。
- 個人用時：`personal_duration_s` 優先，否則 `finished_at − (departed_at ?? start_at)` clamp 0；未完騎 → nil。
- 個人距離：`personal_distance_m`（> 0）優先，否則計畫 `distance_m`（標註「計畫」）；兩者皆無 → nil。畫面 / 分享只對完騎者顯示。
- 排序：完騎（finished_at 升冪）→ 已到未完騎 → 未到 → 已取消；同組依顯示暱稱（空暱稱顯示「未命名」）字串順序，再依 device_id。
- 用時格式：≥ 1 小時 `H:MM:SS`、< 1 小時 `M:SS`，秒數無條件捨去。
- 比率格式：四捨五入到整數百分比（half away from zero，例如 12.5% → 13%），nil → `—`。
- 分享文字（缺值整行省略）：
  ```
  【約騎摘要】標題
  日期：1月15日（週五）          ← start_at ?? departed_at；跨年加年份
  計畫路線：62.3 km・爬升 850 m
  出發：08:10
  結束：11:25
  團體用時：3:15:00（進行中時加「（進行中）」）
  人數：報名 4・到場 3・完騎 2
  完騎（2）：
  ・阿明 3:00:00・62.3 km（計畫）
  ・小華 3:01:00・60.5 km
  已到未完騎：小美
  未到：阿土
  ```
  已取消者不列入分享。
- 權限：`canFinishRide` = 團長 && status ∈ {open, departed}；`canMarkFinished` = status ∈ {departed, finished} && 對象 registered && (團長 || 對象是自己)。

### 寫入
- 出發：PATCH 加 `departed_at=now`。
- 結束約騎：PATCH `group_rides?id=eq.X&leader_device_id=eq.<團長>&status=in.(open,departed)`，body `{status: finished, finished_at}`。空列 → 重讀團：已是 finished 視為完成（提示「此團已結束」），否則提示狀態已變更。
- 標記完騎：PATCH `ride_signups?ride_id=eq&device_id=eq&status=eq.registered`，body 四欄 + `updated_at`；個人距離 / 用時以整數（公尺 / 秒）送出，空值送 null。取消標記四欄皆 null。不送點名欄位（不自動補點名）。
- 空列（對象已取消報名，或伺服器規則拒絕只回空列）→ 回復樂觀值並重讀名單判定原因，不當成功。
- 輸入驗證：距離 0 < x ≤ 2000 km、用時 0 < x ≤ 2880 分鐘，可留白；逗號視為小數點。

### 降級（伺服器未執行增量 SQL）
- group_rides 讀取 / PATCH：先送含 `departed_at` / `finished_at` 的版本；遇 4xx 且為 PGRST204 / 42703 / 欄位不存在訊息（訊息有點名欄位時須是這兩個之一）→ 以舊欄位 select 與不含摘要欄位的 body 重送一次。重送成功才記為不可用；10 分鐘內直接用舊欄位，之後再試新欄位（執行 SQL 後不需重開 App）。
  - 出發：降級後只寫 status / tracking_team_code，出發不失敗。
  - 結束：降級後只寫 status。
- ride_signups：查詢為 `select=*`，不會因欄位不存在失敗；改由回傳列是否含四個摘要欄位判斷可用性（空陣列不改變判斷）。
- 標記完騎無法降級：PATCH 遇欄位不存在 → 拋 `GroupRideSummaryFieldsUnavailableError`，控制器回復樂觀值並顯示「摘要欄位尚未啟用，請團長執行增量 SQL 後再試」。
- 任一資料表確認缺欄位 → `summaryFieldsAvailable == false`，摘要頁頂端顯示提示橫幅；名單與統計照常（完騎數為 0）。
- 建團（POST）的回傳 select 固定用舊欄位，不讓建團受新欄位影響。

### 摘要頁資料流
- 以 sheet 疊在詳情頁上（詳情頁不 onDisappear，團資訊輪詢持續）。
- 摘要名單另查 `ride_signups?ride_id=eq.X`（不篩 status，含已取消），摘要頁開著時每 10 秒輪詢；未載入前先用詳情名單推算。
- 完騎標記寫入期間以 `GroupRideFinishOverlay` 覆蓋輪詢回應，並以 `summaryGeneration` 作廢寫入前發出的回應（同點名機制）。切團 / 離開詳情時清空摘要狀態。

### 測試（`GroupRideSummaryTests`，55 個；含 review P1 修正補的 6 個）
- domain：成員狀態、統計與比率（含分母 0、> 100%）、去重、排序、團體 / 個人用時（clamp、進行中注入 now）、個人距離、用時 / 比率格式、分享文字（完整逐字、缺值省略、進行中、跨年）、權限、表單解析與預填、payload JSON、新欄位解碼（有值 / null / 缺欄位）、樂觀覆蓋。
- client（URLProtocol stub）：欄位不存在判定矩陣、select 降級重查並記住 / 重新探測、點名其他欄位不重試、出發 PATCH 降級、結束 PATCH 樂觀鎖 query 與降級、標記 PATCH 欄位與篩選、標記遇欄位不存在不重送並回友善錯誤、全名單查詢與欄位偵測。
- controller：結束（成功 / 非團長與已結束擋下且無請求 / 空列重讀 / 失敗不改狀態）、出發寫 departed_at 且降級仍出發、摘要名單含已取消與欄位未啟用旗標、自己標記樂觀更新後以伺服器列取代、失敗回復、欄位未啟用回復 + 友善訊息、權限擋下無請求（隊友標別人、已取消、未出發）、團長標未點名者與取消標記送 null、空列兩種原因、離開詳情清空狀態。
- review P1 修正：無引號 42703（`column x.y does not exist`）點名其他欄位不降級 / 不誤判摘要欄位缺失、無引號摘要欄位仍降級（判定 + fetchRide + setFinish 兩種）；空列重讀期間名單已被較新寫入時不覆寫；別團列不算本團報名、非目前詳情團的早期返回不寫 summaryMessage。
- 既有測試調整：`sqlRideColumns` 加入 `departed_at` / `finished_at`（select 預設含新欄位），新增 `legacySqlRideColumns`。

### 待 Mac 驗證
- [ ] `xcodebuild build` 與 `test`（本次未編譯，僅人工檢查語法 / 型別 / 括號平衡）。
- [ ] 新檔已加入 `project.pbxproj`：確認 Xcode 正常開啟、兩檔都在 app target。
- [ ] 摘要頁 alert 內兩個 TextField（decimalPad / numberPad）在 iOS 17 的顯示與輸入。
- [ ] 名單列只有一個按鈕，列表整列點擊是否會觸發「完騎 / 取消」按鈕（如有需要改為 `.borderless` 樣式按鈕）。
- [ ] 進行中團體用時（TimelineView 每秒更新）在實機上的耗電 / 重繪表現。
- [ ] 實際 Supabase：未執行增量 SQL 時的錯誤 body 是否為 PGRST204 / 42703（降級路徑依賴此判斷）；執行後 10 分鐘內是否自動恢復寫入時間欄位。
- [ ] RLS：隊友 PATCH 自己的完騎欄位、團長 PATCH 他人完騎欄位、團長 PATCH 結束約騎是否被允許；被拒時伺服器是回空列還是 4xx（兩者 App 都不會當成功）。
- [ ] `personal_distance_m` / `personal_duration_s` 欄位型別與 check constraint 是否與整數送出、上限（2000 km / 48 h）相容。
- [ ] 與 Android 對照：比率四捨五入、暱稱排序（字串順序）、分享文字逐字一致。

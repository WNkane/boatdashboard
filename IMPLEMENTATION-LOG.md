# Implementation Log

## 2026-12-30 — 隊友追蹤：即時排名表、誰在我旁邊、排名播報（iOS）

### 範圍
- 雲端車隊（有 Supabase 位置資料）時，在地圖與隊友清單之間新增「即時排名」區：「誰在我旁邊」大字（前方 / 後方最近隊友）＋排名表（名次、暱稱、前後距離、配速或速度、心率；功率僅公路車）。
- 排名播報設定：「名次變化播報」開關（被超越 / 名次上升，冷卻 60 秒）與「定時播報」（關閉 / 1 / 3 / 5 / 10 分鐘），兩者獨立。
- 只用 Supabase `positions` 既有欄位（lat / lng / speed_kmh / heading / updated_at / hr_bpm / power_w）；不新增後端欄位、不改上傳 payload。
- 龍舟模式無隊友追蹤（排名停用）；功率僅公路車顯示，跑步只顯示心率。

### 檔案
| 檔案 | 變更 |
|---|---|
| `TeamRanking.swift`（新） | 純邏輯：參與者 / 列 / 快照模型、路線投影、三種排序基準、速度估算、我的行進方向、顯示格式、播報間隔 / 文案 / 名次變化狀態機 / 定時排程 / 組合器 |
| `TeamTrackingController.swift` | 兩個播報設定（UserDefaults）、`sportModeProvider` / `rankingRouteProvider` / `rankingSpeechHandler` 注入點、positions 變動餵速度樣本、`rankingSnapshot(now:)`、2 秒 tick 內播報（移到藍牙判斷之前）、進出車隊 / 開始共享時重置 |
| `RunningSessionController.swift` / `CyclingSessionController.swift` | `speakTeamRanking(_:priority:)`：送進各自場次的動態壓低佇列，尊重場次靜音 |
| `AppView.swift` | onAppear 注入運動模式、排名路線（僅跑步所選補給計畫的 GPX）、播報出口（依模式轉給場次；龍舟不播） |
| `TeamTrackingViews.swift` | 「即時排名」與「排名播報」兩個 section（僅雲端車隊） |
| `project.pbxproj` | `TeamRanking.swift`（app target）、`TeamRankingTests.swift`（test target） |
| `TeamRankingTests.swift`（新） | 51 個測試 |

### 排名語意（Android 須一致）
- **排序基準三種，依序退回**：
  1. `route`：有可用 GPX 路線（≥ 2 個合法點且總長 > 0）→ 沿路線投影里程。
  2. `heading`：無路線但有「我的行進方向」→ 把隊友相對向量投影到行進方向軸，得 signedMeters。
  3. `distanceOnly`：方向未知 → 只依與我的直線距離。
- **路線投影**：預先算累計里程（haversine）；每人取「crossTrack 最近」的線段投影（同距離取較前面的線段），里程 = 線段起點累計 + t × 線段長。區域平面用等距圓柱近似（dx = Δlng·cos(lat₀)·R、dy = Δlat·R，弧度，R = 6,371,000 m；Δlng 跨換日線取短邊）。Stateless 最近投影：折返 / 自交路線上可能投影到另一側線段，前後僅供參考。
- **offRoute**：crossTrack > 80 m（對齊 `RouteProjectionConfig.maxCrossTrackMeters`）。仍給投影里程、列上標「偏離路線」；排序時排在所有未偏離者之後，同組內依里程降冪。自己也可能 offRoute（同樣規則）。
- **gap 正負**：正 = 前方、負 = 後方。route = 對方里程 − 我的里程；heading = signedMeters；distanceOnly = nil（另給 straightDistanceMeters）。自己 gap = 0。
- **排序**：route / heading 依 gap 降冪（自己 0 夾在中間）；distanceOnly 自己固定第一列，其餘依直線距離升冪。
- **tie-break**：先依 key 嚴格排序，再把「相鄰差 < 0.5 m」的連續項目串成同一並列群組（鏈式：A≈B、B≈C 即同組），群組內依暱稱字串序 → deviceId。名次為序位 1, 2, 3…（不跳號）。
- **輸入過濾**：非法座標 / 無座標者不進排名；同 deviceId 取第一筆；我不在名單或我無合法座標 → snapshot = nil。
- **新鮮度**：`updated_at` 距今 > 30 秒為過時（恰 30 秒不算），無時間戳視為過時；自己列恆不過時。過時者仍在排名內（整列灰化 + 「x 秒前更新」）。
- **前後最近**：nearestAhead = gap > 0 中最小者；nearestBehind = gap < 0 中絕對值最小者；gap == 0（並肩）依名次歸側，同 gap 取名次最接近我者。只考慮**未過時且未偏離路線**的隊友；**自己偏離路線時兩者皆 nil**（投影里程不可靠）；distanceOnly 兩者皆 nil；第一名無前方、最後一名無後方、只有自己兩者皆 nil。
- **我的行進方向**：① 自己速度樣本中，從最新往回找第一個與最新樣本距離 ≥ 15 m 的樣本，取其指向最新的方位；② 否則用 heading（0 ≤ h < 360，且 speed_kmh ≥ 3 才採信；優先取即時定位 lastFix 的 course/speed，30 秒內有效，否則用自己上傳的 heading/speed_kmh）；③ 皆無 → distanceOnly。自己樣本由即時定位餵入（10 m 粒度），隊友樣本由 positions 餵入。
- **路線來源**：僅跑步模式，取 `selectedFuelingPlanID` 對應計畫的 `gpxRoute`（`isUsable` 才用）。**公路車目前沒有 GPX 計畫選擇入口 → 無路線，走 heading 基準**。
- **snapshot 條件**：已注入運動模式且支援隊友追蹤（非龍舟）、雲端車隊、自己正在共享位置。自己座標用即時定位（myCoordinate）優先，否則用自己最後上傳的 position；自己的 hr / power 取自己 position 的值。非公路車模式 power 一律不帶入。

### 速度估算
- 樣本：positions 每次變動時餵入，樣本時間 = `updated_at`（缺則用現在時間）；同 device 同時間戳（或缺時間戳且座標未變）不重複餵入。從 positions 消失的 device 清掉樣本。
- 丟棄：座標非法；與上一個基準樣本時間差 ≤ 0（也不得早於跳點候選）。
- **異常跳點**：與上一個基準樣本的瞬時速度 > 上限（`SportMode.maxReasonableSpeedMps`：跑步 7.5、公路車 28 m/s，依當下模式）→ 丟棄、不更新基準，記為候選。下一個樣本若與候選一致（兩者間速度 ≤ 上限）→ 連續 2 個一致新位置成立：清掉舊歷史、以這 2 點為新基準。與候選不一致 → 以新樣本取代候選。期間若出現與舊基準一致的正常點 → 接受並清除候選。
- **平滑窗**：以最新樣本時間為窗尾往前 15 秒，取窗內最早樣本到最新樣本的 haversine 距離 / 時間差。**窗內跨度 < 4 秒時退回前一筆樣本，跨度上限 40 秒**（位置上傳約每 50 m 一筆，跑步 5'30"/km ≈ 16.5 秒一筆、或 30 秒心跳，相鄰樣本常 > 15 秒；不後備配速會長期「--」）。樣本 < 2、可用跨度 < 4 秒、或最新樣本距今 > 30 秒 → nil（顯示「--」）。
- 保留：每人只留最新樣本 60 秒內、最多 40 筆。
- 顯示：跑步配速 `5'33" /km`（速度 < 0.5 m/s 顯示「--」）；公路車 `28.4 km/h`（一位小數）；nil → 「--」。
- 前後距離文字：`前方 120 m` / `後方 80 m`；|gap| < 5 m → `就在旁邊`；≥ 1000 m 用 km 一位小數（沿用 `TeamDistance.formatDistance`，以四捨五入後公尺判斷）。distanceOnly 列顯示 `直線 120 m`；自己列顯示 `—`。

### 播報語意
- **設定**：`team_ranking_event_announce`（Bool，預設 false）、`team_ranking_interval_minutes`（Int 分鐘，0 = 關閉，未知值視為關閉）。兩者獨立。
- **定時內容**：`目前第 3 名，前方 120 公尺阿明，後方 80 公尺小華`；無前方 / 後方省略該段。距離取整公尺（最少 1），取整後 ≥ 1000 唸 `1.2 公里`。暱稱空白唸「隊友」。
  - 只有自己 → 不播（沒有比較對象，避免吵）。
  - distanceOnly → 不播（名次是距離序，唸「第 X 名」會誤導）。
- **名次變化**（每次 tick 餵 snapshot）：
  - 首次觀察只建立基準；snapshot 為 nil 時清除基準（之後再出現視為首次）。
  - 參與者 deviceId 集合改變（加入 / 離開 / 掉線回來）→ 只重置基準、不播。排序基準改變（例如 distanceOnly → heading）、偏離路線者集合改變（跨過 80 m 門檻名次瞬間跳動）同樣只重置。
  - distanceOnly：只更新基準、不觸發。
  - 名次變差 → `被超越了，目前第 X 名`＋（有前方最近者）`，前方 Y 公尺<暱稱>`；名次變好 → `名次上升，目前第 X 名`＋（有後方最近者）`，後方 Y 公尺<暱稱>`。
  - 冷卻 60 秒：冷卻內的變化不播但更新基準（不延後補播）。
  - 開關關閉：不播但照常更新基準（重新開啟不會因舊名次誤播）。
- **定時排程**：設定（或改間隔）時首次到期 = now + 間隔（不立即播）；到期時把下次推進到「> now 的下一個倍數」（錯過的不補播、不連發）；關閉永不到期。內容為 nil（單人 / distanceOnly / 無 snapshot）時不播，排程照常推進（不延後重試）。系統時鐘回撥超過一個間隔時重新起算。進出車隊、開始共享時以目前間隔重新起算（開始共享時已在 positions 的隊友重新 seed 速度樣本）。
- **驅動**：既有 2 秒 tick。排名播報放在藍牙判斷之前（不被藍牙狀態擋；掉隊判定條件不變）。只在雲端車隊時播（BLE-only 無位置資料）。同一 tick 事件與定時都成立時兩則都送（事件在前）。
- **優先序**：名次變化 medium、定時 low；進入場次的同一個優先佇列（`AnnouncementQueue`）：不打斷水站 / 補給 / 間歇 / 高心率（high）；high 可中斷它們；medium 可中斷 low；佇列中同級只留最新一則。
- **出口**：跑步 → `RunningSessionController.speakTeamRanking`，公路車 → `CyclingSessionController.speakTeamRanking`；**場次靜音時不播**（不繞過靜音）；龍舟不播。未注入出口時改用車隊控制器自己的動態壓低語音引擎。未開始場次時仍會經該模式場次的語音引擎播出（只看場次靜音）。

### UI
- 「誰在我旁邊」：`DSFont.displayScaled` 模式色距離 + `DSFont.title` 暱稱，兩行前方 / 後方；無該側顯示「前方無人」/「後方無人」（次要色）；只有自己顯示「目前只有你一人」；distanceOnly 顯示「方向未知，無法判斷前後」並列出最近（未過時）隊友直線距離；無 snapshot 顯示「開始共享位置後顯示排名」。每秒更新（TimelineView）。
- 排名表：表頭為排序基準（`依 GPX 路線里程排序` / `依我的行進方向估算前後（無路線）` / `方向未知，依直線距離排序`），表尾說明限制。自己列「我」+ 模式色 tonal 容器底與模式色字；過時列整列 tertiaryText；offRoute 列標「偏離路線」（warning）。
- 播報設定 section：Toggle「名次變化播報」、Picker「定時播報」，footer 說明內容範例、單人 / 方向未知不播、場次靜音不播、兩者獨立。

### 測試（`TeamRankingTests.swift`，51 個）
- 路線基準：投影里程排序與 gap 正負、投影 along / crossTrack、offRoute 排後且不算最近、路線不可用（單點 / 總長 0 / 非法點 / 不可用 GPX）與退回 heading / distanceOnly（含 NaN heading）。
- 方向基準：前後判定、東向行進軸投影、tie-break（暱稱 → deviceId、輸入順序無關、序位不跳號）；distanceOnly 依距離且前後 nil；我缺席 / 座標非法 → nil。
- 前後最近：最近者、跳過過時取次近、第一名無前方 / 最後一名無後方、單人皆 nil；速度帶入列。
- 新鮮度：恰 30 秒不過時、30.5 秒過時、自己列不過時。
- 速度：15 秒窗平滑、樣本不足 / 跨度 < 4 秒 nil、跳點丟棄且保留基準、連續 2 個一致新位置成為新基準、不一致候選被取代、公路車上限、最新樣本 > 30 秒 nil、非法座標 / 時間不遞增、保留上限（40 筆 / 60 秒）、forget / reset。
- 行進方向取值：位移優先、上傳 heading 需 ≥ 3 km/h、皆無 nil、非法 heading nil。
- 格式：配速 / 速度 / 「--」、gap 文字（含就在旁邊、km）。
- 播報文案：完整句、無前方、無後方、公里唸法（含 999.6 → 1.0 公里）、空暱稱、單人 / distanceOnly / nil 不播。
- 名次變化：首次不播、被超越內容、名次上升內容、冷卻內不播且不補播、參與者集合改變不播、關閉不播且重開不誤播、distanceOnly 不觸發、基準改變 / nil snapshot 重置。
- 定時：間隔 rawValue / label / seconds / 未知值、首次到期不立即播、跳過錯過不連發（含恰落倍數）、off 不到期、改間隔重算。
- 兩開關獨立：事件開 + 定時關只播事件（medium）；事件關 + 定時開只播定時（low）；內容 nil 時排程仍推進；reset 清基準並重新起算。
- 優先序：low 定時 / medium 事件遇 high 皆 `.wait` 且 medium 先於 low；high 可中斷 low 定時。
- 稀疏上傳速度後備（16.5 秒 / 30 秒一筆可用、跨度 > 40 秒 nil）、自己偏離路線時前後最近皆 nil、gap == 0 依名次歸側、偏離集合改變只重置不播、時鐘回撥重新起算。

### 待 Mac 驗證（本次在無 Xcode 的環境撰寫，**未編譯、未執行測試**）
- [ ] `xcodebuild build` 與 `TeamRankingTests`（51）全數通過；既有 `TeamTrackingTests` 不受影響。
- [ ] `positions` 加 `didSet` 後 `@Published` 行為正常（Realtime / 上傳 / 刷新皆會觸發樣本餵入）。
- [ ] 實機兩支以上：跑步選含 GPX 的補給計畫 → 表頭「依 GPX 路線里程排序」；不選 → 移動後「依我的行進方向估算前後」；靜止 → 「方向未知」。
- [ ] 公路車模式：速度顯示 km/h、顯示功率；跑步：配速、無功率。
- [ ] 名次變化 / 定時播報實際出聲，且不打斷補給 / 間歇播報；場次靜音時不出聲；關閉藍牙時排名播報仍運作。
- [ ] Dynamic Type 最大字級下「誰在我旁邊」大字不破版；深 / 淺色下自己列容器底與文字對比。
- [ ] 隊友 > 30 秒未更新時整列灰化、不出現在「誰在我旁邊」。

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

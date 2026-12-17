# Garmin Connect IQ 跑步水站補給 DataField（Forerunner 955）

本目錄包含專為 **Garmin Forerunner 955 (`fr955`)** 開發的 Connect IQ 跑步水站補給 DataField，與 iOS 端 `FuelingPlan.swift`、`AidStationAlertEngine.swift` 及 `GarminConfigCode.swift` 共用設定碼格式、CRC-8 校驗與預告狀態門檻。

> **編譯狀態聲明**：本程式碼是在未安裝 Connect IQ SDK 與 Xcode 的環境下撰寫，僅完成靜態語法檢查與 Python CRC-8 測試向量驗證，尚未實際以 `monkeyc` / `xcodebuild` 編譯或於實機執行。請依下列步驟在開發機完成建置與實機驗證。

---

## 一、專案結構

```text
garmin/
├── manifest.xml                          # fr955、datafield、minApiLevel=3.2.0、無額外高風險權限
├── monkey.jungle                         # Connect IQ 建置組態
├── README.md                             # 本說明文件
├── resources/
│   ├── drawables/
│   │   ├── drawables.xml                 # LauncherIcon 宣告
│   │   └── launcher_icon.png             # 40x40 RGBA PNG
│   ├── properties/properties.xml         # planCode（預設範例向量）與 enableAlert
│   ├── settings/settings.xml             # Garmin Connect App 設定介面（maxLength=180）
│   └── strings/strings.xml               # 預設英文介面文案
├── resources-zht/
│   └── strings/strings.xml               # 繁體中文設定文案（Garmin Connect App）
└── source/
    ├── AidStationApp.mc                  # AppBase 入口與 onSettingsChanged 即時重載
    ├── AidStationView.mc                 # DataField 主視圖：compute(info)、onUpdate(dc)、自適應版面、showAlert 降級
    ├── AidStationAlertView.mc            # WatchUi.DataFieldAlert 預告彈窗視圖
    ├── AidStationEngine.mc               # 狀態機（pending / preAlert / arriving / passed）與跨站切換
    ├── ConfigParser.mc                   # 設定碼解析、<=180 bytes 驗證與 CRC-8 檢查
    └── ConfigParserTest.mc               # (:test) 單元測試（與 iOS 共用相同測試向量）
```

---

## 二、設定碼格式與 CRC-8 規格

```text
v1|p200|2500:W|5000:GW|7500:W|10000:GWS|15000:GW#0B
```

| 欄位 | 說明 |
|---|---|
| `v1` | 協定版本（固定為 `v1`） |
| `p200` | 預告距離（公尺，整數；iOS 端正規化為 100–500m 步進 50m；Garmin 端接受 10–5000m） |
| `<公尺>:<動作>` | 以 `\|` 分隔，依距離遞增排序；公尺為正整數（`1..500000`） |
| 動作碼 | `G` = 能量膠（`gel`）、`W` = 補水（`water`）、`S` = 鹽錠（`salt`）、`B` = 能量棒（`bar`，對應 `FuelingAction.bar` 延伸碼） |
| `#XX` | **CRC-8** 尾碼：多項式 `0x07`、初始值 `0x00`、不反轉（MSB-first）、XOROut `0x00`，對 `#` 前全部 UTF-8 位元組計算，輸出 2 位大寫十六進位（不足補零，例 `0B`） |
| 長度限制 | 總長度 `<= 180 bytes` |
| 錯誤保護 | 超過 180 bytes、格式不符、未知動作碼、小寫 hex 或 CRC 錯誤皆安全顯示 `CFG ERR`，不閃退 |

### 跨平台驗證向量（iOS `GarminConfigCodeTests.swift` 與 Monkey C `ConfigParserTest.mc` 一致）

| 測試向量 | 長度 | CRC-8 |
|---|---|---|
| `123456789`（標準 CRC-8 檢核值） | — | `F4` |
| `v1\|p200\|2500:W\|5000:GW\|7500:W\|10000:GWS\|15000:GW#0B` | 51 bytes | `0B` |
| `v1\|p200\|5000:GW\|10000:GW\|15000:GW\|17500:WS#51`（iOS 國道馬半馬範本） | 45 bytes | `51` |
| `v1\|p300\|5000:GWSB#81`（四種動作全選） | 20 bytes | `81` |

### 狀態機門檻（與 iOS `AidStationAlertEngine.swift` 一致）

令 `remain = station.distanceMeters - info.elapsedDistance`，`arriving = min(50, preAlert * 0.25)`，`passed = -50`：

- `remain > preAlert`：`pending`（一般顯示）
- `arriving < remain <= preAlert`：`preAlert`（高對比反白 + 嘗試觸發 `DataField.showAlert`）
- `-50 <= remain <= arriving`：`arriving`（黃底黑字 + 紅框高對比提示；若由 `pending` 直接跳入且 `remain > 0` 補發一次提醒）
- `remain < -50`：`passed`（自動切換至下一水站；全部過站顯示 `DONE` / `AID DONE`）

---

## 三、建置步驟（Connect IQ SDK）

### 前置環境（macOS / Linux / Windows）

1. 安裝 [Garmin Connect IQ SDK Manager](https://developer.garmin.com/connect-iq/sdk/)。
2. 於 SDK Manager 下載最新 **Connect IQ SDK**（建議 6.4+ / 7.x+）以及裝置檔 **Forerunner 955 (`fr955`)**。
3. 確認 `monkeyc`、`monkeydo`、`connectiq` 已加入 `PATH`（或安裝 VS Code 擴充套件 **Monkey C**）。
4. 產生開發者金鑰（4096-bit RSA DER）：
   ```bash
   openssl genrsa -out developer_key.pem 4096
   openssl pkcs8 -topk8 -inform PEM -outform DER -in developer_key.pem -out developer_key.der -nocrypt
   ```
   > 請勿將 `developer_key.pem` / `developer_key.der` 提交進 Git。

### 編譯為 `.prg`（模擬器與側載用）

```bash
cd garmin
mkdir -p bin
monkeyc \
  -d fr955 \
  -f monkey.jungle \
  -o bin/AidStation.prg \
  -y /path/to/developer_key.der \
  -l 2
```

### 執行模擬器與 Monkey C 單元測試

```bash
# 1. 啟動模擬器
connectiq &

# 2. 編譯並執行 (:test) 單元測試
monkeyc \
  -d fr955 \
  -f monkey.jungle \
  -o bin/AidStationTest.prg \
  -y /path/to/developer_key.der \
  --unit-test
monkeydo bin/AidStationTest.prg fr955 -t

# 3. 載入模擬器檢視 DataField 畫面
monkeydo bin/AidStation.prg fr955
```

模擬器內可透過 **Simulation > FIT Data > Simulate Data**（或匯入實際跑步 `.fit` 檔）測試 `elapsedDistance` 前進、預告反白、跨站切換、多欄位尺寸（**Data Fields > Layout**）與 **File > Edit Persistent Storage > Edit Application.Properties Data** 即時測試各種設定碼。

### 匯出 `.iq`（供 Connect IQ Store Beta App 通道）

```bash
monkeyc \
  -e \
  -f monkey.jungle \
  -o bin/AidStation.iq \
  -y /path/to/developer_key.der \
  -r
```

---

## 四、側載到 Forerunner 955（OpenMTP / Beta 通道）

Garmin Forerunner 955 使用 **MTP（Media Transfer Protocol）** 協定，macOS 需使用 **OpenMTP** 傳輸檔案。

### 方式 A：OpenMTP 側載 `.prg`（快速開發驗證）

1. 以 USB 傳輸線將 Forerunner 955 連接 Mac，並啟動 **OpenMTP**（若已開啟 Garmin Express 請先完全關閉，以免搶佔 MTP 裝置）。
2. 將編譯好的 `garmin/bin/AidStation.prg` 複製到手錶資料夾：`GARMIN/APPS/`。
3. 安全中斷連線並拔除 USB。
4. 在手錶上進入：**跑步 > 選項（長按 UP）> 跑步設定 > 資料畫面 > 編輯資料欄位 > Connect IQ 欄位 > Aid Station**。

> **重要限制**：純側載 `.prg` **無法**在手機端 Garmin Connect App 中編輯 `settings.xml`！
> 若要於側載模式修改 `planCode`，可選擇：
> 1. 暫時修改 `resources/properties/properties.xml` 的預設值後重新編譯 `.prg`；或
> 2. 在 Connect IQ 模擬器中以 `Edit Application.Properties Data` 寫入設定，將模擬器產生的 `.SET` 檔透過 OpenMTP 複製到手錶 `GARMIN/APPS/SETTINGS/`；或
> 3. 使用下方 **方式 B（Connect IQ Store Beta App）**，即可直接使用 Garmin Connect App 貼上設定碼。

### 方式 B：Connect IQ Store Beta App 通道（建議賽事正式使用）

1. 登入 [Garmin Connect IQ Developer Dashboard](https://apps.garmin.com/developer/dashboard)。
2. 上傳 `bin/AidStation.iq` 並勾選 **Mark as Beta App**（Beta App 不會公開上架，僅開發者本人帳號可見且免審核）。
3. 若為正式上傳，建議先替 `manifest.xml` 內的 `id` 換成個人專用 32 碼 hex UUID。
4. 在手機 **Connect IQ Store App** 搜尋／安裝自己的 Beta App 並同步至 Forerunner 955。
5. 即可隨時透過手機 **Connect IQ App / Garmin Connect App** 修改設定碼並即時同步（觸發 `onSettingsChanged()`）。

---

## 五、設定碼貼入步驟（iOS App -> Garmin）

1. 開啟 iOS 端「龍舟儀表板」App，切換至**跑步模式**，進入**賽事補給與水站**並點選目標補給計畫。
2. 滑動至畫面下方 **「Garmin 手錶設定碼」** 區塊，點選 **「複製 Garmin 設定碼」**（確認位元組數 `<= 180 bytes`）。
3. 開啟手機端 **Connect IQ Store App**（或 **Garmin Connect App**）> 我的裝置 > **Forerunner 955** > 我的資料欄位 > **跑步水站補給（Aid Station）** > **設定**。
4. 在 **「補給計畫設定碼（Fueling Plan Code）」** 欄位貼上設定碼，確認無多餘字元後點選 **儲存**。
5. 等待手錶同步完成，在跑步待機畫面檢視 DataField：
   - 正常：顯示第一站距離（例 `2.50km`）與動作（例 `H2O` / `GEL+H2O`）。
   - 異常：若顯示紅字 **`CFG ERR`**，代表貼上過程截斷、超過 180 bytes 或 CRC-8 校驗失敗，請重新複製完整字串（需含結尾 `#XX`）。

---

## 六、待實機驗證清單（實機 Spike 與驗收）

### 1. `DataField.showAlert` 實機 Spike（高優先）
- [ ] **API 支援與觸發時機**：確認 FR955 實機韌體上，於 `compute(info)` 且 `timerState == TIMER_STATE_ON` 進入 `preAlert` 時，`WatchUi.DataField.showAlert(new AidStationAlertView(...))` 是否正常跳出彈窗。
- [ ] **跨頁提醒能力**：將手錶切到**不包含**本 DataField 的其他跑步資料頁，驗證抵達預告距離時 `showAlert` 是否仍能跳出覆蓋提醒。
- [ ] **提示音與震動**：確認 FR955 系統是否會自動為 `DataFieldAlert` 搭配震動／提示音（DataField 無法直接呼叫 `Toybox.Attention`）。
- [ ] **彈窗停留與干擾度**：確認彈窗停留時間是否過短或過長、是否支援按鍵快速關閉，以及跑步中是否會過度遮擋主配速畫面；如不適用可將設定項 `enableAlert` 關閉，單純使用欄位高對比反白。
- [ ] **安全降級驗證**：若裝置／韌體不支援 `DataFieldAlert` / `showAlert`，確認設定 `_alertDegraded = true` 永久降級；若單次呼叫 `showAlert` 拋出暫時性例外，確認捕獲例外不閃退、當次仍以欄位反白提醒且不永久關閉後續站點彈窗。

### 2. 記憶體與效能
- [ ] 在模擬器 **View Memory** 與實機長距離測試中，量測常駐與峰值記憶體（FR955 DataField 記憶體上限相對寬鬆，仍應確認遠低於配額且無持續成長）。
- [ ] 測試接近 **180 bytes** 上限的多水站設定碼（例如 18–20 站）解析與 `onSettingsChanged()` 反覆重載，確認無 Out of Memory 或卡頓。
- [ ] 確認每秒 `compute(info)` 與 `onUpdate(dc)` 不會造成明顯掉幀或電池異常耗電。

### 3. 畫面排版與日光可讀性
- [ ] 於 FR955 測試 **1 欄 / 2 欄 / 3 欄 / 4 欄 / 6 欄** 與上下弧形邊緣欄位（驗證 `getObscurityFlags()` 避讓與字型自動縮放，文字不裁切）。
- [ ] 測試系統**黑底**與**白底**資料頁主題，驗證 `pending`（跟隨主題）、`preAlert`（高對比反白）、`arriving`（黃底黑字紅框）、`DONE`（全部過站）與 `CFG ERR` 在戶外強光 MIP 螢幕下的辨識度。
- [ ] 確認數字採 `FONT_NUMBER_*`、單位 `m`/`km` 採文字字型繪製時對齊美觀且無缺字。
- [ ] 測試 `onTimerReset()`：放棄或存檔後重新開始一場跑步，確認所有水站正確重置回第一站。

### 4. iOS 端編譯與單元測試
- [ ] 在裝有 Xcode 的 Mac 上開啟 `boatDashboard/boatDashboard.xcodeproj`，確認 `GarminConfigCode.swift` 與 `GarminConfigCodeTests.swift` 編譯通過且不影響既有 target 設定。
- [ ] 執行 `GarminConfigCodeTests`（驗證標準向量 `123456789 -> F4`、範例向量 `#0B`、國道馬範本 `#51`、邊界與超長拒絕），並與 Monkey C `ConfigParserTest.mc` 結果交叉比對。
- [ ] 於 iOS 實機打開補給計畫編輯頁，驗證「複製 Garmin 設定碼」按鈕複製至剪貼簿後可直接貼入 Garmin Connect App。

### 5. GPS 誤差與賽事使用聲明（重要）
> **GPS 累積誤差聲明**：Garmin DataField 只能讀取手錶原生運動紀錄提供的 `Activity.Info.elapsedDistance`，**不具備** iOS 端的手動里程牌校正（Calibration）功能。在高架橋（如國道馬）、隧道、高樓群或折返點等環境下，手錶 GPS 里程可能與大會實體里程牌存在數十至數百公尺的累積偏差，進而導致水站預告提早或延後觸發。
>
> - 本 DataField 僅作為補給節奏輔助提醒，**水站實際位置一律以大會最新正式公告手冊與賽道現場實體里程牌為準**。
> - 建議於實機以「一般路跑 + 高架橋路段」實測手錶 GPS 偏差幅度，必要時於賽前將 `preAlert` 調大（如 `250m`–`300m`）以預留緩衝時間。

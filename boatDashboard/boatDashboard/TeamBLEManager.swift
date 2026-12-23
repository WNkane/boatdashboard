import Foundation
import CoreBluetooth
import Combine

// MARK: - 車隊 BLE 近距離偵測
//
// 每支手機同時：
// - Peripheral：廣播 service UUID = TeamCodeHash(代碼)，local name = "BF" + 裝置短 ID。
// - Central：只掃描同一 service UUID（AllowDuplicates，持續回報 RSSI）。
//
// ⚠️ 前景限定設計：
// - iOS App 進背景後，廣播的 service UUID 會被移入「overflow area」，local name 不再廣播；
//   只有「明確指定該 UUID 掃描」的 iOS 前景 central 才可能看到，且頻率大幅下降。
// - 背景掃描會合併重複封包（AllowDuplicates 失效），RSSI 更新變得稀疏，18 秒確認窗會誤報。
// - 因此本功能只在 App 前景（騎乘時螢幕常亮 / 儀表板畫面）保證行為；背景掉隊偵測列為待決策事項。
//
// 裝置識別：
// - CBPeripheral.identifier 是「接收端」為對方產生的 UUID，且 iOS 會週期性輪替 BLE 私有位址，
//   未連線的 iOS 廣播者可能在輪替後以新 identifier 出現 → 舊 identifier「消失」造成誤報。
// - 因此優先使用 local name 中的短 ID 作為 deviceKey（前景廣播可取得），取不到才退回 identifier。
//
// 權限：沿用專案既有 NSBluetoothAlwaysUsageDescription（文案目前只提心率裝置，建議補上「車隊近距離偵測」用途）。

/// 藍牙狀態（UI 顯示用）
enum TeamBLEState: Equatable {
    case idle
    case unknown
    case resetting
    case unsupported
    case unauthorized
    case poweredOff
    case poweredOn

    var description: String {
        switch self {
        case .idle:         return "藍牙近距離偵測未啟動"
        case .unknown:      return "藍牙狀態確認中…"
        case .resetting:    return "藍牙重新啟動中…"
        case .unsupported:  return "此裝置不支援藍牙近距離偵測（模擬器或硬體不支援）"
        case .unauthorized: return "未授權藍牙：請至「設定 > 隱私權與安全性 > 藍牙」允許本 App"
        case .poweredOff:   return "藍牙已關閉：請至控制中心開啟藍牙"
        case .poweredOn:    return "藍牙近距離偵測中（需保持 App 在前景）"
        }
    }

    var isWorking: Bool { self == .poweredOn }

    init(_ state: CBManagerState) {
        switch state {
        case .unknown:      self = .unknown
        case .resetting:    self = .resetting
        case .unsupported:  self = .unsupported
        case .unauthorized: self = .unauthorized
        case .poweredOff:   self = .poweredOff
        case .poweredOn:    self = .poweredOn
        @unknown default:   self = .unknown
        }
    }
}

/// 一次 BLE 掃描結果
struct TeamBLESighting: Equatable {
    /// 掉隊判定用 key：短 ID（"id:XXXXXX"）優先，否則 peripheral identifier
    var deviceKey: String
    var shortID: String?
    var peripheralID: String
    var rssi: Int
    var at: Date
}

final class TeamBLEManager: NSObject, ObservableObject {

    @Published private(set) var bluetoothState: TeamBLEState = .idle
    @Published private(set) var isActive = false

    /// 每次收到廣播都呼叫（不節流；由 DropDetectionEngine 處理）。主執行緒呼叫。
    var onSighting: ((TeamBLESighting) -> Void)?

    private var central: CBCentralManager?
    private var peripheral: CBPeripheralManager?
    private var serviceUUID: CBUUID?
    private var localName: String = ""
    private var ownShortID: String = ""
    private var serviceAdded = false
    /// peripheral identifier → 短 ID 快取。
    /// 同一裝置的封包不一定都帶 local name（例如掃描回應 / 部分廣播封包只有 service UUID），
    /// 若缺 name 就退回 identifier，同一隊友會分裂成兩個 deviceKey：
    /// 「id:XXXX」那把 key 收不到更新而誤報掉隊。曾解析到短 ID 的 identifier 一律沿用快取。
    /// `stop()` 清空（換隊或停止後 identifier 對應不再可信）。
    private var shortIDCache: [String: String] = [:]

    static func deviceKey(shortID: String?, peripheralID: String) -> String {
        if let shortID { return "id:" + shortID }
        return peripheralID
    }

    /// 決定此封包的短 ID：有 local name 則解析並寫入快取；缺 name 時查快取（純函式，可測）
    static func resolveShortID(localName: String?, peripheralID: String,
                               cache: inout [String: String]) -> String? {
        if let parsed = TeamDeviceID.shortID(fromLocalName: localName) {
            cache[peripheralID] = parsed
            return parsed
        }
        return cache[peripheralID]
    }

    /// 開始廣播＋掃描。`deviceId` 用於 local name 短 ID。
    func start(code: String, deviceId: String) {
        stop()
        guard TeamCode.isValid(code) else { return }
        serviceUUID = CBUUID(string: TeamCodeHash.uuidString(for: code))
        localName = TeamDeviceID.localName(for: deviceId)
        ownShortID = TeamDeviceID.shortID(deviceId)
        isActive = true

        #if targetEnvironment(simulator)
        // 模擬器沒有藍牙硬體：不建立 manager，直接標示不支援
        bluetoothState = .unsupported
        #else
        bluetoothState = .unknown
        let options: [String: Any] = [CBCentralManagerOptionShowPowerAlertKey: false]
        // 建立 manager 會觸發藍牙權限詢問；delegate 於主執行緒回呼
        central = CBCentralManager(delegate: self, queue: nil, options: options)
        peripheral = CBPeripheralManager(delegate: self, queue: nil,
                                         options: [CBPeripheralManagerOptionShowPowerAlertKey: false])
        #endif
    }

    func stop() {
        if let central, central.state == .poweredOn { central.stopScan() }
        if let peripheral, peripheral.state == .poweredOn {
            peripheral.stopAdvertising()
            peripheral.removeAllServices()
        }
        central?.delegate = nil
        peripheral?.delegate = nil
        central = nil
        peripheral = nil
        serviceUUID = nil
        serviceAdded = false
        shortIDCache = [:]
        isActive = false
        bluetoothState = .idle
    }

    // MARK: Private

    private func updateState() {
        // 兩個 manager 取較差者顯示
        let states = [central?.state, peripheral?.state].compactMap { $0 }.map(TeamBLEState.init)
        if states.isEmpty { return }
        let priority: [TeamBLEState] = [.unsupported, .unauthorized, .poweredOff, .resetting, .unknown, .poweredOn]
        bluetoothState = priority.first(where: { states.contains($0) }) ?? .unknown
    }

    private func startScanning() {
        guard let central, central.state == .poweredOn, let serviceUUID else { return }
        central.scanForPeripherals(withServices: [serviceUUID],
                                   options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
    }

    private func startAdvertising() {
        guard let peripheral, peripheral.state == .poweredOn, let serviceUUID else { return }
        if !serviceAdded {
            peripheral.add(CBMutableService(type: serviceUUID, primary: true))
            serviceAdded = true
            return  // 於 didAdd 後開始廣播
        }
        guard !peripheral.isAdvertising else { return }
        peripheral.startAdvertising([
            CBAdvertisementDataServiceUUIDsKey: [serviceUUID],
            CBAdvertisementDataLocalNameKey: localName,
        ])
    }
}

// MARK: - CBCentralManagerDelegate

extension TeamBLEManager: CBCentralManagerDelegate {
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        updateState()
        if central.state == .poweredOn { startScanning() }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        let name = advertisementData[CBAdvertisementDataLocalNameKey] as? String
        let peripheralID = peripheral.identifier.uuidString
        let shortID = Self.resolveShortID(localName: name, peripheralID: peripheralID, cache: &shortIDCache)
        if let shortID, shortID == ownShortID { return }  // 自己（理論上 iOS 不會掃到自己，保險）
        let sighting = TeamBLESighting(
            deviceKey: Self.deviceKey(shortID: shortID, peripheralID: peripheralID),
            shortID: shortID,
            peripheralID: peripheralID,
            rssi: RSSI.intValue,
            at: Date()
        )
        // 附近清單（UI）由控制器依同一 RSSI 門檻維護，弱訊號不納入
        onSighting?(sighting)
    }
}

// MARK: - CBPeripheralManagerDelegate

extension TeamBLEManager: CBPeripheralManagerDelegate {
    func peripheralManagerDidUpdateState(_ peripheral: CBPeripheralManager) {
        updateState()
        if peripheral.state == .poweredOn {
            startAdvertising()
        } else {
            // 藍牙關閉後 service 會被系統移除，重新開啟時需重新加入
            serviceAdded = false
        }
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, didAdd service: CBService, error: Error?) {
        if error != nil {
            serviceAdded = false
            return
        }
        startAdvertising()
    }

    func peripheralManagerDidStartAdvertising(_ peripheral: CBPeripheralManager, error: Error?) {
        // 廣播失敗（例如系統資源不足）不閃退；狀態列仍顯示藍牙狀態，掃描端照常運作
    }
}

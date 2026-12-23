import Combine
import CoreBluetooth
import Foundation

// MARK: - 室內測功儀：BLE FTMS (0x1826) Rower Data (0x2AD1)
//
// 純解析邏輯（`ErgFTMSData` / `ErgFTMSParser`）不依賴 CoreBluetooth，可完整單元測試；
// `ErgFTMSManager` 比照 `BluetoothPowerManager` 負責掃描、連線、訂閱通知與 3 秒斷線重連。

/// FTMS Rower Data（0x2AD1）解析結果（全 Optional，依 flags 決定欄位是否存在）
struct ErgFTMSData: Equatable {
    var strokeRateSPM: Double?
    var strokeCount: Int?
    var averageStrokeRateSPM: Double?
    var totalDistanceMeters: Double?
    var instantaneousPaceSecPer500m: Double?
    var averagePaceSecPer500m: Double?
    var instantaneousPowerWatts: Int?
    var averagePowerWatts: Int?
    var resistanceLevel: Double?
    var totalEnergyKcal: Int?
    var energyPerHourKcal: Int?
    var energyPerMinuteKcal: Int?
    var heartRateBpm: Int?
    var metabolicEquivalent: Double?
    var elapsedSec: Int?
    var remainingSec: Int?

    init(strokeRateSPM: Double? = nil,
         strokeCount: Int? = nil,
         averageStrokeRateSPM: Double? = nil,
         totalDistanceMeters: Double? = nil,
         instantaneousPaceSecPer500m: Double? = nil,
         averagePaceSecPer500m: Double? = nil,
         instantaneousPowerWatts: Int? = nil,
         averagePowerWatts: Int? = nil,
         resistanceLevel: Double? = nil,
         totalEnergyKcal: Int? = nil,
         energyPerHourKcal: Int? = nil,
         energyPerMinuteKcal: Int? = nil,
         heartRateBpm: Int? = nil,
         metabolicEquivalent: Double? = nil,
         elapsedSec: Int? = nil,
         remainingSec: Int? = nil) {
        self.strokeRateSPM               = strokeRateSPM
        self.strokeCount                 = strokeCount
        self.averageStrokeRateSPM        = averageStrokeRateSPM
        self.totalDistanceMeters         = totalDistanceMeters
        self.instantaneousPaceSecPer500m = instantaneousPaceSecPer500m
        self.averagePaceSecPer500m       = averagePaceSecPer500m
        self.instantaneousPowerWatts     = instantaneousPowerWatts
        self.averagePowerWatts           = averagePowerWatts
        self.resistanceLevel             = resistanceLevel
        self.totalEnergyKcal             = totalEnergyKcal
        self.energyPerHourKcal           = energyPerHourKcal
        self.energyPerMinuteKcal         = energyPerMinuteKcal
        self.heartRateBpm                = heartRateBpm
        self.metabolicEquivalent         = metabolicEquivalent
        self.elapsedSec                  = elapsedSec
        self.remainingSec                = remainingSec
    }
}

// MARK: - Rower Data Parser (0x2AD1)

/// Bluetooth SIG FTMS Rower Data（0x2AD1，小端序）解析器。
///
/// Flags（UINT16 LE）：
/// - bit 0 == 0：More Data = 0 → Stroke Rate (UINT8, 0.5 spm) + Stroke Count (UINT16)
/// - bit 1 == 1：Average Stroke Rate (UINT8, 0.5 spm)
/// - bit 2 == 1：Total Distance (UINT24, m)
/// - bit 3 == 1：Instantaneous Pace (UINT16, s/500m)
/// - bit 4 == 1：Average Pace (UINT16, s/500m)
/// - bit 5 == 1：Instantaneous Power (SINT16, W)
/// - bit 6 == 1：Average Power (SINT16, W)
/// - bit 7 == 1：Resistance Level (UINT8, 0.1；依專案規格解析)
/// - bit 8 == 1：Expended Energy → Total (UINT16) + Per Hour (UINT16) + Per Minute (UINT8)
/// - bit 9 == 1：Heart Rate (UINT8, bpm)
/// - bit 10 == 1：Metabolic Equivalent (UINT8, 0.1)
/// - bit 11 == 1：Elapsed Time (UINT16, s)
/// - bit 12 == 1：Remaining Time (UINT16, s)
///
/// 任一宣告存在欄位遭截斷時整包回傳 nil；結尾多餘位元組予以容忍。
enum ErgFTMSParser {

    enum Flag {
        static let moreData: UInt16                    = 1 << 0
        static let averageStrokeRatePresent: UInt16    = 1 << 1
        static let totalDistancePresent: UInt16        = 1 << 2
        static let instantaneousPacePresent: UInt16    = 1 << 3
        static let averagePacePresent: UInt16          = 1 << 4
        static let instantaneousPowerPresent: UInt16   = 1 << 5
        static let averagePowerPresent: UInt16         = 1 << 6
        static let resistanceLevelPresent: UInt16      = 1 << 7
        static let expendedEnergyPresent: UInt16       = 1 << 8
        static let heartRatePresent: UInt16            = 1 << 9
        static let metabolicEquivalentPresent: UInt16  = 1 << 10
        static let elapsedTimePresent: UInt16          = 1 << 11
        static let remainingTimePresent: UInt16        = 1 << 12
    }

    static func parse(_ data: Data) -> ErgFTMSData? {
        var reader = FTMSByteReader(data)
        guard let flags = reader.uint16() else { return nil }

        var result = ErgFTMSData()

        // bit 0 == 0 代表有 Stroke Rate + Stroke Count
        if (flags & Flag.moreData) == 0 {
            guard let rawRate = reader.uint8(), let rawCount = reader.uint16() else { return nil }
            result.strokeRateSPM = Double(rawRate) * 0.5
            result.strokeCount   = Int(rawCount)
        }

        if (flags & Flag.averageStrokeRatePresent) != 0 {
            guard let raw = reader.uint8() else { return nil }
            result.averageStrokeRateSPM = Double(raw) * 0.5
        }

        if (flags & Flag.totalDistancePresent) != 0 {
            guard let raw = reader.uint24() else { return nil }
            result.totalDistanceMeters = Double(raw)
        }

        if (flags & Flag.instantaneousPacePresent) != 0 {
            guard let raw = reader.uint16() else { return nil }
            result.instantaneousPaceSecPer500m = Double(raw)
        }

        if (flags & Flag.averagePacePresent) != 0 {
            guard let raw = reader.uint16() else { return nil }
            result.averagePaceSecPer500m = Double(raw)
        }

        if (flags & Flag.instantaneousPowerPresent) != 0 {
            guard let raw = reader.int16() else { return nil }
            result.instantaneousPowerWatts = Int(raw)
        }

        if (flags & Flag.averagePowerPresent) != 0 {
            guard let raw = reader.int16() else { return nil }
            result.averagePowerWatts = Int(raw)
        }

        if (flags & Flag.resistanceLevelPresent) != 0 {
            guard let raw = reader.uint8() else { return nil }
            result.resistanceLevel = Double(raw) * 0.1
        }

        if (flags & Flag.expendedEnergyPresent) != 0 {
            guard let total = reader.uint16(),
                  let perHour = reader.uint16(),
                  let perMinute = reader.uint8() else { return nil }
            result.totalEnergyKcal     = Int(total)
            result.energyPerHourKcal   = Int(perHour)
            result.energyPerMinuteKcal = Int(perMinute)
        }

        if (flags & Flag.heartRatePresent) != 0 {
            guard let raw = reader.uint8() else { return nil }
            result.heartRateBpm = Int(raw)
        }

        if (flags & Flag.metabolicEquivalentPresent) != 0 {
            guard let raw = reader.uint8() else { return nil }
            result.metabolicEquivalent = Double(raw) * 0.1
        }

        if (flags & Flag.elapsedTimePresent) != 0 {
            guard let raw = reader.uint16() else { return nil }
            result.elapsedSec = Int(raw)
        }

        if (flags & Flag.remainingTimePresent) != 0 {
            guard let raw = reader.uint16() else { return nil }
            result.remainingSec = Int(raw)
        }

        return result
    }
}

/// FTMS 專用小端序位元組讀取器（含 uint24；越界回 nil 且不前進）
private struct FTMSByteReader {
    private let bytes: [UInt8]
    private(set) var offset: Int = 0

    init(_ data: Data) {
        self.bytes = [UInt8](data)
    }

    var remaining: Int { bytes.count - offset }

    mutating func uint8() -> UInt8? {
        guard remaining >= 1 else { return nil }
        defer { offset += 1 }
        return bytes[offset]
    }

    mutating func uint16() -> UInt16? {
        guard remaining >= 2 else { return nil }
        defer { offset += 2 }
        return UInt16(bytes[offset]) | (UInt16(bytes[offset + 1]) << 8)
    }

    mutating func int16() -> Int16? {
        uint16().map { Int16(bitPattern: $0) }
    }

    mutating func uint24() -> UInt32? {
        guard remaining >= 3 else { return nil }
        defer { offset += 3 }
        return UInt32(bytes[offset])
            | (UInt32(bytes[offset + 1]) << 8)
            | (UInt32(bytes[offset + 2]) << 16)
    }
}

// MARK: - BLE FTMS Manager

/// BLE FTMS 測功儀連線管理員（比照 `BluetoothPowerManager`）：
/// - Service: `0x1826`（Fitness Machine）
/// - Characteristic: `0x2AD1`（Rower Data, notify）
/// - 延遲初始化 `CBCentralManager`（首次呼叫 `startScanning()` 才建立），避免無 BLE 測功儀使用者一進頁就跳藍牙權限提示。
/// - 斷線後 3 秒自動重連已連線目標裝置；手動 `stop()` 會取消重連並斷線。
/// - 執行緒：CBCentralManager 指定 main queue，所有狀態僅於主執行緒讀寫。
final class ErgFTMSManager: NSObject, ObservableObject {

    static let ftmsServiceUUID = CBUUID(string: "1826")
    static let rowerDataUUID   = CBUUID(string: "2AD1")

    static let scanTimeoutSec: TimeInterval    = 15
    static let reconnectDelaySec: TimeInterval = 3

    @Published private(set) var stateLabel: String = "未連接"
    @Published private(set) var isConnected: Bool = false
    @Published private(set) var deviceName: String? = nil
    @Published private(set) var isScanning: Bool = false

    /// 收到有效 0x2AD1 封包時於主執行緒回呼
    var onData: ((ErgFTMSData) -> Void)?

    private var centralManager: CBCentralManager?
    /// 目前目標裝置；所有 delegate 回呼以此做身份守衛，忽略舊裝置遲到事件
    private var connectedPeripheral: CBPeripheral?
    private var pendingScan = false
    private var scanTimeoutWorkItem: DispatchWorkItem?
    private var reconnectWorkItem: DispatchWorkItem?

    override init() {
        super.init()
    }

    deinit {
        scanTimeoutWorkItem?.cancel()
        reconnectWorkItem?.cancel()
        connectedPeripheral?.delegate = nil
        centralManager?.delegate = nil
    }

    // MARK: - Public API

    /// 開始掃描 FTMS（0x1826）測功儀，發現後自動連線並訂閱 Rower Data（0x2AD1）
    func startScanning() {
        cancelPendingReconnect()
        if centralManager == nil {
            pendingScan = true
            stateLabel = "藍牙初始化中…"
            centralManager = CBCentralManager(delegate: self, queue: .main)
            return
        }
        guard let central = centralManager else { return }
        switch central.state {
        case .poweredOn:
            beginScan(with: central)
        case .unknown, .resetting:
            pendingScan = true
            stateLabel = "藍牙初始化中…"
        case .poweredOff:
            pendingScan = false
            stateLabel = "藍牙已關閉"
        case .unauthorized:
            pendingScan = false
            stateLabel = "未授權藍牙權限"
        case .unsupported:
            pendingScan = false
            stateLabel = "此裝置不支援藍牙"
        @unknown default:
            pendingScan = false
            stateLabel = "藍牙不可用"
        }
    }

    /// 停止掃描、取消自動重連並斷開目前測功儀連線
    func stop() {
        pendingScan = false
        cancelScanTimeout()
        cancelPendingReconnect()
        isScanning = false

        if let central = centralManager, central.state == .poweredOn {
            central.stopScan()
        }

        // 先清除目標再取消連線：didDisconnectPeripheral 經身份守衛後不會觸發重連
        let old = connectedPeripheral
        connectedPeripheral = nil
        if let old {
            old.delegate = nil
            if let central = centralManager, central.state == .poweredOn {
                central.cancelPeripheralConnection(old)
            }
        }

        isConnected = false
        deviceName = nil
        stateLabel = "未連接"
    }

    // MARK: - Private Helpers

    private func beginScan(with central: CBCentralManager) {
        pendingScan = false
        cancelScanTimeout()
        isScanning = true
        stateLabel = "掃描 FTMS 測功儀中…"
        central.scanForPeripherals(
            withServices: [Self.ftmsServiceUUID],
            options: [CBCentralManagerScanOptionAllowDuplicatesKey: false]
        )
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.isScanning else { return }
            self.stopScanOnly()
            if !self.isConnected && self.connectedPeripheral == nil {
                self.stateLabel = "未找到 FTMS 測功儀"
            }
        }
        scanTimeoutWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.scanTimeoutSec, execute: work)
    }

    private func stopScanOnly() {
        cancelScanTimeout()
        isScanning = false
        if let central = centralManager, central.state == .poweredOn {
            central.stopScan()
        }
    }

    private func isCurrent(_ peripheral: CBPeripheral) -> Bool {
        connectedPeripheral?.identifier == peripheral.identifier
    }

    private func cancelScanTimeout() {
        scanTimeoutWorkItem?.cancel()
        scanTimeoutWorkItem = nil
    }

    private func cancelPendingReconnect() {
        reconnectWorkItem?.cancel()
        reconnectWorkItem = nil
    }

    private func scheduleReconnect(to peripheral: CBPeripheral) {
        cancelPendingReconnect()
        let targetID = peripheral.identifier
        let work = DispatchWorkItem { [weak self] in
            guard let self,
                  let central = self.centralManager,
                  central.state == .poweredOn,
                  let p = self.connectedPeripheral,
                  p.identifier == targetID else { return }
            self.reconnectWorkItem = nil
            self.stateLabel = "重連中…"
            central.connect(p, options: nil)
        }
        reconnectWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.reconnectDelaySec, execute: work)
    }
}

// MARK: - CBCentralManagerDelegate

extension ErgFTMSManager: CBCentralManagerDelegate {

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        switch central.state {
        case .poweredOn:
            if pendingScan {
                beginScan(with: central)
            } else if let p = connectedPeripheral, !isConnected {
                stateLabel = "重連中…"
                central.connect(p, options: nil)
            } else if !isConnected {
                stateLabel = "未連接"
            }
        case .poweredOff:
            pendingScan = false
            cancelScanTimeout()
            cancelPendingReconnect()
            isScanning = false
            isConnected = false
            stateLabel = "藍牙已關閉"
        case .unauthorized:
            pendingScan = false
            cancelScanTimeout()
            cancelPendingReconnect()
            isScanning = false
            isConnected = false
            stateLabel = "未授權藍牙權限"
        case .unsupported:
            pendingScan = false
            cancelScanTimeout()
            cancelPendingReconnect()
            isScanning = false
            isConnected = false
            stateLabel = "此裝置不支援藍牙"
        case .resetting:
            cancelScanTimeout()
            cancelPendingReconnect()
            isScanning = false
            isConnected = false
            stateLabel = "藍牙重置中…"
        case .unknown:
            break
        @unknown default:
            break
        }
    }

    func centralManager(_ central: CBCentralManager,
                        didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any],
                        rssi RSSI: NSNumber) {
        guard isScanning else { return }
        stopScanOnly()
        cancelPendingReconnect()

        let old = connectedPeripheral
        connectedPeripheral = peripheral
        if let old, old.identifier != peripheral.identifier {
            old.delegate = nil
            central.cancelPeripheralConnection(old)
        }

        isConnected = false
        deviceName = peripheral.name ?? "FTMS 測功儀"
        stateLabel = "連線中…"
        peripheral.delegate = self
        central.connect(peripheral, options: nil)
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard isCurrent(peripheral) else {
            central.cancelPeripheralConnection(peripheral)
            return
        }
        cancelPendingReconnect()
        isConnected = true
        deviceName = peripheral.name ?? "FTMS 測功儀"
        stateLabel = "已連線"
        peripheral.discoverServices([Self.ftmsServiceUUID])
    }

    func centralManager(_ central: CBCentralManager,
                        didFailToConnect peripheral: CBPeripheral,
                        error: Error?) {
        guard isCurrent(peripheral) else { return }
        isConnected = false
        guard central.state == .poweredOn else {
            stateLabel = "藍牙已關閉"
            return
        }
        stateLabel = "連線失敗，重連中…"
        scheduleReconnect(to: peripheral)
    }

    func centralManager(_ central: CBCentralManager,
                        didDisconnectPeripheral peripheral: CBPeripheral,
                        error: Error?) {
        guard isCurrent(peripheral) else { return }
        isConnected = false
        guard central.state == .poweredOn else {
            stateLabel = "藍牙已關閉"
            return
        }
        stateLabel = "已斷線，重連中…"
        scheduleReconnect(to: peripheral)
    }
}

// MARK: - CBPeripheralDelegate

extension ErgFTMSManager: CBPeripheralDelegate {

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard isCurrent(peripheral), error == nil else { return }
        guard let ftms = peripheral.services?.first(where: { $0.uuid == Self.ftmsServiceUUID }) else {
            return
        }
        peripheral.discoverCharacteristics([Self.rowerDataUUID], for: ftms)
    }

    func peripheral(_ peripheral: CBPeripheral,
                    didDiscoverCharacteristicsFor service: CBService,
                    error: Error?) {
        guard isCurrent(peripheral),
              service.uuid == Self.ftmsServiceUUID,
              error == nil else { return }
        service.characteristics?.forEach { char in
            if char.uuid == Self.rowerDataUUID {
                peripheral.setNotifyValue(true, for: char)
            }
        }
    }

    func peripheral(_ peripheral: CBPeripheral,
                    didUpdateValueFor characteristic: CBCharacteristic,
                    error: Error?) {
        guard isCurrent(peripheral),
              characteristic.uuid == Self.rowerDataUUID,
              error == nil,
              let data = characteristic.value,
              let parsed = ErgFTMSParser.parse(data) else { return }
        onData?(parsed)
    }
}

import CoreBluetooth
import Foundation

// MARK: - Power Meter Manager
// BLE Cycling Power Service（Bluetooth SIG 標準）
//
// Service:        0x1818  Cycling Power
// Characteristic: 0x2A63  Cycling Power Measurement   (notify)
// Characteristic: 0x2A65  Cycling Power Feature       (read)
// Characteristic: 0x2A66  Cycling Power Control Point (write + indicate) — 零點校準 opcode 0x0C
//
// 封包解析與踏頻推算皆在純邏輯型別（`CyclingPowerParser` / `CrankCadenceCalculator`），本類別只負責 BLE I/O。
// 執行緒：CBCentralManager 指定 main queue，所有狀態只在主執行緒讀寫（見 `LocationManager` 說明）。

final class BluetoothPowerManager: NSObject, ObservableObject {

    private let cpsServiceUUID      = CBUUID(string: "1818")
    private let measurementUUID     = CBUUID(string: "2A63")
    private let featureUUID         = CBUUID(string: "2A65")
    private let controlPointUUID    = CBUUID(string: "2A66")

    /// 零點校準等待回應的逾時秒數
    static let calibrationTimeoutSec: TimeInterval = 15

    // MARK: Published state
    @Published private(set) var connectionState: HRConnectionState = .idle
    @Published private(set) var discoveredDevices: [DiscoveredHRDevice] = []
    /// 最新一包的瞬時功率（W，已將負值歸 0）；未收到為 nil。新鮮度由呼叫端以 `lastPacketAt` 判斷。
    @Published private(set) var latestPowerWatts: Int?
    @Published private(set) var latestPedalBalancePercent: Double?
    @Published private(set) var feature: CyclingPowerFeature?
    @Published private(set) var calibrationState: PowerCalibrationState = .idle

    /// 最後一次收到有效 0x2A63 封包的時間
    private(set) var lastPacketAt: Date?
    /// 功率計內建曲柄資料推算的踏頻（獨立狀態，不與 CSC 共用）
    private(set) var crankCalculator = CrankCadenceCalculator()

    /// 連線後 GATT 服務 / 特徵探索進度。探索完成前不可判定「不支援校準」。
    private enum DiscoveryState { case pending, completed, failed }

    /// 斷線後自動重連延遲
    static let reconnectDelaySec: TimeInterval = 3

    private var centralManager: CBCentralManager!
    /// 目前「要連線」的功率計；所有 delegate 回呼皆以此做身份守衛，忽略舊裝置的遲到事件
    private var connectedPeripheral: CBPeripheral?
    private var controlPointCharacteristic: CBCharacteristic?
    private var controlPointIndicating = false
    private var discoveryState: DiscoveryState = .pending
    /// 已發出 0x2A65 讀取但尚未收到回應
    private var featureReadPending = false
    private var calibrationTimeout: DispatchWorkItem?
    private var reconnectWorkItem: DispatchWorkItem?
    private var scanTimeoutWorkItem: DispatchWorkItem?

    private let savedDeviceKey = "power_saved_device_uuid"
    private var savedDeviceUUID: UUID? {
        get { UserDefaults.standard.string(forKey: savedDeviceKey).flatMap { UUID(uuidString: $0) } }
        set { UserDefaults.standard.set(newValue?.uuidString, forKey: savedDeviceKey) }
    }

    override init() {
        super.init()
        #if targetEnvironment(simulator)
        injectSimulatorPower()
        #else
        centralManager = CBCentralManager(delegate: self, queue: .main)
        #endif
    }

    // MARK: - Public API

    func startScanning() {
        #if !targetEnvironment(simulator)
        guard centralManager.state == .poweredOn else { return }
        discoveredDevices.removeAll()
        connectionState = .scanning
        centralManager.scanForPeripherals(withServices: [cpsServiceUUID],
                                          options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
        scanTimeoutWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.stopScanning() }
        scanTimeoutWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 15, execute: work)
        #endif
    }

    func stopScanning() {
        #if !targetEnvironment(simulator)
        scanTimeoutWorkItem?.cancel()
        scanTimeoutWorkItem = nil
        if centralManager.state == .poweredOn { centralManager.stopScan() }
        if case .scanning = connectionState { connectionState = .idle }
        #endif
    }

    func connect(_ device: DiscoveredHRDevice) {
        #if !targetEnvironment(simulator)
        guard centralManager.state == .poweredOn else { return }
        stopScanning()
        cancelPendingReconnect()
        // 切換裝置：先把新裝置設為目前目標，再取消舊連線；舊裝置的 didDisconnect 會被身份守衛忽略
        let old = connectedPeripheral
        connectedPeripheral = device.peripheral
        if let old, old.identifier != device.peripheral.identifier {
            old.delegate = nil
            centralManager.cancelPeripheralConnection(old)
        }
        resetSessionData()
        connectionState = .connecting
        device.peripheral.delegate = self
        centralManager.connect(device.peripheral, options: nil)
        #endif
    }

    func disconnect() {
        #if !targetEnvironment(simulator)
        cancelPendingReconnect()
        let p = connectedPeripheral
        connectedPeripheral = nil     // 先清除，didDisconnect 經身份守衛後不會觸發自動重連
        savedDeviceUUID = nil
        if let p {
            p.delegate = nil
            if centralManager.state == .poweredOn { centralManager.cancelPeripheralConnection(p) }
        }
        resetSessionData()
        connectionState = .idle
        #endif
    }

    /// 零點校準（Start Offset Compensation, opcode 0x0C）。
    /// 需已連線、功率計宣告支援（Feature bit 9）且控制點 indication 已啟用；否則直接標記 `.unsupported` / `.failed`。
    /// 服務 / 特徵探索或 Feature 讀取尚未完成時回報「初始化中」，不誤判為不支援。
    func startZeroOffsetCalibration() {
        guard connectionState.isConnected else {
            calibrationState = .failed(reason: "功率計未連線")
            return
        }
        #if targetEnvironment(simulator)
        calibrationState = .inProgress
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            self?.calibrationState = .succeeded(rawOffset: 0)
        }
        #else
        switch discoveryState {
        case .pending:
            calibrationState = .failed(reason: "功率計仍在初始化，請稍候再試")
            return
        case .failed:
            calibrationState = .failed(reason: "讀取功率計服務失敗，請重新連線後再試")
            return
        case .completed:
            break
        }
        if featureReadPending {
            calibrationState = .failed(reason: "功率計仍在初始化，請稍候再試")
            return
        }
        if let f = feature, !f.offsetCompensationSupported {
            calibrationState = .unsupported
            return
        }
        guard let p = connectedPeripheral, let cp = controlPointCharacteristic else {
            // 探索已完成仍無控制點：功率計確實未提供 App 端校準
            calibrationState = .unsupported
            return
        }
        guard controlPointIndicating else {
            calibrationState = .failed(reason: "控制點尚未就緒，請稍候再試")
            return
        }
        calibrationState = .inProgress
        p.writeValue(CyclingPowerControlPoint.startOffsetCompensationRequest, for: cp, type: .withResponse)
        scheduleCalibrationTimeout()
        #endif
    }

    func resetCalibrationState() {
        calibrationTimeout?.cancel()
        calibrationTimeout = nil
        calibrationState = .idle
    }

    // MARK: - Private

    private func resetSessionData() {
        latestPowerWatts = nil
        latestPedalBalancePercent = nil
        lastPacketAt = nil
        crankCalculator.reset()
        feature = nil
        controlPointCharacteristic = nil
        controlPointIndicating = false
        discoveryState = .pending
        featureReadPending = false
        if case .inProgress = calibrationState { calibrationState = .failed(reason: "連線中斷") }
        calibrationTimeout?.cancel()
        calibrationTimeout = nil
    }

    /// 回呼是否屬於目前目標功率計（切換 / 手動斷線後，舊裝置的遲到事件一律忽略）
    private func isCurrent(_ peripheral: CBPeripheral) -> Bool {
        connectedPeripheral?.identifier == peripheral.identifier
    }

    private func cancelPendingReconnect() {
        reconnectWorkItem?.cancel()
        reconnectWorkItem = nil
    }

    /// 排程自動重連：可被手動斷線 / 切換裝置 / 藍牙關閉取消；執行時再次確認目標未變且藍牙已開啟
    private func scheduleReconnect(to peripheral: CBPeripheral) {
        cancelPendingReconnect()
        let targetID = peripheral.identifier
        let work = DispatchWorkItem { [weak self] in
            guard let self,
                  let p = self.connectedPeripheral, p.identifier == targetID,
                  self.centralManager.state == .poweredOn else { return }
            self.reconnectWorkItem = nil
            self.connectionState = .connecting
            self.centralManager.connect(p, options: nil)
        }
        reconnectWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.reconnectDelaySec, execute: work)
    }

    private func scheduleCalibrationTimeout() {
        calibrationTimeout?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, case .inProgress = self.calibrationState else { return }
            self.calibrationState = .failed(reason: "功率計未回應")
        }
        calibrationTimeout = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.calibrationTimeoutSec, execute: work)
    }

    fileprivate func handleMeasurement(_ data: Data, receivedAt: Date) {
        guard let m = CyclingPowerParser.parse(data) else { return }   // 截斷 / 異常封包整包丟棄
        lastPacketAt = receivedAt
        latestPowerWatts = CyclingPowerParser.clampedPowerWatts(m.instantaneousPowerWatts)
        latestPedalBalancePercent = m.pedalPowerBalancePercent
        if let revs = m.cumulativeCrankRevolutions, let time = m.lastCrankEventTime {
            crankCalculator.ingest(revolutions: revs, eventTime: time, receivedAt: receivedAt)
        }
    }

    fileprivate func handleControlPoint(_ data: Data) {
        guard let r = CyclingPowerControlPoint.parseResponse(data),
              r.requestOpCode == CyclingPowerControlPoint.startOffsetCompensationOpCode,
              case .inProgress = calibrationState else { return }
        calibrationTimeout?.cancel()
        calibrationTimeout = nil
        switch r.result {
        case .success?:            calibrationState = .succeeded(rawOffset: r.offsetParameter)
        case .opCodeNotSupported?: calibrationState = .unsupported
        case .invalidParameter?:   calibrationState = .failed(reason: "參數無效")
        case .operationFailed?:    calibrationState = .failed(reason: "功率計回報校準失敗，請確認曲柄靜止且未踩踏")
        case nil:                  calibrationState = .failed(reason: "未知回應碼 0x\(String(r.rawResult, radix: 16))")
        }
    }

    // MARK: - Simulator mock

    #if targetEnvironment(simulator)
    private var simulatorTimer: Timer?
    private var simCrankRevs: UInt16 = 0
    private var simCrankTime: UInt16 = 0

    private func injectSimulatorPower() {
        connectionState = .connected(deviceName: "功率計 (模擬)")
        feature = CyclingPowerFeature(rawValue: (1 << 3) | (1 << 9))
        simulatorTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            guard let self else { return }
            let watts = Int.random(in: 150...260)
            // 約 88 rpm：每秒 1~2 圈，事件時間依實際圈數推進
            let revs: UInt16 = Bool.random() ? 1 : 2
            self.simCrankRevs &+= revs
            self.simCrankTime &+= UInt16(Double(revs) * 60.0 / 88.0 * 1024.0)
            var bytes: [UInt8] = [0x20, 0x00]                       // flags: crank data present
            let p = UInt16(bitPattern: Int16(watts))
            bytes += [UInt8(p & 0xFF), UInt8(p >> 8)]
            bytes += [UInt8(self.simCrankRevs & 0xFF), UInt8(self.simCrankRevs >> 8)]
            bytes += [UInt8(self.simCrankTime & 0xFF), UInt8(self.simCrankTime >> 8)]
            self.handleMeasurement(Data(bytes), receivedAt: Date())
        }
    }
    #endif
}

// MARK: - CBCentralManagerDelegate

extension BluetoothPowerManager: CBCentralManagerDelegate {

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        switch central.state {
        case .poweredOn:
            cancelPendingReconnect()
            connectionState = .idle
            if let uuid = savedDeviceUUID,
               let p = central.retrievePeripherals(withIdentifiers: [uuid]).first {
                connectedPeripheral = p
                p.delegate = self
                connectionState = .connecting
                central.connect(p, options: nil)
            }
        case .poweredOff, .unauthorized, .unsupported, .resetting:
            // 藍牙不可用：取消待執行的重連，避免在非 poweredOn 狀態呼叫 connect
            cancelPendingReconnect()
            scanTimeoutWorkItem?.cancel()
            scanTimeoutWorkItem = nil
            connectionState = .bluetoothOff
            resetSessionData()
        default:
            break
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        let rssi = RSSI.intValue
        if let idx = discoveredDevices.firstIndex(where: { $0.id == peripheral.identifier }) {
            discoveredDevices[idx].rssi = rssi
        } else {
            discoveredDevices.append(DiscoveredHRDevice(peripheral: peripheral, rssi: rssi))
            discoveredDevices.sort { $0.rssi > $1.rssi }
        }
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard isCurrent(peripheral) else {
            // 已切換 / 已手動斷線後才完成的舊連線：直接取消
            central.cancelPeripheralConnection(peripheral)
            return
        }
        cancelPendingReconnect()
        resetSessionData()
        savedDeviceUUID = peripheral.identifier
        connectionState = .connected(deviceName: peripheral.name ?? "功率計")
        peripheral.discoverServices([cpsServiceUUID])
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        guard isCurrent(peripheral) else { return }
        connectionState = .disconnected
        scheduleReconnect(to: peripheral)
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral,
                        error: Error?) {
        // 舊裝置（切換後 / 手動斷線後）的遲到斷線事件不得清除目前裝置的資料或觸發重連
        guard isCurrent(peripheral) else { return }
        resetSessionData()
        guard central.state == .poweredOn else {
            connectionState = .bluetoothOff
            return
        }
        connectionState = .disconnected
        scheduleReconnect(to: peripheral)
    }
}

// MARK: - CBPeripheralDelegate

extension BluetoothPowerManager: CBPeripheralDelegate {

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard isCurrent(peripheral) else { return }
        guard error == nil,
              let cps = peripheral.services?.first(where: { $0.uuid == cpsServiceUUID }) else {
            discoveryState = .failed
            return
        }
        peripheral.discoverCharacteristics([measurementUUID, featureUUID, controlPointUUID], for: cps)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard isCurrent(peripheral), service.uuid == cpsServiceUUID else { return }
        guard error == nil else {
            discoveryState = .failed
            return
        }
        service.characteristics?.forEach { char in
            switch char.uuid {
            case measurementUUID:
                peripheral.setNotifyValue(true, for: char)
            case featureUUID:
                featureReadPending = true
                peripheral.readValue(for: char)
            case controlPointUUID:
                controlPointCharacteristic = char
                peripheral.setNotifyValue(true, for: char)   // indicate
            default:
                break
            }
        }
        discoveryState = .completed
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic,
                    error: Error?) {
        guard isCurrent(peripheral) else { return }
        if characteristic.uuid == controlPointUUID {
            controlPointIndicating = error == nil && characteristic.isNotifying
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        guard isCurrent(peripheral), characteristic.uuid == controlPointUUID, let error else { return }
        guard case .inProgress = calibrationState else { return }
        calibrationTimeout?.cancel()
        calibrationTimeout = nil
        calibrationState = .failed(reason: "寫入控制點失敗：\(error.localizedDescription)")
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard isCurrent(peripheral) else { return }
        if characteristic.uuid == featureUUID {
            // 讀取完成（成功或失敗）即解除等待；失敗時 feature 維持 nil，由控制點回應決定是否支援
            featureReadPending = false
        }
        guard error == nil, let data = characteristic.value else { return }
        switch characteristic.uuid {
        case measurementUUID:
            handleMeasurement(data, receivedAt: Date())
        case featureUUID:
            feature = CyclingPowerFeature.parse(data)
        case controlPointUUID:
            handleControlPoint(data)
        default:
            break
        }
    }
}

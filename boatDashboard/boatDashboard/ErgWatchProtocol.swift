import Foundation

// MARK: - 室內測功儀：手機與手錶通訊協定（純邏輯，Foundation only）
//
// 本檔同時編入手機 App、手錶 App 與單元測試 target，不得引用 UIKit / SwiftUI / WatchConnectivity。
// 負責定義配戴手別、指令與狀態封包、WCSession dictionary 編解碼與數值消毒，以及場次更新閘門（gate）。

/// 手錶配戴手別。與槳側組合決定偵測校準（見 `ErgStrokeCalibration`）：手錶在槳側為下手、
/// 在對側為上手，兩者動作幅度與轉動量不同，門檻倍率隨之調整。
enum ErgWristSide: String, Codable, CaseIterable, Identifiable {
    case left
    case right

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .left:  return "左手"
        case .right: return "右手"
        }
    }
}

/// 划槳槳側（左槳 / 右槳）。槳側手為下手（握槳身、掃幅大），對側手為上手（握槳柄頂端、轉動多）。
enum ErgPaddleSide: String, Codable, CaseIterable, Identifiable {
    case left
    case right

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .left:  return "左槳"
        case .right: return "右槳"
        }
    }
}

// MARK: - Protocol Constants

enum ErgWatchProtocol {
    /// WCSession dictionary 封裝 JSON Data 的共用鍵名
    static let payloadKey = "ergPayload"
    /// 合法槳頻範圍（SPM）；超出或非有限值消毒為 nil
    static let validSPMRange: ClosedRange<Double> = 0...150
    /// 合法心率範圍（bpm）；超出消毒為 nil
    static let validHeartRateRange: ClosedRange<Int> = 1...250
}

// MARK: - Command Message（手機 → 手錶）

/// 手機傳給手錶的控制指令
struct ErgWatchCommandMessage: Codable, Equatable {
    enum Kind: String, Codable, Equatable, CaseIterable {
        case start
        case pause
        case resume
        case stop
        case setSensitivity
        case setWrist
        case setPaddleSide
    }

    /// 指令型別 rawValue（start / pause / resume / stop / setSensitivity / setWrist）
    var kind: String
    var sessionID: UUID?
    var sensitivityRaw: String?
    var wristRaw: String?
    var paddleSideRaw: String?
    var sentAt: Date

    init(kind: String,
         sessionID: UUID? = nil,
         sensitivityRaw: String? = nil,
         wristRaw: String? = nil,
         paddleSideRaw: String? = nil,
         sentAt: Date = Date()) {
        self.kind           = kind
        self.sessionID      = sessionID
        self.sensitivityRaw = sensitivityRaw
        self.wristRaw       = wristRaw
        self.paddleSideRaw  = paddleSideRaw
        self.sentAt         = sentAt
    }

    init(kind: Kind,
         sessionID: UUID? = nil,
         sensitivity: ErgSensitivity? = nil,
         wrist: ErgWristSide? = nil,
         paddleSide: ErgPaddleSide? = nil,
         sentAt: Date = Date()) {
        self.init(kind: kind.rawValue,
                  sessionID: sessionID,
                  sensitivityRaw: sensitivity?.rawValue,
                  wristRaw: wrist?.rawValue,
                  paddleSideRaw: paddleSide?.rawValue,
                  sentAt: sentAt)
    }

    var commandKind: Kind? { Kind(rawValue: kind) }
    var sensitivity: ErgSensitivity? { sensitivityRaw.flatMap(ErgSensitivity.init(rawValue:)) }
    var wrist: ErgWristSide? { wristRaw.flatMap(ErgWristSide.init(rawValue:)) }
    var paddleSide: ErgPaddleSide? { paddleSideRaw.flatMap(ErgPaddleSide.init(rawValue:)) }

    // MARK: 便利建構子

    static func start(sessionID: UUID,
                      sensitivity: ErgSensitivity? = nil,
                      wrist: ErgWristSide? = nil,
                      paddleSide: ErgPaddleSide? = nil,
                      sentAt: Date = Date()) -> ErgWatchCommandMessage {
        ErgWatchCommandMessage(kind: .start,
                               sessionID: sessionID,
                               sensitivity: sensitivity,
                               wrist: wrist,
                               paddleSide: paddleSide,
                               sentAt: sentAt)
    }

    static func pause(sessionID: UUID, sentAt: Date = Date()) -> ErgWatchCommandMessage {
        ErgWatchCommandMessage(kind: .pause, sessionID: sessionID, sentAt: sentAt)
    }

    static func resume(sessionID: UUID, sentAt: Date = Date()) -> ErgWatchCommandMessage {
        ErgWatchCommandMessage(kind: .resume, sessionID: sessionID, sentAt: sentAt)
    }

    static func stop(sessionID: UUID, sentAt: Date = Date()) -> ErgWatchCommandMessage {
        ErgWatchCommandMessage(kind: .stop, sessionID: sessionID, sentAt: sentAt)
    }

    static func setSensitivity(_ sensitivity: ErgSensitivity,
                               sessionID: UUID? = nil,
                               sentAt: Date = Date()) -> ErgWatchCommandMessage {
        ErgWatchCommandMessage(kind: .setSensitivity,
                               sessionID: sessionID,
                               sensitivity: sensitivity,
                               sentAt: sentAt)
    }

    static func setWrist(_ wrist: ErgWristSide,
                         sessionID: UUID? = nil,
                         sentAt: Date = Date()) -> ErgWatchCommandMessage {
        ErgWatchCommandMessage(kind: .setWrist,
                               sessionID: sessionID,
                               wrist: wrist,
                               sentAt: sentAt)
    }

    static func setPaddleSide(_ paddleSide: ErgPaddleSide,
                              sessionID: UUID? = nil,
                              sentAt: Date = Date()) -> ErgWatchCommandMessage {
        ErgWatchCommandMessage(kind: .setPaddleSide,
                               sessionID: sessionID,
                               paddleSide: paddleSide,
                               sentAt: sentAt)
    }

    // MARK: WCSession Dictionary Codec

    func dictionary() -> [String: Any] {
        let safeSentAt = sentAt.timeIntervalSinceReferenceDate.isFinite
            ? sentAt
            : Date(timeIntervalSinceReferenceDate: 0)
        let clean = ErgWatchCommandMessage(
            kind: kind,
            sessionID: sessionID,
            sensitivityRaw: sensitivity?.rawValue,
            wristRaw: wrist?.rawValue,
            paddleSideRaw: paddleSide?.rawValue,
            sentAt: safeSentAt
        )
        guard let data = try? JSONEncoder().encode(clean) else { return [:] }
        return [ErgWatchProtocol.payloadKey: data]
    }

    init?(dictionary: [String: Any]) {
        guard let data = dictionary[ErgWatchProtocol.payloadKey] as? Data,
              let decoded = try? JSONDecoder().decode(ErgWatchCommandMessage.self, from: data),
              Kind(rawValue: decoded.kind) != nil,
              decoded.sentAt.timeIntervalSinceReferenceDate.isFinite else {
            return nil
        }
        self.kind           = decoded.kind
        self.sessionID      = decoded.sessionID
        self.sensitivityRaw = decoded.sensitivityRaw.flatMap { ErgSensitivity(rawValue: $0)?.rawValue }
        self.wristRaw       = decoded.wristRaw.flatMap { ErgWristSide(rawValue: $0)?.rawValue }
        self.paddleSideRaw  = decoded.paddleSideRaw.flatMap { ErgPaddleSide(rawValue: $0)?.rawValue }
        self.sentAt         = decoded.sentAt
    }
}

// MARK: - Update Message（手錶 → 手機）

/// 手錶回傳給手機的即時偵測狀態
struct ErgWatchUpdateMessage: Codable, Equatable {
    var sessionID: UUID
    var strokeCount: Int
    var spm: Double?
    var heartRateBpm: Int?
    var elapsedSec: Double
    var isRunning: Bool
    var sentAt: Date

    init(sessionID: UUID,
         strokeCount: Int,
         spm: Double? = nil,
         heartRateBpm: Int? = nil,
         elapsedSec: Double,
         isRunning: Bool,
         sentAt: Date = Date()) {
        self.sessionID    = sessionID
        self.strokeCount  = strokeCount
        self.spm          = spm
        self.heartRateBpm = heartRateBpm
        self.elapsedSec   = elapsedSec
        self.isRunning    = isRunning
        self.sentAt       = sentAt
    }

    /// 數值消毒：count >= 0、spm 有限且在 0...150 否則 nil、hr 在 1...250 否則 nil、elapsed >= 0 且有限
    func sanitized() -> ErgWatchUpdateMessage {
        let safeCount = max(0, strokeCount)
        let safeSPM: Double? = spm.flatMap { value in
            (value.isFinite && ErgWatchProtocol.validSPMRange.contains(value)) ? value : nil
        }
        let safeHR: Int? = heartRateBpm.flatMap { bpm in
            ErgWatchProtocol.validHeartRateRange.contains(bpm) ? bpm : nil
        }
        let safeElapsed = (elapsedSec.isFinite && elapsedSec >= 0) ? elapsedSec : 0
        let safeSentAt = sentAt.timeIntervalSinceReferenceDate.isFinite
            ? sentAt
            : Date(timeIntervalSinceReferenceDate: 0)
        return ErgWatchUpdateMessage(
            sessionID: sessionID,
            strokeCount: safeCount,
            spm: safeSPM,
            heartRateBpm: safeHR,
            elapsedSec: safeElapsed,
            isRunning: isRunning,
            sentAt: safeSentAt
        )
    }

    // MARK: WCSession Dictionary Codec

    func dictionary() -> [String: Any] {
        guard let data = try? JSONEncoder().encode(sanitized()) else { return [:] }
        return [ErgWatchProtocol.payloadKey: data]
    }

    init?(dictionary: [String: Any]) {
        guard let data = dictionary[ErgWatchProtocol.payloadKey] as? Data,
              let decoded = try? JSONDecoder().decode(ErgWatchUpdateMessage.self, from: data),
              decoded.sentAt.timeIntervalSinceReferenceDate.isFinite else {
            return nil
        }
        self = decoded.sanitized()
    }
}

// MARK: - Update Gate（純邏輯）

/// 手錶更新閘門判定結果
enum ErgWatchUpdateGateResult: Equatable {
    /// 符合目前進行中場次且槳數未倒退
    case accepted
    /// 場次不符（包含手機待機時收到手錶獨立場次更新）：不自動開場
    case foreignSession
    /// 同場次但槳數小於已接受值（亂序或遲到封包）
    case staleCount

    var isAccepted: Bool { self == .accepted }
}

/// 過濾來自手錶的更新封包：
/// - `activeSessionID == nil`：記錄 `lastSeenSessionID` 供 UI 提示，一律回 `.foreignSession`（不自動開場）。
/// - `update.sessionID != activeSessionID`：記錄 `lastSeenSessionID`，回 `.foreignSession`。
/// - 同場次但 `strokeCount` 倒退：回 `.staleCount`。
struct ErgWatchUpdateGate: Equatable {
    /// 最近一次收到封包的場次 ID（不論是否屬於本機目前場次，供 UI 提示）
    private(set) var lastSeenSessionID: UUID?
    /// 最近一次看到「非本機目前場次且仍在進行中」的手錶場次 ID；收到該場次停止或重置時清除
    private(set) var lastForeignRunningSessionID: UUID?
    private(set) var lastAcceptedSessionID: UUID?
    private(set) var lastAcceptedStrokeCount: Int = 0

    /// 評估一筆手錶更新；回傳 `.accepted` / `.foreignSession` / `.staleCount`
    mutating func evaluate(_ update: ErgWatchUpdateMessage,
                           activeSessionID: UUID?) -> ErgWatchUpdateGateResult {
        let count = max(0, update.strokeCount)
        lastSeenSessionID = update.sessionID

        guard let active = activeSessionID, update.sessionID == active else {
            if update.isRunning {
                lastForeignRunningSessionID = update.sessionID
            } else if lastForeignRunningSessionID == update.sessionID {
                lastForeignRunningSessionID = nil
            }
            return .foreignSession
        }

        if lastAcceptedSessionID == active {
            guard count >= lastAcceptedStrokeCount else {
                return .staleCount
            }
        } else {
            lastAcceptedSessionID = active
        }
        lastAcceptedStrokeCount = count
        if lastForeignRunningSessionID == active {
            lastForeignRunningSessionID = nil
        }
        return .accepted
    }

    /// 便利布林入口：等價於 `evaluate(...).isAccepted`
    mutating func accept(_ update: ErgWatchUpdateMessage, activeSessionID: UUID?) -> Bool {
        evaluate(update, activeSessionID: activeSessionID).isAccepted
    }

    mutating func reset() {
        lastSeenSessionID = nil
        lastForeignRunningSessionID = nil
        lastAcceptedSessionID = nil
        lastAcceptedStrokeCount = 0
    }
}

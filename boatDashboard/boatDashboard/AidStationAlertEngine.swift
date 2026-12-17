import Foundation

// MARK: - Aid Station Runtime State

/// 水站狀態。rawValue 寫入 checkpoint，不可更改既有 case 名稱。
enum AidStationStatus: String, Codable {
    case pending
    case preAlerted
    case arriving
    case passed
    case skippedByCalibration

    /// 正常前進時的單調順序（passed 與 skippedByCalibration 同屬終態）
    fileprivate var rank: Int {
        switch self {
        case .pending:              return 0
        case .preAlerted:           return 1
        case .arriving:             return 2
        case .passed, .skippedByCalibration: return 3
        }
    }
}

struct AidStationRuntimeState: Codable, Equatable {
    var status: AidStationStatus = .pending
    /// 最近一次實際播報（預告或進站提示）的時間；供 30 秒語音去抖
    var lastPreAlertedAt: Date?
}

// MARK: - Events

enum AidStationPreAlertKind: Equatable {
    /// 正常前進跨過 preAlertMeters
    case normal
    /// 校正後由 pending 直接落入預告帶：依實際剩餘距離補播完整預告
    case catchUp
    /// 校正 / Undo 後由 arriving、passed 退回預告帶：簡短提示
    case reminder
}

/// 狀態機輸出事件。只在狀態實際改變時產生，同一站同一狀態不會重複輸出。
/// `shouldAnnounce` 為 false 代表只更新 UI、不播 TTS（30 秒去抖或語意上不需播報）。
enum AidStationAlertEvent: Equatable {
    case preAlert(stationID: UUID, remainMeters: Double, kind: AidStationPreAlertKind, shouldAnnounce: Bool)
    case arrived(stationID: UUID, remainMeters: Double, shouldAnnounce: Bool)
    case passed(stationID: UUID)
    case skippedByCalibration(stationID: UUID)
    /// 校正 / Undo 後重新武裝回 pending
    case rearmed(stationID: UUID)

    var stationID: UUID {
        switch self {
        case .preAlert(let id, _, _, _),
             .arrived(let id, _, _),
             .passed(let id),
             .skippedByCalibration(let id),
             .rearmed(let id):
            return id
        }
    }
}

// MARK: - Aid Station Alert Engine

/// 水站預告狀態機（純邏輯，不依賴 SwiftUI / CoreLocation）。
/// 輸入為「校正後有效距離」，輸出狀態變更事件。
///
/// 數線分割（remain = station.distanceMeters - effectiveDistance）：
/// - remain > preAlertTrigger                   → pending
/// - arriving < remain ≤ preAlertTrigger        → preAlerted
/// - passedMeters ≤ remain ≤ arriving           → arriving
/// - remain < passedMeters                      → passed（校正時原為 pending 則 skippedByCalibration）
struct AidStationAlertEngine {
    static let passedMeters: Double   = -50.0
    static let ttsDebounceSec: Double = 30.0

    let stations: [AidStation]
    let preAlertMeters: Int
    private(set) var states: [UUID: AidStationRuntimeState]

    var preAlertTriggerMeters: Double { Double(preAlertMeters) }
    var arrivingMeters: Double { min(50.0, Double(preAlertMeters) * 0.25) }

    init(plan: FuelingPlan, restoredStates: [UUID: AidStationRuntimeState]? = nil) {
        let sorted = plan.sortedStations
        self.stations       = sorted
        // 防禦：即使 plan 欄位被直接改寫而未經正規化，門檻仍落在 100–500m / 50m 步進
        self.preAlertMeters = FuelingPlan.normalizedPreAlertMeters(plan.preAlertMeters)
        var initial: [UUID: AidStationRuntimeState] = [:]
        for s in sorted {
            initial[s.id] = restoredStates?[s.id] ?? AidStationRuntimeState()
        }
        self.states = initial
    }

    func state(for stationID: UUID) -> AidStationRuntimeState {
        states[stationID] ?? AidStationRuntimeState()
    }

    /// 倒數列要顯示的下一站（第一個尚未 passed / skipped 的站）
    func nextStation(effectiveDistance: Double) -> (station: AidStation, remainMeters: Double)? {
        for s in stations {
            let st = state(for: s.id).status
            if st != .passed && st != .skippedByCalibration {
                return (s, s.distanceMeters - effectiveDistance)
            }
        }
        return nil
    }

    // MARK: Normal progress

    /// 一般前進（每次距離更新呼叫）。狀態只會單調遞進，GPS 抖動不會造成重複觸發。
    mutating func update(effectiveDistance: Double, now: Date) -> [AidStationAlertEvent] {
        var events: [AidStationAlertEvent] = []
        for s in stations {
            let remain  = s.distanceMeters - effectiveDistance
            var st      = state(for: s.id)
            let target  = band(for: remain)
            guard target.rank > st.status.rank else { continue }

            switch target {
            case .pending, .skippedByCalibration:
                break   // 不會發生（rank 不可能大於目前且為 pending；skipped 僅由校正產生）
            case .preAlerted:
                let announce = canAnnounce(st, now: now)
                if announce { st.lastPreAlertedAt = now }
                st.status = .preAlerted
                events.append(.preAlert(stationID: s.id, remainMeters: remain, kind: .normal, shouldAnnounce: announce))
            case .arriving:
                // 由 pending 直接跳入進站帶（例如 GPS 插補一次前進較多）：剩餘 > 0 時播一次簡短進站提示
                var announce = false
                if st.status == .pending && remain > 0 && canAnnounce(st, now: now) {
                    announce = true
                    st.lastPreAlertedAt = now
                }
                st.status = .arriving
                events.append(.arrived(stationID: s.id, remainMeters: remain, shouldAnnounce: announce))
            case .passed:
                st.status = .passed
                events.append(.passed(stationID: s.id))
            }
            states[s.id] = st
        }
        return events
    }

    // MARK: Calibration / Undo redirect

    /// 里程牌校正（含突破限幅）造成有效距離跳變後呼叫：依新的 remain 全量重導每一站狀態，零死區。
    mutating func redirectAfterCalibration(effectiveDistance: Double, now: Date) -> [AidStationAlertEvent] {
        redirect(effectiveDistance: effectiveDistance, now: now, semanticStatus: [:])
    }

    /// Undo：以「校正前快照」決定語意分類（catchUp / reminder、skipped / passed、是否補播進站），
    /// 但以「Undo 前實際狀態」決定是否發事件——目標狀態 ≠ Undo 前實際狀態就輸出事件，
    /// 確保 UI / 語音層跟著回滾，不會靜默改變狀態。
    /// `lastPreAlertedAt` 取快照與目前兩者較新者，維持 30 秒語音去抖。
    mutating func restoreAfterUndo(previousStates: [UUID: AidStationRuntimeState],
                                   effectiveDistance: Double,
                                   now: Date) -> [AidStationAlertEvent] {
        var semantic: [UUID: AidStationStatus] = [:]
        for s in stations {
            var current  = state(for: s.id)
            let snapshot = previousStates[s.id] ?? AidStationRuntimeState()
            semantic[s.id] = snapshot.status
            current.lastPreAlertedAt = latest(snapshot.lastPreAlertedAt, current.lastPreAlertedAt)
            states[s.id] = current      // status 保留 Undo 前實際狀態，供事件判斷
        }
        return redirect(effectiveDistance: effectiveDistance, now: now, semanticStatus: semantic)
    }

    /// 全量重導核心。
    /// - `semanticStatus`：決定語意分類的「前一狀態」；缺值時使用目前實際狀態（一般校正）。
    /// - 事件只在「目標狀態 ≠ 目前實際狀態」時輸出，同一狀態不重複輸出。
    private mutating func redirect(effectiveDistance: Double,
                                   now: Date,
                                   semanticStatus: [UUID: AidStationStatus]) -> [AidStationAlertEvent] {
        var events: [AidStationAlertEvent] = []
        for s in stations {
            let remain = s.distanceMeters - effectiveDistance
            var st     = state(for: s.id)
            let actual = st.status
            let prev   = semanticStatus[s.id] ?? actual
            /// 語意上「尚未被提示過」：原為 pending，或曾被校正跳過（跳過時不播報）
            let neverAlerted = (prev == .pending || prev == .skippedByCalibration)

            let target: AidStationStatus
            switch band(for: remain) {
            case .pending:
                target = .pending                   // 規則 1：一律重新武裝
            case .preAlerted:
                target = .preAlerted                // 規則 2：一律重導為 preAlerted
            case .arriving:
                target = .arriving                  // 規則 3：一律重導為 arriving
            case .passed, .skippedByCalibration:
                // 規則 4：尚未提示過 → skippedByCalibration（不補播過期語音）；其餘 → passed
                target = neverAlerted ? .skippedByCalibration : .passed
            }

            guard target != actual else {
                states[s.id] = st
                continue
            }

            switch target {
            case .pending:
                events.append(.rearmed(stationID: s.id))
            case .preAlerted:
                let announce = canAnnounce(st, now: now)
                if announce { st.lastPreAlertedAt = now }
                let kind: AidStationPreAlertKind = neverAlerted ? .catchUp : .reminder
                events.append(.preAlert(stationID: s.id, remainMeters: remain, kind: kind, shouldAnnounce: announce))
            case .arriving:
                // 尚未提示過（pending / skippedByCalibration）且 remain > 0：播一次簡短進站提示（受 30 秒去抖）
                var announce = false
                if neverAlerted && remain > 0 && canAnnounce(st, now: now) {
                    announce = true
                    st.lastPreAlertedAt = now
                }
                events.append(.arrived(stationID: s.id, remainMeters: remain, shouldAnnounce: announce))
            case .passed:
                events.append(.passed(stationID: s.id))
            case .skippedByCalibration:
                events.append(.skippedByCalibration(stationID: s.id))
            }
            st.status = target
            states[s.id] = st
        }
        return events
    }

    // MARK: Helpers

    /// 依 remain 推導所在區段（不含 skippedByCalibration）
    func band(for remain: Double) -> AidStationStatus {
        if remain > preAlertTriggerMeters { return .pending }
        if remain > arrivingMeters { return .preAlerted }
        if remain >= Self.passedMeters { return .arriving }
        return .passed
    }

    /// 30 秒語音去抖。上次播報時間落在未來（時鐘回撥、或由回撥前的 checkpoint 復原）時視為無有效去抖，
    /// 否則回撥多久水站語音就會被壓住多久
    private func canAnnounce(_ st: AidStationRuntimeState, now: Date) -> Bool {
        guard let last = st.lastPreAlertedAt else { return true }
        let since = now.timeIntervalSince(last)
        return since < 0 || since >= Self.ttsDebounceSec
    }

    private func latest(_ a: Date?, _ b: Date?) -> Date? {
        [a, b].compactMap { $0 }.max()
    }
}

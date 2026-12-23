import AVFoundation

// MARK: - Training Audio Manager
// Handles TTS announcements and countdown beeps during workout sessions.
//
// 兩種音訊模式：
// - 預設（龍舟，`TrainingAudioManager()`）：維持既有行為——初始化即設定 `.mixWithOthers + .duckOthers` 並啟用。
// - 動態壓低（跑步，`TrainingAudioManager(dynamicDucking: true)`）：平時不壓低他人音樂；
//   僅在播報前切換 `.duckOthers` 並啟用，播報佇列清空後於 didFinish / didCancel 立即
//   `setActive(false, .notifyOthersOnDeactivation)` 並切回 `.mixWithOthers`。
//   並以優先佇列確保「高心率警報 / 水站預告」（高）不被「每公里報時」（低）打斷。
//
// 播報優先級排序（高 → 低）：
//   high   水站預告 / 進站、高心率警報、課表段落（含公路車超功率 / 補給 / 課表）
//   medium 心率漂移提醒（賽中建議型提醒）
//   low    每公里報時、開始 / 結束

enum AnnouncementPriority: Int, Comparable {
    case low    = 0
    case medium = 1
    case high   = 2

    static func < (lhs: AnnouncementPriority, rhs: AnnouncementPriority) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

// MARK: - Announcement Queue（純邏輯，可單元測試）

/// 動態壓低模式的優先佇列狀態機（high > medium > low，同級 FIFO）。
/// - low / medium 進入時：佇列中同級只保留最新一則（過期的每公里報時 / 漂移提醒無意義）。
/// - 進入項目優先級高於目前播報時要求中斷目前播報（medium 可中斷 low；high 可中斷 low / medium）。
/// - high 中斷時清掉佇列中的 low（既有行為）；佇列中的 medium 保留，排在 high 之後播出
///   （漂移提醒一經判定即已消耗 10 分鐘冷卻，丟棄會讓使用者整段冷卻期都聽不到；medium 最多 1 則，不會洗版）。
/// - medium 中斷 low 時不清佇列中的 low（被中斷的是當下那則，較新的報時仍有效）。
struct AnnouncementQueue {
    struct Item: Equatable {
        var text: String
        var priority: AnnouncementPriority
    }

    enum EnqueueAction: Equatable {
        /// 目前沒有播報：立即播下一則
        case playNext
        /// 目前播報優先級較低：中斷之
        case interruptCurrent
        /// 等目前播報結束
        case wait
    }

    private(set) var pending: [Item] = []
    private(set) var current: Item?

    mutating func enqueue(_ item: Item) -> EnqueueAction {
        // low / medium：同級只保留最新一則；high 之間 FIFO 全部保留
        if item.priority != .high {
            pending.removeAll { $0.priority == item.priority }
        }
        // 排在所有同級與更高優先級之後、較低優先級之前
        let insertAt = pending.firstIndex { $0.priority < item.priority } ?? pending.count
        pending.insert(item, at: insertAt)
        if let cur = current, cur.priority < item.priority {
            if item.priority == .high {
                pending.removeAll { $0.priority == .low }
            }
            return .interruptCurrent
        }
        return current == nil ? .playNext : .wait
    }

    /// 取出下一則並設為目前播報；佇列為空時清除目前播報並回傳 nil
    mutating func popNext() -> Item? {
        guard !pending.isEmpty else {
            current = nil
            return nil
        }
        let next = pending.removeFirst()
        current = next
        return next
    }

    /// 目前播報結束（完成 / 取消 / 被接手）
    mutating func finishCurrent() {
        current = nil
    }

    mutating func reset() {
        pending.removeAll()
        current = nil
    }
}

// MARK: - Training Audio Manager

/// 執行緒：主執行緒專用。AVSpeechSynthesizer delegate 與 AVAudioSession 中斷通知一律轉回主執行緒處理。
class TrainingAudioManager: NSObject, ObservableObject, AVSpeechSynthesizerDelegate {

    /// 動態壓低模式下切到 true 會立即停止並清空佇列；龍舟（非動態）模式維持既有行為
    @Published var isMuted: Bool = false {
        didSet { if isMuted && !oldValue && dynamicDucking { stopSpeaking() } }
    }

    private let synthesizer = AVSpeechSynthesizer()
    private let dynamicDucking: Bool

    // 動態壓低模式的優先佇列（僅主執行緒存取）
    private var announcementQueue = AnnouncementQueue()
    /// 目前播報中的 utterance；delegate 回呼必須比對一致才清狀態（過期的 didCancel 不得影響新播報）
    private var currentUtterance: AVSpeechUtterance?
    private var isDuckingActive = false

    override convenience init() {
        self.init(dynamicDucking: false)
    }

    init(dynamicDucking: Bool) {
        self.dynamicDucking = dynamicDucking
        super.init()
        synthesizer.delegate = self
        if dynamicDucking {
            // 平時僅混音、不壓低；實際啟用延到第一次播報
            try? AVAudioSession.sharedInstance().setCategory(
                .playback, mode: .default, options: [.mixWithOthers]
            )
        } else {
            // Allow audio to mix with music playback (e.g. Spotify)
            try? AVAudioSession.sharedInstance().setCategory(
                .playback, mode: .default,
                options: [.mixWithOthers, .duckOthers]
            )
            try? AVAudioSession.sharedInstance().setActive(true)
        }
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleAudioInterruption(_:)),
            name: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance()
        )
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
        synthesizer.delegate = nil
        synthesizer.stopSpeaking(at: .immediate)
        // 播報中被釋放：還原壓低狀態，避免他人音樂持續被壓低
        if isDuckingActive {
            let session = AVAudioSession.sharedInstance()
            try? session.setActive(false, options: .notifyOthersOnDeactivation)
            try? session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
        }
    }

    /// 中斷通知可能在非主執行緒送達：先取出值再切回主執行緒處理
    @objc private func handleAudioInterruption(_ notification: Notification) {
        guard let info = notification.userInfo,
              let typeValue = info[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: typeValue)
        else { return }
        let optionsValue = info[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
        let options = AVAudioSession.InterruptionOptions(rawValue: optionsValue)

        if Thread.isMainThread {
            applyInterruption(type, options: options)
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.applyInterruption(type, options: options)
            }
        }
    }

    private func applyInterruption(_ type: AVAudioSession.InterruptionType,
                                   options: AVAudioSession.InterruptionOptions) {
        switch type {
        case .began:
            // 系統停止 synthesizer 時不保證送出 didCancel：動態模式直接清空佇列 / 目前播報並解除壓低，
            // 避免 currentUtterance 卡住導致之後所有播報都在「等待目前播報結束」。
            // 中斷期間的警報 / 報時已過期，不於中斷結束後補播。
            if dynamicDucking { stopSpeaking() }
        case .ended:
            // 動態模式於 .began 已解除壓低，下一則播報會自行 beginDucking；不在此重新啟用以免持續壓低他人音樂
            if !dynamicDucking && options.contains(.shouldResume) {
                try? AVAudioSession.sharedInstance().setActive(true)
            }
        @unknown default:
            break
        }
    }

    // MARK: - Public API

    /// 目前是否正在播報或動態壓低中（唯讀；供室內測功儀節拍器於 TTS 播報期間跳過嗶聲，避免蓋過語音或搶佔 AVAudioSession）
    var isSpeaking: Bool {
        synthesizer.isSpeaking
            || currentUtterance != nil
            || announcementQueue.current != nil
            || !announcementQueue.pending.isEmpty
            || isDuckingActive
    }

    /// Speak "開始" when ride begins.
    func announceStart() {
        speak("開始")
    }

    /// Speak "訓練完成，做得好" when all intervals finish.
    func announceFinish() {
        speak("訓練完成，做得好")
    }

    /// Announce next interval details: "第X段，有氧，3分鐘，目標心率148"
    func announceNextInterval(index: Int, interval: WorkoutInterval) {
        let zone     = zoneName(interval.targetHeartRate)
        let duration = formatDuration(interval.durationSeconds)
        speak("第\(index)段，\(zone)，\(duration)，目標心率\(interval.targetHeartRate)")
    }

    /// Speak countdown digit ("3" / "2" / "1") during final seconds of an interval.
    func playCountdown(_ seconds: Int) {
        guard seconds >= 1, seconds <= 3 else { return }
        speak("\(seconds)")
    }

    /// 立即停止：同步清空佇列 / 目前播報 / 優先級並解除壓低，不仰賴之後的 didCancel 回呼
    func stopSpeaking() {
        announcementQueue.reset()
        currentUtterance = nil
        synthesizer.stopSpeaking(at: .immediate)
        endDucking()
    }

    // MARK: - Running announcements

    /// 跑步播報：依事件產生文案與優先級後送入佇列
    func announce(_ announcement: RunningAnnouncement) {
        let text = RunningAnnouncementText.text(for: announcement)
        guard !text.isEmpty else { return }
        speak(text, priority: announcement.priority)
    }

    /// 依優先級播報。非動態模式退回既有 `speak(_:)` 行為。佇列規則見 `AnnouncementQueue`：
    /// - 進入項目優先級高於目前播報：立即中斷目前播報（high 另清掉佇列中的 low）。
    /// - low / medium 進入時佇列中同級只保留最新一則。
    func speak(_ text: String, priority: AnnouncementPriority) {
        guard dynamicDucking else { speak(text); return }
        guard !isMuted else { return }

        switch announcementQueue.enqueue(AnnouncementQueue.Item(text: text, priority: priority)) {
        case .playNext:
            playNext()
        case .interruptCurrent:
            // 於字詞邊界停止，didCancel（比對 currentUtterance）後播下一則。
            // 回傳 false 代表 synthesizer 實際上已沒在播（結束回呼尚未送達），立即接手，避免等待永不到來的回呼。
            if !synthesizer.stopSpeaking(at: .word) {
                takeOverFromCurrent()
            }
        case .wait:
            break
        }
    }

    // MARK: - AVSpeechSynthesizerDelegate

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        utteranceEnded(utterance)
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        utteranceEnded(utterance)
    }

    // MARK: - Private helpers

    /// 只有與目前播報相同的 utterance 結束才推進佇列；stopSpeaking / 接手後才送達的舊回呼一律忽略
    private func utteranceEnded(_ utterance: AVSpeechUtterance) {
        guard dynamicDucking else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, let current = self.currentUtterance, current === utterance else { return }
            self.currentUtterance = nil
            self.announcementQueue.finishCurrent()
            self.playNext()
        }
    }

    /// 放棄目前播報（其回呼之後送達也會因比對不符被忽略）並播下一則
    private func takeOverFromCurrent() {
        currentUtterance = nil
        announcementQueue.finishCurrent()
        playNext()
    }

    private func playNext() {
        guard !isMuted, let next = announcementQueue.popNext() else {
            announcementQueue.reset()
            currentUtterance = nil
            endDucking()
            return
        }
        beginDucking()
        let utterance = makeUtterance(next.text)
        currentUtterance = utterance
        synthesizer.speak(utterance)
    }

    /// 播報前瞬間：切換 `.duckOthers` 並啟用
    private func beginDucking() {
        guard !isDuckingActive else { return }
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .voicePrompt, options: [.mixWithOthers, .duckOthers])
        try? session.setActive(true)
        isDuckingActive = true
    }

    /// 停用失敗時的重試次數與間隔
    private static let deactivateRetryLimit = 3
    private static let deactivateRetryDelaySec: TimeInterval = 0.3

    /// 佇列清空：停用並通知其他 App 恢復音量，再切回不壓低的混音設定。
    /// `stopSpeaking(at: .immediate)` 後 synthesizer 可能仍佔用音訊 I/O，此時 `setActive(false)` 會失敗（busy），
    /// 若直接當作已解除，他人音樂會一直維持壓低（例如靜音後不再有播報可觸發解除）。失敗時短暫延遲重試；
    /// 重試期間若已開始新播報則放棄（由該播報結束時再解除）。重試用盡仍失敗時至少移除 `.duckOthers`。
    private func endDucking(attempt: Int = 0) {
        guard isDuckingActive else { return }
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setActive(false, options: .notifyOthersOnDeactivation)
        } catch {
            if attempt < Self.deactivateRetryLimit {
                DispatchQueue.main.asyncAfter(deadline: .now() + Self.deactivateRetryDelaySec) { [weak self] in
                    guard let self, self.isIdle else { return }
                    self.endDucking(attempt: attempt + 1)
                }
                return
            }
        }
        try? session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
        isDuckingActive = false
    }

    /// 沒有目前播報也沒有待播項目
    private var isIdle: Bool {
        currentUtterance == nil && announcementQueue.current == nil && announcementQueue.pending.isEmpty
    }

    private func speak(_ text: String) {
        guard !isMuted else { return }
        synthesizer.stopSpeaking(at: .immediate)
        synthesizer.speak(makeUtterance(text))
    }

    private func makeUtterance(_ text: String) -> AVSpeechUtterance {
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice           = AVSpeechSynthesisVoice(language: "zh-TW")
        utterance.rate            = 0.55
        utterance.volume          = 1.0
        utterance.pitchMultiplier = 1.0
        return utterance
    }

    private func zoneName(_ bpm: Int) -> String {
        switch bpm {
        case ..<115: return "恢復"
        case ..<138: return "有氧基礎"
        case ..<155: return "有氧"
        case ..<171: return "臨界"
        default:     return "最大強度"
        }
    }

    private func formatDuration(_ seconds: Int) -> String {
        let m = seconds / 60
        let s = seconds % 60
        if m > 0 && s > 0 { return "\(m)分\(s)秒" }
        if m > 0           { return "\(m)分鐘" }
        return "\(s)秒"
    }
}

// MARK: - Running Announcement

/// 跑步模式播報事件（由 `RunningSessionController` 產生）
enum RunningAnnouncement: Equatable {
    case start
    case finish
    case aidPreAlert(station: AidStation, remainMeters: Double, kind: AidStationPreAlertKind)
    case aidArrival(station: AidStation)
    case highHeartRate(bpm: Int)
    /// splitSec == nil：本公里跨越未量測區段（崩潰停機等），只報總時間
    case kmSplit(km: Int, splitSec: Double?, totalSec: Double)
    /// 依課表開始跑步：取代 `.start`，合併「開始跑步」與第 1 段說明，
    /// 避免高優先級的第 1 段播報在佇列中打斷低優先級的「開始跑步」
    case workoutStarted(total: Int, first: WorkoutInterval)
    /// 進入課表第 index 段（1-based）
    case workoutSegment(index: Int, total: Int, interval: WorkoutInterval)
    case workoutCompleted
    case workoutEndedEarly
    /// 心率漂移提醒：配速校正後心率上升約 driftBpm 下（播報時夾到合法範圍）
    case cardiacDrift(driftBpm: Int)
    /// 輸出甜蜜點超限提醒：目前近 1 分鐘平均心率與對應時長推估上限（播報時夾到合法範圍）
    case sweetSpot(currentBpm: Int, capBpm: Int)
    /// 路線校正確認失鎖：主距離改用 GPS
    case routeCorrectionUnlocked
    /// 路線校正失鎖後重新鎖定：主距離改回路線校正（首次鎖定不播報）
    case routeCorrectionRelocked

    /// 水站 / 高心率 / 課表段落 high > 心率漂移 / 甜蜜點 / 路線校正切換 medium > 每公里報時 / 開始結束 low
    var priority: AnnouncementPriority {
        switch self {
        case .aidPreAlert, .aidArrival, .highHeartRate:   return .high
        case .workoutStarted, .workoutSegment,
             .workoutCompleted, .workoutEndedEarly:       return .high
        case .cardiacDrift:                               return InRaceAdvisoryKind.cardiacDrift.priority
        case .sweetSpot:                                  return InRaceAdvisoryKind.sweetSpot.priority
        // 距離來源切換重要（水站 / 預估的依據變了）但非安全警報：比照心率漂移 medium，
        // 不打斷水站與高心率，但優先於每公里報時
        case .routeCorrectionUnlocked, .routeCorrectionRelocked: return .medium
        case .start, .finish, .kmSplit:                   return .low
        }
    }
}

/// 播報文案（純函式，可單元測試）
enum RunningAnnouncementText {

    static func text(for a: RunningAnnouncement) -> String {
        switch a {
        case .start:
            return "開始跑步"
        case .finish:
            return "跑步結束"
        case let .aidPreAlert(station, remain, kind):
            return preAlert(station: station, remainMeters: remain, kind: kind)
        case let .aidArrival(station):
            return arrival(station: station)
        case let .highHeartRate(bpm):
            return "心率過高，目前\(bpm)，請放慢配速"
        case let .kmSplit(km, split, total):
            guard let split else { return "第\(km)公里，總時間\(spokenDuration(total))" }
            return "第\(km)公里，本公里\(spokenDuration(split))，總時間\(spokenDuration(total))"
        case let .workoutStarted(total, first):
            return "開始跑步，" + WorkoutAnnouncementText.segment(index: 1, total: total, interval: first)
        case let .workoutSegment(index, total, interval):
            return WorkoutAnnouncementText.segment(index: index, total: total, interval: interval)
        case .workoutCompleted:
            return WorkoutAnnouncementText.completed
        case .workoutEndedEarly:
            return WorkoutAnnouncementText.endedEarly
        case let .cardiacDrift(bpm):
            return "心率漂移約上升\(clampedDriftBpm(bpm))下，建議補水並適度降速"
        case let .sweetSpot(currentBpm, capBpm):
            let cur = clampedHeartRateBpm(currentBpm)
            let cap = clampedHeartRateBpm(capBpm)
            return "心率已超過甜蜜點上限，目前約\(cur)，上限約\(cap)，建議降一點配速"
        case .routeCorrectionUnlocked:
            return "已偏離路線，距離改用 GPS 計算"
        case .routeCorrectionRelocked:
            return "已重新鎖定路線，距離改用路線校正"
        }
    }

    /// 播報用心率 bpm 合法範圍（避免感測異常或非有限值念出離譜數字）
    static let heartRateBpmSpokenRange = 40...240

    static func clampedHeartRateBpm(_ bpm: Int) -> Int {
        min(max(bpm, heartRateBpmSpokenRange.lowerBound), heartRateBpmSpokenRange.upperBound)
    }

    static func spokenHeartRateBpm(_ bpm: Double) -> Int {
        guard bpm.isFinite else { return heartRateBpmSpokenRange.lowerBound }
        let clamped = min(max(bpm.rounded(), Double(heartRateBpmSpokenRange.lowerBound)),
                          Double(heartRateBpmSpokenRange.upperBound))
        return Int(clamped)
    }

    /// 播報用漂移 bpm 合法範圍：至少 1、至多 60（超過視為感測異常，不播報離譜數字）
    static let driftBpmSpokenRange = 1...60

    static func clampedDriftBpm(_ bpm: Int) -> Int {
        min(max(bpm, driftBpmSpokenRange.lowerBound), driftBpmSpokenRange.upperBound)
    }

    /// 漂移量（Double）四捨五入並夾到播報範圍；非有限值取下限（呼叫端應已排除）
    static func spokenDriftBpm(_ drift: Double) -> Int {
        guard drift.isFinite else { return driftBpmSpokenRange.lowerBound }
        let clamped = min(max(drift.rounded(), Double(driftBpmSpokenRange.lowerBound)),
                          Double(driftBpmSpokenRange.upperBound))
        return Int(clamped)
    }

    /// 預告：normal / catchUp 帶完整動作；reminder 為簡短提示
    /// 例：「前方200公尺，10公里水站，請吃能量膠、補水並補充鹽錠」
    static func preAlert(station: AidStation, remainMeters: Double, kind: AidStationPreAlertKind) -> String {
        let meters = roundedMeters(remainMeters)
        switch kind {
        case .reminder:
            return "前方約\(meters)公尺水站"
        case .normal, .catchUp:
            var s = "前方\(meters)公尺，\(station.name)"
            let actions = actionsPhrase(station.actions)
            if !actions.isEmpty { s += "，請\(actions)" }
            return s
        }
    }

    /// 進站：「即將抵達水站，請吃能量膠並補水」
    static func arrival(station: AidStation) -> String {
        let actions = actionsPhrase(station.actions)
        return actions.isEmpty ? "即將抵達水站" : "即將抵達水站，請\(actions)"
    }

    /// 多動作串接：「吃能量膠、補水並補充鹽錠」
    static func actionsPhrase(_ actions: [FuelingAction]) -> String {
        let verbs = actions.map(verb(for:))
        switch verbs.count {
        case 0:  return ""
        case 1:  return verbs[0]
        default: return verbs.dropLast().joined(separator: "、") + "並" + verbs.last!
        }
    }

    static func verb(for action: FuelingAction) -> String {
        switch action {
        case .gel:   return "吃能量膠"
        case .water: return "補水"
        case .salt:  return "補充鹽錠"
        case .bar:   return "吃能量棒"
        }
    }

    /// 剩餘距離四捨五入到 10 公尺（播報不需要個位數精度）；負值以 0 計
    static func roundedMeters(_ m: Double) -> Int {
        guard m.isFinite else { return 0 }
        return max(0, Int((m / 10).rounded()) * 10)
    }

    /// 「4分58秒」「1小時2分」
    static func spokenDuration(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "" }
        let s = Int(seconds.rounded())
        let h = s / 3600, m = (s % 3600) / 60, sec = s % 60
        if h > 0 { return m > 0 ? "\(h)小時\(m)分" : "\(h)小時" }
        if m > 0 { return sec > 0 ? "\(m)分\(sec)秒" : "\(m)分" }
        return "\(sec)秒"
    }
}

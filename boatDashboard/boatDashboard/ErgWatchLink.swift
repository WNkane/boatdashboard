import Foundation
import Combine
import WatchConnectivity

// MARK: - 室內測功儀：手機端 WatchConnectivity 連線
//
// 職責僅限傳輸：
// - 送出 `ErgWatchCommandMessage`（start / pause / resume / stop / setSensitivity / setWrist）。
// - 收到手錶 `ErgWatchUpdateMessage`（message / applicationContext / userInfo 三種管道）後，
//   一律於主執行緒透過 `onUpdate` 轉交，不在此做場次 gate。
// - 場次比對、槳數倒退過濾與「手錶獨立進行中」判定統一由 `ErgSessionController`（`ErgWatchUpdateGate`）處理，
//   避免 link 與 controller 兩份狀態不一致。
//
// 執行緒：WCSessionDelegate 回呼在背景佇列；所有 @Published 與 callback 一律切回主執行緒。

final class ErgWatchLink: NSObject, ObservableObject, WCSessionDelegate {

    /// applicationContext 為「最後狀態」快取，啟動時可能拿到很久以前的封包；超過此秒數的 context 更新直接忽略
    static let staleContextSec: TimeInterval = 60

    @Published private(set) var isSupported: Bool = WCSession.isSupported()
    @Published private(set) var isActivated: Bool = false
    @Published private(set) var isPaired: Bool = false
    @Published private(set) var isWatchAppInstalled: Bool = false
    @Published private(set) var isReachable: Bool = false
    /// 最近一次收到手錶更新的時間（供 UI 顯示「手錶資料中」）
    @Published private(set) var lastUpdateAt: Date? = nil

    /// 收到並成功解碼的手錶更新（主執行緒）；gate 由 controller 處理
    var onUpdate: ((ErgWatchUpdateMessage) -> Void)?

    /// 啟用完成前送出的指令（只保留最後一筆，啟用完成後補送）
    private var pendingCommand: ErgWatchCommandMessage?
    private var didRequestActivation = false

    override init() {
        super.init()
    }

    deinit {
        if WCSession.isSupported(), WCSession.default.delegate === self {
            WCSession.default.delegate = nil
        }
    }

    // MARK: - Public API

    /// 啟用 WCSession（可重複呼叫）
    func activate() {
        guard WCSession.isSupported() else {
            isSupported = false
            return
        }
        let session = WCSession.default
        session.delegate = self
        if session.activationState == .activated {
            refreshState(from: session)
            let context = session.receivedApplicationContext
            if !context.isEmpty {
                handleIncoming(context, fromContext: true)
            }
            flushPendingCommand()
            return
        }
        didRequestActivation = true
        session.activate()
    }

    /// 送出指令：可達時 sendMessage，失敗降級 updateApplicationContext；不可達直接 applicationContext
    func send(command: ErgWatchCommandMessage) {
        guard WCSession.isSupported() else { return }
        let session = WCSession.default
        guard session.activationState == .activated else {
            pendingCommand = command
            if !didRequestActivation { activate() }
            return
        }
        let payload = command.dictionary()
        guard !payload.isEmpty else { return }

        if session.isReachable {
            session.sendMessage(payload, replyHandler: nil) { [weak self] _ in
                // 錯誤回呼可能在背景佇列：降級為 applicationContext（最後狀態，手錶下次啟動 / 可達時讀取）
                self?.sendViaApplicationContext(payload)
            }
        } else {
            sendViaApplicationContext(payload)
        }
    }

    // MARK: - Private

    private func sendViaApplicationContext(_ payload: [String: Any]) {
        let session = WCSession.default
        guard session.activationState == .activated,
              session.isPaired,
              session.isWatchAppInstalled else { return }
        do {
            try session.updateApplicationContext(payload)
        } catch {
            print("ErgWatchLink updateApplicationContext failed: \(error.localizedDescription)")
        }
    }

    /// 讀取 WCSession 狀態並於主執行緒發布
    private func refreshState(from session: WCSession) {
        let activated = session.activationState == .activated
        let paired = activated && session.isPaired
        let installed = activated && session.isWatchAppInstalled
        let reachable = activated && session.isReachable
        let apply = { [weak self] in
            guard let self else { return }
            self.isActivated = activated
            self.isPaired = paired
            self.isWatchAppInstalled = installed
            self.isReachable = reachable
        }
        if Thread.isMainThread {
            apply()
        } else {
            DispatchQueue.main.async(execute: apply)
        }
    }

    /// 解碼並於主執行緒轉交；`fromContext` 時忽略過舊封包
    private func handleIncoming(_ dictionary: [String: Any], fromContext: Bool) {
        guard let msg = ErgWatchUpdateMessage(dictionary: dictionary) else { return }
        if fromContext {
            let age = Date().timeIntervalSince(msg.sentAt)
            guard age.isFinite, age <= Self.staleContextSec else { return }
        }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.lastUpdateAt = Date()
            self.onUpdate?(msg)
        }
    }

    private func flushPendingCommand() {
        DispatchQueue.main.async { [weak self] in
            guard let self, let cmd = self.pendingCommand else { return }
            self.pendingCommand = nil
            self.send(command: cmd)
        }
    }

    // MARK: - WCSessionDelegate

    func session(_ session: WCSession,
                 activationDidCompleteWith activationState: WCSessionActivationState,
                 error: Error?) {
        if let error {
            print("ErgWatchLink activation error: \(error.localizedDescription)")
        }
        refreshState(from: session)
        guard activationState == .activated else {
            DispatchQueue.main.async { [weak self] in
                self?.didRequestActivation = false
            }
            return
        }
        // 啟用前手錶可能已留下最新狀態（例如手錶獨立進行中）
        let context = session.receivedApplicationContext
        if !context.isEmpty {
            handleIncoming(context, fromContext: true)
        }
        flushPendingCommand()
    }

    func sessionDidBecomeInactive(_ session: WCSession) {
        refreshState(from: session)
    }

    func sessionDidDeactivate(_ session: WCSession) {
        // 切換配對手錶後必須重新啟用
        refreshState(from: session)
        session.activate()
    }

    func sessionWatchStateDidChange(_ session: WCSession) {
        refreshState(from: session)
    }

    func sessionReachabilityDidChange(_ session: WCSession) {
        refreshState(from: session)
    }

    func session(_ session: WCSession, didReceiveMessage message: [String: Any]) {
        handleIncoming(message, fromContext: false)
    }

    func session(_ session: WCSession,
                 didReceiveMessage message: [String: Any],
                 replyHandler: @escaping ([String: Any]) -> Void) {
        handleIncoming(message, fromContext: false)
        replyHandler([:])
    }

    func session(_ session: WCSession, didReceiveApplicationContext applicationContext: [String: Any]) {
        handleIncoming(applicationContext, fromContext: true)
    }

    func session(_ session: WCSession, didReceiveUserInfo userInfo: [String: Any]) {
        // transferUserInfo 為手錶結束時的最終封包（保證送達，可能延遲）；不做新鮮度過濾，交由 gate 判定場次
        handleIncoming(userInfo, fromContext: false)
    }
}

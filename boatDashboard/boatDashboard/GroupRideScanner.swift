import SwiftUI
import UIKit
import AVFoundation

// MARK: - 約騎掃碼點名（團長 / 隊友共用元件，以 GroupRideScanMode 區分）
//
// 相機：AVCaptureSession + AVCaptureMetadataOutput（只辨識 .qr），零第三方依賴。
// - 權限：NSCameraUsageDescription 放在 pbxproj 的 INFOPLIST_KEY_NSCameraUsageDescription（與其他 usage 說明同一處；
//   partial Info.plist 不放，避免同鍵兩處定義）。未決定 → 請求；拒絕 / 受限 → 友善訊息 + 前往設定；
//   無相機（模擬器 / 裝置不支援）→ 說明訊息，不 crash。
// - 執行緒：session 設定與 startRunning / stopRunning 都在專用序列佇列（startRunning 會阻塞，不可在主執行緒）；
//   metadata delegate 在另一條序列佇列回呼，回主執行緒後才更新 UI / 交給 controller。
// - 生命週期：畫面 viewWillAppear 開始、viewWillDisappear 停止；App 進背景時系統會中斷 session，回前景自動恢復。
// - 連續掃碼：GroupRideScanDebouncer（同內容 3 秒內不重送）+ 處理中（isHandling）期間忽略所有掃描結果。

// MARK: - 相機權限狀態

enum GroupRideCameraState: Equatable {
    case checking
    case ready
    case denied
    case unavailable(String)
}

// MARK: - 相機 session（非 UI 物件：所有 session 操作在 sessionQueue）

/// 不繼承 UIKit（非 MainActor），session 設定 / 啟停只在 sessionQueue 執行；
/// 狀態與掃碼結果一律經 DispatchQueue.main 回呼。
final class GroupRideCameraSession {
    let session = AVCaptureSession()
    /// 主執行緒回呼：型別標 @MainActor，派發端一律 DispatchQueue.main.async + MainActor.assumeIsolated
    /// （保留 main queue 的 FIFO 順序，例如 .checking 必定先於 .ready）
    var onPayload: (@MainActor (String) -> Void)?
    var onState: (@MainActor (GroupRideCameraState) -> Void)?
    /// 設定成功後回報使用中的相機（主執行緒，只回報一次）：畫面據此建立預覽旋轉協調器
    var onDeviceReady: (@MainActor (AVCaptureDevice) -> Void)?

    private let sessionQueue = DispatchQueue(label: "bonkfree.groupride.camera.session")
    private let metadataQueue = DispatchQueue(label: "bonkfree.groupride.camera.metadata")
    private let metadataHandler = GroupRideMetadataHandler()
    /// 只在 sessionQueue 上讀寫
    private var isConfigured = false
    /// 畫面是否仍要相機（只在 sessionQueue 上讀寫）：start 設 true、stop 設 false。
    /// 權限詢問的 completion 可能在畫面已關閉（stop）後才回來，configureAndRun 以此擋下，不在背後開相機。
    private var shouldRun = false

    init() {
        metadataHandler.onPayload = { [weak self] payload in
            // delegate 在 metadataQueue：回主執行緒再往外送
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.onPayload?(payload) }
            }
        }
    }

    private func report(_ state: GroupRideCameraState) {
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated { self?.onState?(state) }
        }
    }

    /// 檢查權限 → 設定 → 開始（可重複呼叫）
    func start() {
        // 先於 sessionQueue 標記「要跑」；之後排入的 configureAndRun 在同一序列佇列，必定看得到此值
        sessionQueue.async { [weak self] in self?.shouldRun = true }
        report(.checking)
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            configureAndRun()
        case .notDetermined:
            // completion 在任意佇列：只轉交 sessionQueue / main，不直接碰 UI。
            // 若此時畫面已關閉（stop 已把 shouldRun 設 false），configureAndRun 會直接返回、不開相機。
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                guard let self else { return }
                if granted {
                    self.configureAndRun()
                } else {
                    self.sessionQueue.async { if self.shouldRun { self.report(.denied) } }
                }
            }
        case .denied, .restricted:
            report(.denied)
        @unknown default:
            report(.denied)
        }
    }

    func stop() {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.shouldRun = false
            if self.session.isRunning { self.session.stopRunning() }
        }
    }

    private func configureAndRun() {
        sessionQueue.async { [weak self] in
            guard let self, self.shouldRun else { return }   // 畫面已關閉：不設定、不啟動
            if !self.isConfigured {
                switch self.configure() {
                case .failure(let failure):
                    self.report(.unavailable(failure.message))
                    return
                case .success(let device):
                    self.isConfigured = true
                    DispatchQueue.main.async { [weak self] in
                        MainActor.assumeIsolated { self?.onDeviceReady?(device) }
                    }
                }
            }
            if !self.session.isRunning { self.session.startRunning() }   // 阻塞呼叫：只在 sessionQueue
            self.report(.ready)
        }
    }

    private struct ConfigureFailure: Error { let message: String }

    /// sessionQueue 上執行；成功回傳相機裝置，失敗回傳使用者訊息。
    /// 失敗時移除本次已加入的 input / output，session 回到未設定狀態（下次 start 可乾淨重試，不殘留半套設定）。
    private func configure() -> Result<AVCaptureDevice, ConfigureFailure> {
        guard let device = AVCaptureDevice.default(for: .video) else {
            return .failure(.init(message: "此裝置沒有可用的相機（模擬器無法掃碼），請改用實機"))
        }
        let input: AVCaptureDeviceInput
        do {
            input = try AVCaptureDeviceInput(device: device)
        } catch {
            return .failure(.init(message: "無法開啟相機：\(error.localizedDescription)"))
        }
        session.beginConfiguration()
        var addedInput: AVCaptureDeviceInput?
        var addedOutput: AVCaptureMetadataOutput?
        var succeeded = false
        // defer 以相反順序執行：先清理（失敗時），再 commitConfiguration
        defer { session.commitConfiguration() }
        defer {
            if !succeeded {
                if let addedOutput { session.removeOutput(addedOutput) }
                if let addedInput { session.removeInput(addedInput) }
            }
        }
        guard session.canAddInput(input) else { return .failure(.init(message: "無法使用相機（可能被其他 App 佔用）")) }
        session.addInput(input)
        addedInput = input
        let output = AVCaptureMetadataOutput()
        guard session.canAddOutput(output) else { return .failure(.init(message: "此裝置不支援 QR Code 掃描")) }
        session.addOutput(output)
        addedOutput = output
        // metadataObjectTypes 須在 output 加入 session 後設定，且只能設可用類型
        guard output.availableMetadataObjectTypes.contains(.qr) else {
            return .failure(.init(message: "此裝置不支援 QR Code 掃描"))
        }
        output.setMetadataObjectsDelegate(metadataHandler, queue: metadataQueue)
        output.metadataObjectTypes = [.qr]
        succeeded = true
        return .success(device)
    }
}

// MARK: - UIKit 相機畫面

final class GroupRideQRScannerViewController: UIViewController {

    /// 掃到 QR 字串（主執行緒）
    var onPayload: (@MainActor (String) -> Void)?
    /// 相機狀態變化（主執行緒）
    var onState: (@MainActor (GroupRideCameraState) -> Void)?

    private let camera = GroupRideCameraSession()
    private var previewLayer: AVCaptureVideoPreviewLayer?
    /// 預覽旋轉（iOS 17 API）：依裝置方向提供水平校正角度，套到 previewLayer.connection.videoRotationAngle，
    /// 橫向持機時預覽不會轉 90°。掃碼本身不受方向影響（metadata 不依賴預覽角度）。
    private var rotationCoordinator: AVCaptureDevice.RotationCoordinator?
    private var rotationObservation: NSKeyValueObservation?

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        let layer = AVCaptureVideoPreviewLayer(session: camera.session)
        layer.videoGravity = .resizeAspectFill
        view.layer.addSublayer(layer)
        previewLayer = layer
        // camera 的回呼型別皆為 @MainActor（派發端已 assumeIsolated），閉包內可直接讀 self / 呼叫 MainActor 方法
        camera.onPayload = { @MainActor [weak self] payload in self?.onPayload?(payload) }
        camera.onState = { @MainActor [weak self] state in self?.onState?(state) }
        camera.onDeviceReady = { @MainActor [weak self] device in self?.setUpRotation(for: device) }
    }

    /// 主執行緒（GroupRideCameraSession 經 DispatchQueue.main + MainActor.assumeIsolated 回呼）
    private func setUpRotation(for device: AVCaptureDevice) {
        guard rotationCoordinator == nil, let previewLayer else { return }
        let coordinator = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: previewLayer)
        rotationCoordinator = coordinator
        applyPreviewRotation(coordinator.videoRotationAngleForHorizonLevelPreview)
        rotationObservation = coordinator.observe(\.videoRotationAngleForHorizonLevelPreview,
                                                  options: [.new]) { [weak self] coord, _ in
            // KVO 回呼執行緒不保證：讀值後切回 main，再以 assumeIsolated 進入 MainActor 呼叫 VC 方法
            let angle = coord.videoRotationAngleForHorizonLevelPreview
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.applyPreviewRotation(angle) }
            }
        }
    }

    private func applyPreviewRotation(_ angle: CGFloat) {
        guard let connection = previewLayer?.connection, connection.isVideoRotationAngleSupported(angle) else { return }
        connection.videoRotationAngle = angle
    }
    // rotationObservation 為 NSKeyValueObservation：VC 釋放時隨之釋放並自動 invalidate

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        previewLayer?.frame = view.bounds
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        camera.start()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        camera.stop()
    }
}

/// metadata delegate（獨立 NSObject，於 metadataQueue 回呼；不碰 UI）
private final class GroupRideMetadataHandler: NSObject, AVCaptureMetadataOutputObjectsDelegate {
    var onPayload: ((String) -> Void)?

    func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput metadataObjects: [AVMetadataObject],
                        from connection: AVCaptureConnection) {
        for obj in metadataObjects {
            guard let code = obj as? AVMetadataMachineReadableCodeObject, code.type == .qr,
                  let s = code.stringValue, !s.isEmpty else { continue }
            onPayload?(s)
            return
        }
    }
}

// MARK: - SwiftUI 包裝

struct GroupRideQRScannerView: UIViewControllerRepresentable {
    let onPayload: @MainActor (String) -> Void
    let onState: @MainActor (GroupRideCameraState) -> Void

    func makeUIViewController(context: Context) -> GroupRideQRScannerViewController {
        let vc = GroupRideQRScannerViewController()
        vc.onPayload = onPayload
        vc.onState = onState
        return vc
    }

    func updateUIViewController(_ vc: GroupRideQRScannerViewController, context: Context) {
        vc.onPayload = onPayload
        vc.onState = onState
    }
}

// MARK: - 掃碼 sheet

@MainActor
struct GroupRideScanSheet: View {
    @ObservedObject var controller: GroupRideController
    let ride: GroupRide
    let mode: GroupRideScanMode

    @Environment(\.dismiss) private var dismiss
    @Environment(\.dsAccent) private var accent
    @Environment(\.openURL) private var openURL

    @State private var cameraState: GroupRideCameraState = .checking
    @State private var feedback: GroupRideScanFeedback? = nil
    @State private var isHandling = false
    @State private var debouncer = GroupRideScanDebouncer()

    var body: some View {
        NavigationStack {
            ZStack {
                Color.black.ignoresSafeArea()
                GroupRideQRScannerView(onPayload: { handle($0) }, onState: { cameraState = $0 })
                    .ignoresSafeArea()
                overlay
            }
            .navigationTitle(mode.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("關閉") { dismiss() }
                }
            }
        }
    }

    @ViewBuilder
    private var overlay: some View {
        VStack(spacing: DSSpacing.md) {
            switch cameraState {
            case .checking:
                Spacer()
                ProgressView().tint(.white)
                Spacer()
            case .denied:
                Spacer()
                messageCard(icon: "camera.fill",
                            text: "無法使用相機：請到「設定」允許零撞牆使用相機，才能掃碼點名。") {
                    Button("前往設定") {
                        if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                    }
                    .buttonStyle(PrimaryPillButtonStyle(tint: accent.color, onTint: accent.onColor))
                }
                Spacer()
            case .unavailable(let msg):
                Spacer()
                messageCard(icon: "camera.badge.ellipsis", text: msg) { EmptyView() }
                Spacer()
            case .ready:
                RoundedRectangle(cornerRadius: DSRadius.md)
                    .stroke(Color.white.opacity(0.85), lineWidth: 3)
                    .frame(width: 240, height: 240)
                    .padding(.top, DSSpacing.xl)
                    .accessibilityHidden(true)
                Text(mode.instruction)
                    .font(DSFont.bodySmall)
                    .foregroundStyle(.white)
                    .multilineTextAlignment(.center)
                Spacer()
                feedbackCard
            }
        }
        .padding(DSSpacing.md)
    }

    @ViewBuilder
    private var feedbackCard: some View {
        if isHandling {
            HStack(spacing: DSSpacing.sm) {
                ProgressView()
                Text("處理中…").foregroundStyle(DSColor.onSurface)
            }
            .frame(maxWidth: .infinity)
            .padding(DSSpacing.md)
            .background(RoundedRectangle(cornerRadius: DSRadius.md).fill(DSColor.surface))
        } else if let feedback {
            VStack(alignment: .leading, spacing: DSSpacing.sm) {
                Label(feedback.banner.text, systemImage: GroupRideFormat.bannerIcon(feedback.banner.tone))
                    .font(DSFont.bodySmall)
                    .foregroundStyle(GroupRideFormat.bannerColor(feedback.banner.tone))
                if let code = feedback.otherRideCode {
                    Button("前往約騎 \(code)") {
                        dismiss()
                        controller.openOtherRide(code: code)
                    }
                    .buttonStyle(SecondaryPillButtonStyle(tint: accent.color))
                }
                if feedback.finished {
                    Button("完成") { dismiss() }
                        .buttonStyle(PrimaryPillButtonStyle(tint: accent.color, onTint: accent.onColor))
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(DSSpacing.md)
            .background(RoundedRectangle(cornerRadius: DSRadius.md).fill(DSColor.surface))
        }
    }

    private func messageCard<Actions: View>(icon: String, text: String,
                                            @ViewBuilder actions: () -> Actions) -> some View {
        VStack(spacing: DSSpacing.md) {
            Image(systemName: icon).font(.largeTitle).foregroundStyle(DSColor.secondaryText)
            Text(text)
                .font(DSFont.bodySmall)
                .foregroundStyle(DSColor.onSurface)
                .multilineTextAlignment(.center)
            actions()
        }
        .padding(DSSpacing.lg)
        .background(RoundedRectangle(cornerRadius: DSRadius.md).fill(DSColor.surface))
    }

    /// 主執行緒（GroupRideQRScannerViewController 已切回 main）
    private func handle(_ payload: String) {
        // 自我點名已完成（finished）：相機仍在跑，後續掃描結果一律忽略，避免把「點名完成」卡洗掉
        guard feedback?.finished != true else { return }
        guard !isHandling, debouncer.shouldAccept(payload, now: Date()) else { return }
        isHandling = true
        Task {
            let result = await controller.handleScan(payload: payload, ride: ride, mode: mode)
            feedback = result
            isHandling = false
            if result.finished { UINotificationFeedbackGenerator().notificationOccurred(.success) }
        }
    }
}

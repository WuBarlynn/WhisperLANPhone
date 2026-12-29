import SwiftUI
import VisionKit
import AVFoundation
import WhisperLANTransport

struct PairingScannerView: View {
    let onPair: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @State private var authorization = AVCaptureDevice.authorizationStatus(for: .video)
    @State private var candidate: String?
    @State private var offer: PairingOffer?
    @State private var message: String?
    @State private var cameraFailed = false
    var body: some View {
        NavigationStack {
            VStack(spacing: 16) {
                if let offer, let candidate {
                    Text("识别到 Mac 配对请求").font(.headline)
                    Text((try? PeerEndpoint(host: offer.host, port: offer.port).display) ?? offer.host)
                        .textSelection(.enabled)
                    Text("Mac 标识：\(offer.macId.uuidString.prefix(8))").font(.caption)
                    Text("确认这是您 Mac 上刚生成的二维码，然后发起配对，并在 Mac 点击 Allow。")
                    Button("向这台 Mac 发起配对") { onPair(candidate); dismiss() }
                        .buttonStyle(.borderedProminent).disabled(phase != .active)
                    Button("重新扫描") { self.offer = nil; self.candidate = nil; message = nil }
                        .disabled(phase != .active)
                } else if !DataScannerViewController.isSupported {
                    Text("此设备不支持相机扫码。请返回并粘贴 Mac 配对文本。")
                } else if authorization == .denied || authorization == .restricted {
                    Text("相机访问未获允许。您可以返回粘贴配对文本，或在系统设置中允许相机访问。")
                    Button("打开系统设置") {
                        if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                    }
                } else if authorization == .authorized && phase == .active && !cameraFailed {
                    if DataScannerViewController.isAvailable {
                        PairingCamera(onPayload: accept, onFailure: {
                            cameraFailed = true; message = "相机暂不可用。请关闭此页后重试，或返回粘贴配对文本。"
                        })
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                    } else {
                        Text("相机扫码暂不可用。请返回粘贴配对文本。")
                    }
                } else if authorization == .notDetermined {
                    ProgressView("正在请求相机权限…")
                } else if phase != .active {
                    Text("扫描已暂停；返回前台后继续。")
                }
                if let message { Text(message).font(.callout).foregroundStyle(.secondary) }
                Text("对准 WhisperCaption 设置中的配对二维码。二维码 120 秒有效；相机仅用于扫码，不保存照片。")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer(minLength: 0)
            }
            .padding()
            .navigationTitle("扫描 Mac 配对码")
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } } }
            .task {
                guard DataScannerViewController.isSupported else { return }
                if AVCaptureDevice.authorizationStatus(for: .video) == .notDetermined {
                    _ = await AVCaptureDevice.requestAccess(for: .video)
                }
                guard !Task.isCancelled else { return }
                authorization = AVCaptureDevice.authorizationStatus(for: .video)
            }
            .onChange(of: phase) { _, phase in
                if phase == .active { authorization = AVCaptureDevice.authorizationStatus(for: .video) }
                if phase == .background { candidate = nil; offer = nil; message = nil }
            }
            .onDisappear { candidate = nil; offer = nil }
        }
    }
    private func accept(_ text: String) -> Bool {
        guard phase == .active, candidate == nil else { return false }
        do {
            offer = try PairingOffer.parse(text); candidate = text; message = nil; return true
        } catch {
            message = "这不是有效的 WhisperCaption 配对码。请在 Mac 重新点击 Pair iPhone。"
            return false
        }
    }
}

private struct PairingCamera: UIViewControllerRepresentable {
    let onPayload: (String) -> Bool
    let onFailure: () -> Void
    func makeCoordinator() -> Coordinator { Coordinator(onPayload: onPayload, onFailure: onFailure) }
    func makeUIViewController(context: Context) -> CameraContainer {
        CameraContainer(coordinator: context.coordinator)
    }
    func updateUIViewController(_ controller: CameraContainer, context: Context) {
        context.coordinator.onPayload = onPayload; context.coordinator.onFailure = onFailure
    }
    static func dismantleUIViewController(_ controller: CameraContainer, coordinator: Coordinator) {
        coordinator.enabled = false; controller.scanner.delegate = nil; controller.scanner.stopScanning()
    }
    @MainActor final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        var onPayload: (String) -> Bool
        var onFailure: () -> Void
        var enabled = true
        private var lastPayload: String?
        init(onPayload: @escaping (String) -> Bool, onFailure: @escaping () -> Void) {
            self.onPayload = onPayload; self.onFailure = onFailure
        }
        func dataScanner(_ scanner: DataScannerViewController, didAdd addedItems: [RecognizedItem], allItems: [RecognizedItem]) { receive(addedItems, scanner) }
        func dataScanner(_ scanner: DataScannerViewController, didUpdate updatedItems: [RecognizedItem], allItems: [RecognizedItem]) { receive(updatedItems, scanner) }
        func dataScanner(_ scanner: DataScannerViewController, becameUnavailableWithError error: DataScannerViewController.ScanningUnavailable) {
            guard enabled else { return }; enabled = false; scanner.stopScanning(); onFailure()
        }
        private func receive(_ items: [RecognizedItem], _ scanner: DataScannerViewController) {
            guard enabled else { return }
            for item in items {
                guard case .barcode(let barcode) = item, let text = barcode.payloadStringValue,
                      text.utf8.count <= 4096, text != lastPayload else { continue }
                lastPayload = text
                if onPayload(text) { enabled = false; scanner.stopScanning(); return }
            }
        }
    }
    @MainActor final class CameraContainer: UIViewController {
        let scanner = DataScannerViewController(recognizedDataTypes: [.barcode(symbologies: [.qr])],
            qualityLevel: .balanced, recognizesMultipleItems: false, isHighFrameRateTrackingEnabled: false,
            isPinchToZoomEnabled: true, isGuidanceEnabled: true, isHighlightingEnabled: true)
        private let coordinator: Coordinator
        init(coordinator: Coordinator) {
            self.coordinator = coordinator
            super.init(nibName: nil, bundle: nil); scanner.delegate = coordinator
        }
        required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }
        override func viewDidLoad() {
            super.viewDidLoad()
            addChild(scanner); view.addSubview(scanner.view); scanner.view.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                scanner.view.leadingAnchor.constraint(equalTo: view.leadingAnchor), scanner.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
                scanner.view.topAnchor.constraint(equalTo: view.topAnchor), scanner.view.bottomAnchor.constraint(equalTo: view.bottomAnchor)
            ])
            scanner.didMove(toParent: self)
        }
        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            guard coordinator.enabled else { return }
            do { try scanner.startScanning() }
            catch { coordinator.enabled = false; coordinator.onFailure() }
        }
        override func viewWillDisappear(_ animated: Bool) {
            scanner.stopScanning(); super.viewWillDisappear(animated)
        }
    }
}

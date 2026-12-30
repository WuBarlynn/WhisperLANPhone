import SwiftUI
import UIKit
import UniformTypeIdentifiers
import WhisperLANCore
import WhisperLANTransport

@main struct WhisperLANPhoneApp: App {
    @Environment(\.scenePhase) private var phase
    @StateObject private var client = LANClient()
    @StateObject private var translator = PhoneTranslator()
    @StateObject private var controller = PhoneModelController()
    @AppStorage("remoteSegmentSeconds.v1") private var segmentSeconds = 8
    @AppStorage("remoteLivePreview.v1") private var livePreview = true
    @AppStorage("phone.automaticReconnect.v1") private var automaticReconnect = true
    var body: some Scene {
        WindowGroup {
            PhoneView(controller: controller, client: client, translator: translator, segmentSeconds: $segmentSeconds, livePreview: $livePreview)
                .onAppear {
                    applySegmentation(); controller.bind(client); applyThermalState()
                    client.translationState = { source, target in
                        switch translator.pairStates[PhoneTranslator.key(source, target)] {
                        case .ready: return "ready"
                        case .failed: return "unsupported"
                        default: return "downloadable"
                        }
                    }
                    client.automaticReconnectEnabled = automaticReconnect
                    client.translateText = { text, source, target in try await translator.translate(text, source: source, target: target) }
#if DEBUG
                    if ProcessInfo.processInfo.arguments.contains("--phone-ui-fixture") { client.captionFeed.loadInterfaceFixture() }
#endif
                }
                .background { PhoneTranslationHost(translator: translator) }
                .onChange(of: automaticReconnect) { _, value in client.automaticReconnectEnabled = value }
                .onChange(of: segmentSeconds) { _, _ in applySegmentation() }
                .onChange(of: livePreview) { _, _ in applySegmentation() }
                .onChange(of: phase, initial: true) { _, phase in
                    // Foreground compute companion: keep the screen on, including model preparation.
                    // System interruptions, backgrounding, and manual locking retain their normal behavior.
                    UIApplication.shared.isIdleTimerDisabled = phase == .active
                    if phase == .active { client.setForeground(true); controller.activate(); translator.setForeground(true); applyThermalState() }
                    if phase == .background {
                        translator.setForeground(false)
                        client.setForeground(false)
                        controller.background()
                    }
                }
                .onDisappear { UIApplication.shared.isIdleTimerDisabled = false }
                .onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)) { _ in
                    translator.setForeground(false)
                    client.disconnect()
                    controller.background()
                    controller.status = "收到系统内存警告，已请求停止并卸载模型。请重新进入 App 后选择较小模型。"
                }
                .onReceive(NotificationCenter.default.publisher(for: ProcessInfo.thermalStateDidChangeNotification)) { _ in
                    applyThermalState()
                }
        }
    }
    private func applyThermalState() {
        let thermal = ProcessInfo.processInfo.thermalState
        client.thermalConstrained = thermal == .serious || thermal == .critical
        if thermal == .critical {
            translator.setForeground(false)
            client.disconnect()
            controller.background()
            controller.status = "设备热状态已达 critical，已请求停止并卸载。冷却后重新进入 App。"
        }
    }
    private func applySegmentation() {
        let choice = AudioSegmentation(rawValue: segmentSeconds) ?? .seconds8
        segmentSeconds = choice.rawValue; client.segmentation = choice; client.livePreview = livePreview
    }
}

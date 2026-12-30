import SwiftUI
import Translation
import WhisperLANTransport

/// A single run loop owns this non-Sendable iOS 18 session. No SDK instance is
/// stored on the observable UI object or shared with another translating task.
private final class OwnedTranslationSession: @unchecked Sendable {
    private let session: TranslationSession
    init(_ session: TranslationSession) { self.session = session }
    func prepare() async throws { try await session.prepareTranslation() }
    func translate(_ text: String) async throws -> String { try await session.translate(text).targetText }
}

/// Only the translation host is remounted when a session needs replacing.
/// Capture the ID alongside the configuration, before SwiftUI starts the task.
struct PhoneTranslationHost: View {
    @ObservedObject var translator: PhoneTranslator

    var body: some View {
        if let plan = translator.plan {
            Color.clear.frame(width: 0, height: 0)
                .translationTask(plan.configuration) { session in
                    await translator.run(session, planID: plan.id)
                }
                .id(plan.id)
        }
    }
}

/// SwiftUI owns the Apple session (iOS 18 API). One job, no text backlog.
@MainActor final class PhoneTranslator: ObservableObject {
    fileprivate struct SessionPlan {
        let id = UUID()
        let key: String
        let configuration: TranslationSession.Configuration
        // One wake-up also covers a request arriving before prepare() returns.
        let wake = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    }
    enum PairState: Equatable { case unknown, preparing, ready, failed, unsupported }
    @Published fileprivate private(set) var plan: SessionPlan?
    @Published private(set) var status = "翻译由手机本地完成，首次使用需同意下载系统语言包。"
    @Published private(set) var pairStates: [String: PairState] = [:]
    private var foreground = true
    private var decoding = false

    static func key(_ source: String, _ target: String) -> String { source + ">" + target }
    var pairSummary: String {
        let ordered = ["en>zh-Hans", "zh-Hans>en"]
        return ordered.map { key in
            let label = key.replacingOccurrences(of: ">", with: " → ")
            switch pairStates[key] ?? .unknown {
            case .ready: return "\(label)：已就绪"
            case .preparing: return "\(label)：正在准备"
            case .failed: return "\(label)：不可用"
            case .unsupported: return "\(label)：系统不支持"
            case .unknown: return "\(label)：等待首条字幕"
            }
        }.joined(separator: " · ")
    }
    private struct Job {
        let id: UUID
        let text: String
        let continuation: CheckedContinuation<String, Error>
    }
    private var job: Job?

    func translate(_ text: String, source: String, target: String) async throws -> String {
        try Task.checkCancellation()
        guard foreground, job == nil, !decoding else { throw TransportError.notReady }
        if source == target { return text }
        let id = UUID(), key = Self.key(source, target)
        guard source == "en" || source == "zh-Hans", target == "en" || target == "zh-Hans" else {
            throw TransportError.invalidMessage
        }
        guard pairStates[key] != .failed, pairStates[key] != .unsupported else { throw TransportError.notReady }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                job = Job(id: id, text: text, continuation: continuation)
                if plan?.key != key {
                    plan?.wake.continuation.finish()
                    plan = SessionPlan(key: key, configuration: .init(
                        source: Locale.Language(identifier: source), target: Locale.Language(identifier: target)))
                    pairStates[key] = .preparing
                }
                status = "正在准备或执行本地翻译（\(source) → \(target)）"
                plan?.wake.continuation.yield(())
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.cancel(id) }
        }
    }

    func retry() {
        for (key, state) in pairStates where state == .failed { pairStates[key] = .unknown }
        status = "下一条字幕将重新准备本地翻译。"
    }

    private func invalidatePlan() {
        plan?.wake.continuation.finish()
        plan = nil
    }

    private func cancel(_ id: UUID) {
        guard let current = job, current.id == id else { return }
        job = nil
        invalidatePlan()
        status = "翻译请求已取消或超时，下一条字幕会重新准备。首次使用请完成系统语言包下载。"
        current.continuation.resume(throwing: CancellationError())
    }

    func setForeground(_ active: Bool) {
        foreground = active
        if !active {
            if let job { cancel(job.id) } else { invalidatePlan() }
            status = "翻译已暂停"
        }
    }

    fileprivate func run(_ session: TranslationSession, planID: UUID) async {
        guard let active = plan, active.id == planID, foreground else { return }
        let owned = OwnedTranslationSession(session)
        do {
            try Task.checkCancellation()
            try await owned.prepare()
            pairStates[active.key] = .ready
            for await _ in active.wake.stream {
                try Task.checkCancellation()
                guard plan?.id == planID, foreground else { return }
                guard let current = job, !decoding else { continue }
                // Only the actual framework call releases this reservation, even
                // if cancellation already resumed the caller's continuation.
                decoding = true
                defer { decoding = false }
                let response = try await owned.translate(current.text)
                try Task.checkCancellation()
                guard plan?.id == planID, job?.id == current.id else { return }
                job = nil
                status = "本地翻译已完成，正在交给连接服务回传。"
                current.continuation.resume(returning: response)
            }
            // Cancellation while idle ends AsyncStream without throwing.
            throw CancellationError()
        } catch {
            guard plan?.id == planID else { return }
            let current = job
            job = nil
            invalidatePlan()
            if Task.isCancelled || error is CancellationError {
                status = "翻译会话已中断，下一条字幕会重新准备。"
                current?.continuation.resume(throwing: CancellationError())
            } else {
                pairStates[active.key] = .failed
                status = "翻译未就绪，请允许系统语言包下载，或检查语言支持后重试。另一方向不受影响。"
                current?.continuation.resume(throwing: error)
            }
        }
    }
}

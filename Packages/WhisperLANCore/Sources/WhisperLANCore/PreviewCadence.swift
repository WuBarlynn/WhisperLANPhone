import Foundation

/// Audio-time spacing between cumulative previews. This is a conservative load
/// heuristic, not a promise of wall-clock latency or a measurement of throughput.
public struct PreviewCadence: Sendable {
    public private(set) var intervalSeconds = 1
    public var minimumSamples: Int { intervalSeconds * 16000 }
    private var estimatedDecodeSeconds: Double?
    private var recoveryObservations = 0
    private let sourceCount: Int

    public init(sourceCount: Int) { self.sourceCount = min(2, max(1, sourceCount)) }

    public mutating func record(decodeSeconds: Double) {
        guard decodeSeconds.isFinite, decodeSeconds >= 0 else { return }
        let estimate = estimatedDecodeSeconds.map { max(decodeSeconds, $0 * 0.5 + decodeSeconds * 0.5) } ?? decodeSeconds
        estimatedDecodeSeconds = estimate
        // Reserve headroom for the other source and final decodes. Finals are never gated.
        let budget = estimate * Double(sourceCount) * 2
        let desired = budget <= 1 ? 1 : budget <= 2 ? 2 : 4
        if desired > intervalSeconds {
            intervalSeconds = desired; recoveryObservations = 0
        } else if desired < intervalSeconds {
            recoveryObservations += 1
            if recoveryObservations >= 3 {
                intervalSeconds = intervalSeconds == 4 ? 2 : 1
                recoveryObservations = 0
            }
        } else { recoveryObservations = 0 }
    }
}

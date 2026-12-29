import Foundation
import WhisperLANCore

/// Local, transient diagnostics. Never carries transcript text, PCM or pairing credentials.
public struct MediaStatistics: Sendable {
    public let segmentation: AudioSegmentation
    public let livePreview: Bool
    public internal(set) var interimUpdates = 0
    public internal(set) var tokenUpdates = 0
    public internal(set) var reusedFinals = 0
    public internal(set) var systemQueuedFinalSamples = 0
    public internal(set) var microphoneQueuedFinalSamples = 0
    public internal(set) var supersededPreviews = 0
    public internal(set) var previewIntervalSeconds = 1
    public internal(set) var thermalConstrained = false
    public internal(set) var lastReusedFinal = false
    public internal(set) var lastWasFinal = true
    public internal(set) var systemWaitingSamples = 0
    public internal(set) var microphoneWaitingSamples = 0
    public internal(set) var decodingSource: AudioSource?
    public internal(set) var completedSegments = 0
    public internal(set) var lastAudioSeconds: Double?
    public internal(set) var lastDecodeSeconds: Double?
    public internal(set) var lastSource: AudioSource?
    public var lastRTF: Double? {
        guard let audio = lastAudioSeconds, audio > 0, let decode = lastDecodeSeconds else { return nil }
        return decode / audio
    }
    init(segmentation: AudioSegmentation, livePreview: Bool = false) {
        self.segmentation = segmentation; self.livePreview = livePreview
    }
}

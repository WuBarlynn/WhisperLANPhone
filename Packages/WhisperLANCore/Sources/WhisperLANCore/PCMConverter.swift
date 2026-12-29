import AVFoundation

public enum AudioConversionError: Error { case invalidFormat, formatChanged, conversionFailed }

// AVAudioConverter invokes its input provider synchronously. A lock also enforces single delivery
// if the SDK changes its callback scheduling; the buffer is immutable throughout conversion.
private final class ConverterInput: @unchecked Sendable {
    private let lock = NSLock()
    private var buffer: AVAudioPCMBuffer?
    init(_ buffer: AVAudioPCMBuffer) { self.buffer = buffer }
    func take() -> AVAudioPCMBuffer? { lock.withLock { defer { buffer = nil }; return buffer } }
}

/// Serial-owner streaming resampler. A format change ends this stream rather than silently resetting time.
public final class PCMConverter {
    private var converter: AVAudioConverter?
    private let outputFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000,
                                             channels: 1, interleaved: false)!
    public init() {}

    public func convert(_ input: AVAudioPCMBuffer) throws -> [Int16] {
        guard input.frameLength > 0, input.format.sampleRate >= 8_000,
              input.format.sampleRate <= 192_000, input.format.channelCount <= 8,
              input.frameLength <= 16_384 else { throw AudioConversionError.invalidFormat }
        if let converter, converter.inputFormat != input.format { throw AudioConversionError.formatChanged }
        if converter == nil {
            converter = AVAudioConverter(from: input.format, to: outputFormat)
            converter?.downmix = true
        }
        guard let converter else { throw AudioConversionError.invalidFormat }
        let capacity = AVAudioFrameCount(ceil(Double(input.frameLength) * 16_000 / input.format.sampleRate)) + 512
        guard let output = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: capacity) else {
            throw AudioConversionError.conversionFailed
        }
        let provider = ConverterInput(input)
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, state in
            guard let buffer = provider.take() else { state.pointee = .noDataNow; return nil }
            state.pointee = .haveData; return buffer
        }
        guard error == nil, status != .error, let samples = output.floatChannelData?[0] else {
            throw error ?? AudioConversionError.conversionFailed
        }
        return UnsafeBufferPointer(start: samples, count: Int(output.frameLength)).map(PCMFrame.quantize)
    }

    public func finish() throws -> [Int16] {
        guard let converter else { return [] }
        var result: [Int16] = []
        // Bounded drain: converter latency must never create an unbounded work loop.
        for _ in 0..<8 {
            let output = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: 4096)!
            var error: NSError?
            let status = converter.convert(to: output, error: &error) { _, state in
                state.pointee = .endOfStream; return nil
            }
            guard error == nil, status != .error else { throw error ?? AudioConversionError.conversionFailed }
            if let samples = output.floatChannelData?[0] {
                result += UnsafeBufferPointer(start: samples, count: Int(output.frameLength)).map(PCMFrame.quantize)
            }
            if status == .endOfStream { return result }
        }
        throw AudioConversionError.conversionFailed
    }
}

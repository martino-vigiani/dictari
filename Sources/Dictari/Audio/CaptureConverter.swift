import Accelerate
import AVFoundation

/// Chooses which channel of a multi-channel input to record.
///
/// `AVAudioConverter` cannot be left to do it: from three channels up it maps none of them to
/// mono and returns digital silence without an error, and from stereo it reads only the left, so
/// a microphone on input 2 of an audio interface is never heard. Averaging the channels would
/// divide a lone microphone by their number and push it below the VAD's onset level.
///
/// The choice is sticky: another channel takes over only when it is clearly louder, measured on
/// decaying peaks, so a stereo microphone does not hop between its two sides.
struct InputChannelPicker {
    /// 6 dB.
    private static let takeoverRatio: Float = 2
    /// How fast a channel's past peaks are forgotten.
    private static let decaySeconds: Double = 0.5

    private var peaks: [Float]
    private(set) var selected = 0

    init(channelCount: Int) {
        peaks = [Float](repeating: 0, count: max(1, channelCount))
    }

    /// Feeds one buffer and returns the channel to record from it. `peak` gives a channel's
    /// largest magnitude in this buffer. Allocation-free: it runs on the audio thread.
    mutating func pick(bufferSeconds: Double, peak: (Int) -> Float) -> Int {
        let decay = Float(exp(-bufferSeconds / Self.decaySeconds))
        var loudest = selected
        for channel in peaks.indices {
            peaks[channel] = max(peak(channel), peaks[channel] * decay)
            if peaks[channel] > peaks[loudest] { loudest = channel }
        }
        if peaks[loudest] > peaks[selected] * Self.takeoverRatio { selected = loudest }
        return selected
    }
}

/// Converts the tap's buffers to 16 kHz mono on the realtime thread.
///
/// Every buffer it needs is allocated once per session: allocating an `AVAudioPCMBuffer` per tap
/// callback was a heap allocation ~47×/s on a thread that must not allocate. `@unchecked
/// Sendable` is justified because it is touched only inside the tap callback, and AVFAudio
/// serialises those — one callback at a time, one thread at a time.
final class CaptureConverter: @unchecked Sendable {
    private let converter: AVAudioConverter
    private let targetFormat: AVAudioFormat
    private let output: AVAudioPCMBuffer?
    /// One channel at the input's own rate. Nil for a mono input, which is converted directly.
    private let mono: AVAudioPCMBuffer?
    private var picker: InputChannelPicker

    /// - Parameter maximumFrames: input frames the pooled buffers hold. The tap's buffer size is
    ///   only a preference, so a larger callback takes a slow path that allocates.
    init?(from inputFormat: AVAudioFormat, to targetFormat: AVAudioFormat, maximumFrames: AVAudioFrameCount) {
        var source = inputFormat
        // The input node always delivers Float32. Were another format ever to appear, channel 0
        // still beats the converter's silence.
        let picksChannel = inputFormat.channelCount > 1 && inputFormat.commonFormat == .pcmFormatFloat32
        if picksChannel {
            guard let single = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: inputFormat.sampleRate,
                                             channels: 1, interleaved: false) else { return nil }
            source = single
        }
        guard let converter = AVAudioConverter(from: source, to: targetFormat) else { return nil }
        if source.channelCount > 1 { converter.channelMap = [0] }
        self.converter = converter
        self.targetFormat = targetFormat
        mono = picksChannel ? AVAudioPCMBuffer(pcmFormat: source, frameCapacity: maximumFrames) : nil
        output = AVAudioPCMBuffer(
            pcmFormat: targetFormat,
            frameCapacity: Self.outputCapacity(for: maximumFrames, from: source, to: targetFormat))
        picker = InputChannelPicker(channelCount: Int(inputFormat.channelCount))
    }

    /// Output frames for `frames` of input at the sample-rate ratio, rounded up.
    private static func outputCapacity(for frames: AVAudioFrameCount, from source: AVAudioFormat,
                                       to target: AVAudioFormat) -> AVAudioFrameCount {
        AVAudioFrameCount(Double(frames) * (target.sampleRate / source.sampleRate)) + 16
    }

    /// Hands the converted samples to `body`; the pointer is valid only during the call.
    func convert(_ buffer: AVAudioPCMBuffer, _ body: (UnsafePointer<Float>, Int) -> Void) {
        guard buffer.frameLength > 0, let input = singleChannel(of: buffer) else { return }

        // Reuse the session's pooled buffer; fall back to a one-off allocation only if the
        // system hands us a buffer larger than the pool was sized for (rare, and better a
        // slow callback than dropped audio).
        let capacity = Self.outputCapacity(for: input.frameLength, from: input.format, to: targetFormat)
        let converted: AVAudioPCMBuffer
        if let output, output.frameCapacity >= capacity {
            output.frameLength = 0
            converted = output
        } else if let fresh = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: capacity) {
            converted = fresh
        } else {
            return
        }

        var fed = false
        var error: NSError?
        let status = converter.convert(to: converted, error: &error) { _, outStatus in
            if fed {
                outStatus.pointee = .noDataNow
                return nil
            }
            fed = true
            outStatus.pointee = .haveData
            return input
        }
        guard status != .error, error == nil else { return }

        let frames = Int(converted.frameLength)
        guard frames > 0, let samples = converted.floatChannelData?[0] else { return }
        body(samples, frames)
    }

    private func singleChannel(of buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        guard let mono else { return buffer }
        guard let channels = buffer.floatChannelData else { return nil }
        let frames = buffer.frameLength
        let stride = buffer.stride
        let selected = picker.pick(bufferSeconds: Double(frames) / buffer.format.sampleRate) { channel in
            var peak: Float = 0
            vDSP_maxmgv(channels[channel], vDSP_Stride(stride), &peak, vDSP_Length(frames))
            return peak
        }

        let target: AVAudioPCMBuffer
        if mono.frameCapacity >= frames {
            target = mono
        } else if let fresh = AVAudioPCMBuffer(pcmFormat: mono.format, frameCapacity: frames) {
            target = fresh
        } else {
            return nil
        }
        target.frameLength = frames
        guard let destination = target.floatChannelData?[0] else { return nil }
        let source = channels[selected]
        for frame in 0..<Int(frames) { destination[frame] = source[frame * stride] }
        return target
    }
}

import AVFoundation
import XCTest

/// The tap's conversion to 16 kHz mono, on synthetic buffers: no microphone, no sound.
///
/// Regression: `AVAudioConverter` left to itself returns digital silence from three channels up
/// and reads only the left of a stereo pair, so multi-channel interfaces recorded nothing.
final class CaptureConverterTests: XCTestCase {

    private let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000,
                                       channels: 1, interleaved: false)!

    private func format(channels: UInt32, rate: Double = 48_000) throws -> AVAudioFormat {
        let layout = try XCTUnwrap(AVAudioChannelLayout(
            layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | channels))
        return AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate,
                             interleaved: false, channelLayout: layout)
    }

    /// Feeds a 440 Hz sine through as consecutive tap buffers. `amplitude` gives a channel's
    /// level in each buffer.
    private func convert(
        _ format: AVAudioFormat, buffers: Int = 20, frames: AVAudioFrameCount = 1024,
        maximumFrames: AVAudioFrameCount = 4096, amplitude: (_ channel: Int, _ buffer: Int) -> Float
    ) throws -> [Float] {
        let converter = try XCTUnwrap(CaptureConverter(from: format, to: target, maximumFrames: maximumFrames))
        var output: [Float] = []
        for index in 0..<buffers {
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
            buffer.frameLength = frames
            let channels = try XCTUnwrap(buffer.floatChannelData)
            for channel in 0..<Int(format.channelCount) {
                let level = amplitude(channel, index)
                for frame in 0..<Int(frames) {
                    let time = Double(index * Int(frames) + frame) / format.sampleRate
                    channels[channel][frame] = level * Float(sin(2 * .pi * 440 * time))
                }
            }
            converter.convert(buffer) { samples, count in
                output.append(contentsOf: UnsafeBufferPointer(start: samples, count: count))
            }
        }
        return output
    }

    private func peak(_ samples: [Float]) -> Float { samples.map(abs).max() ?? 0 }

    func testAMicrophoneOnAnyInputOfAnInterfaceIsRecordedAtItsOwnLevel() throws {
        for channelCount in [1, 2, 3, 4, 16] as [UInt32] {
            let format = try format(channels: channelCount)
            for microphone in 0..<Int(channelCount) {
                let samples = try convert(format) { channel, _ in channel == microphone ? 0.3 : 0 }
                XCTAssertEqual(peak(samples), 0.3, accuracy: 0.02, "input \(microphone + 1) of \(channelCount)")
            }
        }
    }

    func testSignalOnEveryChannelIsNotSilence() throws {
        for channelCount in [2, 3, 4, 9] as [UInt32] {
            let samples = try convert(format(channels: channelCount)) { _, _ in 0.3 }
            XCTAssertEqual(peak(samples), 0.3, accuracy: 0.02, "\(channelCount) channels")
        }
    }

    /// The pooled one-channel buffer must not change what the resampler hears.
    func testMultiChannelInputConvertsExactlyLikeAMonoOne() throws {
        let mono = try convert(format(channels: 1, rate: 44_100)) { _, _ in 0.3 }
        let multi = try convert(format(channels: 4, rate: 44_100)) { channel, _ in channel == 2 ? 0.3 : 0 }
        XCTAssertGreaterThan(mono.count, 7_000)
        XCTAssertEqual(mono, multi)
    }

    func testABufferLargerThanThePoolIsNotDropped() throws {
        let samples = try convert(format(channels: 3), frames: 4800, maximumFrames: 1024) { channel, _ in
            channel == 1 ? 0.3 : 0
        }
        XCTAssertEqual(peak(samples), 0.3, accuracy: 0.02)
        XCTAssertEqual(Double(samples.count), 20 * 1600, accuracy: 200)
    }

    // MARK: Channel choice

    func testAStereoMicrophoneDoesNotHopBetweenItsSides() {
        var picker = InputChannelPicker(channelCount: 2)
        for index in 0..<100 {
            let right: Float = index.isMultiple(of: 2) ? 0.35 : 0.15
            XCTAssertEqual(picker.pick(bufferSeconds: 0.02) { $0 == 0 ? 0.2 : right }, 0, "buffer \(index)")
        }
    }

    func testAClearlyLouderChannelTakesOverAtOnceAndKeepsItInPauses() {
        var picker = InputChannelPicker(channelCount: 3)
        XCTAssertEqual(picker.pick(bufferSeconds: 0.02) { _ in 0.001 }, 0)
        XCTAssertEqual(picker.pick(bufferSeconds: 0.02) { $0 == 2 ? 0.3 : 0.001 }, 2)
        // A pause between words: every input is back to its noise.
        for _ in 0..<50 {
            XCTAssertEqual(picker.pick(bufferSeconds: 0.02) { _ in 0.001 }, 2)
        }
    }
}

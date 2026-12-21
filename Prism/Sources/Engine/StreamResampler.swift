import AVFoundation
import Foundation

/// Streaming sample-rate conversion of planar blocks; keeps its filter state between calls.
nonisolated final class StreamResampler {
    private let converter: AVAudioConverter
    private let input: AVAudioFormat
    private let output: AVAudioFormat
    private let ratio: Double
    private var inputBuffer: AVAudioPCMBuffer?
    private var outputBuffer: AVAudioPCMBuffer?
    let channels: Int

    init?(from source: Double, to target: Double, channels: Int) {
        func format(_ rate: Double) -> AVAudioFormat? {
            if channels <= 2 { return AVAudioFormat(standardFormatWithSampleRate: rate, channels: AVAudioChannelCount(channels)) }
            guard let layout = AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | UInt32(channels)) else { return nil }
            return AVAudioFormat(standardFormatWithSampleRate: rate, channelLayout: layout)
        }
        guard let input = format(source), let output = format(target),
              let converter = AVAudioConverter(from: input, to: output) else { return nil }
        converter.sampleRateConverterQuality = AVAudioQuality.high.rawValue
        self.converter = converter
        self.input = input
        self.output = output
        self.channels = channels
        ratio = target / source
    }

    /// Call only before the first conversion of a new stream, never on
    /// interior silence. Both channels must be exactly silent to skip a frame.
    @discardableResult
    static func trimStartupPadding(_ stereo: inout [[Float]]) -> Int {
        guard stereo.count == 2, stereo[0].count == stereo[1].count else { return 0 }
        var start = 0
        while start < stereo[0].count && stereo[0][start] == 0 && stereo[1][start] == 0 { start += 1 }
        if start > 0 {
            stereo[0].removeFirst(start)
            stereo[1].removeFirst(start)
        }
        return start
    }

    func reset() { converter.reset() }

    func process(_ blocks: [[Float]]) -> [[Float]] {
        guard let converted = convert(blocks) else { return [] }
        let count = Int(converted.frameLength)
        return (0..<channels).map { Array(UnsafeBufferPointer(start: converted.floatChannelData![$0], count: count)) }
    }

    /// Resamples `blocks` and writes the planar output directly into `ring` without allocating intermediate arrays.
    func process(_ blocks: [[Float]], into ring: RingBuffer) {
        guard let converted = convert(blocks), converted.frameLength > 0,
              let channelData = converted.floatChannelData else { return }
        ring.write(channelPointers: channelData, frames: Int(converted.frameLength))
    }

    private func convert(_ blocks: [[Float]]) -> AVAudioPCMBuffer? {
        let frames = blocks.first?.count ?? 0
        guard frames > 0 else { return nil }
        let neededIn = AVAudioFrameCount(frames)
        if inputBuffer == nil || inputBuffer!.frameCapacity < neededIn {
            inputBuffer = AVAudioPCMBuffer(pcmFormat: input, frameCapacity: neededIn)
        }
        guard let buffer = inputBuffer else { return nil }
        buffer.frameLength = neededIn
        for c in 0..<channels {
            blocks[c].withUnsafeBufferPointer { buffer.floatChannelData![c].update(from: $0.baseAddress!, count: frames) }
        }
        let neededOut = AVAudioFrameCount(Double(frames) * ratio + 256)
        if outputBuffer == nil || outputBuffer!.frameCapacity < neededOut {
            outputBuffer = AVAudioPCMBuffer(pcmFormat: output, frameCapacity: neededOut)
        }
        guard let converted = outputBuffer else { return nil }
        converted.frameLength = 0
        nonisolated(unsafe) var supplied = false
        var error: NSError?
        converter.convert(to: converted, error: &error) { _, status in
            if supplied { status.pointee = .noDataNow; return nil }
            supplied = true
            status.pointee = .haveData
            return buffer
        }
        return converted
    }
}

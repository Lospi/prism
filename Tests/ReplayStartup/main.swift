import Foundation

// Equivalent taps can deliver the same first note at different offsets within a HAL callback.
let source = (0..<9600).map { Float(sin(Double($0) * 0.17)) * 0.5 }
var right = source
right[0] = Float.leastNormalMagnitude
var reference: [[Float]]?
for offset in 0..<512 {
    let prefix = [Float](repeating: 0, count: offset)
    var block = [prefix + source, prefix + right]
    precondition(StreamResampler.trimStartupPadding(&block) == offset)
    precondition(block == [source, right])
    if offset.isMultiple(of: 13) {
        let converted = StreamResampler(from: 96000, to: 44100, channels: 2)!.process(block)
        precondition(!converted[0].isEmpty)
        if let reference { precondition(converted == reference) }
        reference = converted
    }
}
var silence = [[Float]](repeating: [Float](repeating: 0, count: 512), count: 2)
precondition(StreamResampler.trimStartupPadding(&silence) == 512 && silence == [[], []])
print("PASS 512 stereo offsets, 40 identical 96 kHz conversions, silence")

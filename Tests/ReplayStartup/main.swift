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

// A callback can consume the flush before or after the worker trims startup
// silence. Both orderings must retain only the untrimmed prefix and new input.
for early in [true, false] {
    let boundary = PlaybackBoundary()
    let origin = 5_000_000_000
    let target = origin - 80_000
    let prefix = 2_048
    boundary.publish(output: target, consumed: origin, retained: prefix)
    if early { precondition(boundary.take()!.input == origin - prefix) }
    let padding = 36_288 // 378 ms at 96 kHz
    let kept = 26_688
    let consumed = origin - prefix + padding + kept
    var input = [[Float]](repeating: [Float](repeating: 0, count: padding)
        + [Float](repeating: 0.1, count: kept), count: 2)
    precondition(StreamResampler.trimStartupPadding(&input) == padding)
    boundary.publish(output: target, consumed: consumed, retained: input[0].count)
    let written = consumed + 512
    let latest = boundary.take()!
    precondition(latest.output == target && written - latest.input == kept + 512)
    precondition(boundary.take() == nil)
    // Multiple all-silent reads then a superseding seek must not accumulate
    // a credit against another track.
    boundary.publish(output: target, consumed: consumed + 512)
    boundary.publish(output: target, consumed: consumed + 1024)
    boundary.publish(output: target + 10, consumed: written + 2048)
    precondition(boundary.take()! == (target + 10, written + 2048))
}
print("PASS startup padding, retained input, callback races and superseded seeks")

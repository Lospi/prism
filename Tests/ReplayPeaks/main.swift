import Foundation

let inputRate = 48_000.0
let outputRate = 44_100.0
let blockSize = 480
let blockCount = 30

func peak(_ channels: [[Float]]) -> Float {
    channels.map { $0.map(abs).max() ?? 0 }.max() ?? 0
}

func measure(_ label: String, input: [[Float]]) -> (input: Float, output: Float) {
    guard let resampler = StreamResampler(from: inputRate, to: outputRate, channels: 2) else {
        fatalError("Could not initialize the production resampler")
    }

    var output = [[Float](), [Float]()]
    for start in stride(from: 0, to: blockSize * blockCount, by: blockSize) {
        let block = input.map { Array($0[start..<(start + blockSize)]) }
        let resampled = resampler.process(block)
        precondition(resampled.count == 2 && resampled[0].count == resampled[1].count)
        for channel in output.indices {
            output[channel].append(contentsOf: resampled[channel])
        }
    }

    // Ignore boundaries and converter startup to measure steady-state peaks.
    let margin = Int(outputRate * 0.05)
    precondition(output[0].count > 2 * margin)
    let steadyState = output.map { Array($0.dropFirst(margin).dropLast(margin)) }
    let peaks = (input: peak(input), output: peak(steadyState))
    print(String(format: "%@: %.6f input peak, %.6f resampled peak", label, peaks.input, peaks.output))
    return peaks
}

let frames = 0..<(blockSize * blockCount)
// A 12 kHz sinusoid sampled at 48 kHz with this phase hits ±0.8 at
// every source sample. The 44.1 kHz grid passes closer to its maxima.
let cleanLeft = frames.map { Float(0.8 * sqrt(2) * sin(Double($0) * .pi / 2 + .pi / 4)) }
let clean = measure("Band-limited stereo", input: [cleanLeft, cleanLeft.map { -0.9 * $0 }])
precondition(abs(clean.input - 0.8) < 0.00001 && clean.output > 1.0,
             "Expected the sub-full-scale source samples to resample above full scale")

let overdriven = frames.map { Float(1.25 * sin(2 * .pi * 1_000 * Double($0) / inputRate)) }
let clippedLeft = overdriven.map { min(1, max(-1, $0)) }
let clipped = measure("Hard-clipped stereo", input: [clippedLeft, clippedLeft.map { -$0 }])
precondition(overdriven.filter { abs($0) > 1 }.count > 0 && clipped.input == 1,
             "Expected hard clipping in the source")

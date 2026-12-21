import Foundation

// Reuse the mono Float32 recordings prepared by Tests/ReplayCorpus/run.sh.
let root = URL(fileURLWithPath: CommandLine.arguments[1])
let paths = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
    .filter { $0.pathExtension == "pcm" }.sorted { $0.path < $1.path }
precondition(paths.count >= 100, "Prepare the replay corpus first")

func convert(_ input: [Float], from: Double, to: Double) -> [Float] {
    StreamResampler(from: from, to: to, channels: 2)!.process([input, input])[0]
}

struct RouteResult {
    var first = 0
    var recovered = 0
    var missed = 0

    mutating func test(_ matcher: ReplayMatcher, query: [Float], offset: Int) {
        // 250 ms acquisition followed by independent 100 ms verification.
        // Deliberately lag the hint by 86 ms. Never accept a different passage.
        for start in [0, 22_050, 66_150, 110_250, 154_350] {
            let end = start + 11_025
            guard end + 4_410 <= query.count else { break }
            let expected = offset + start
            let result = matcher.acquire(Array(query[start..<end]), playhead: max(0, expected - 3800))
            guard case .success(let match) = result else { continue }
            precondition(abs(match.frame - expected) <= 1, "Wrong passage")
            let proof = Array(query[end..<(end + 4_410)])
            let next = match.frame + end - start
            guard matcher.verify(proof, at: next)?.frame == next else { continue }
            if start == 0 { first += 1 } else { recovered += 1 }
            return
        }
        missed += 1
    }
}
var late = RouteResult(), switched = RouteResult()
var previous = try Data(contentsOf: paths.last!).withUnsafeBytes {
    Array($0.bindMemory(to: Float.self).prefix(11_025))
}
for (index, path) in paths.enumerated() {
    let audio = try Data(contentsOf: path).withUnsafeBytes {
        Array($0.bindMemory(to: Float.self).prefix(44_100 * 8))
    }
    let device = convert(audio, from: 44_100, to: 96_000)
    let reference = convert(device, from: 96_000, to: 44_100)
    let matcher = ReplayMatcher(reference: reference, sampleRate: 44_100)
    if case .success = matcher.acquire(previous, playhead: 0) {
        fatalError("A plausible hint admitted an unrelated recording")
    }
    previous = Array(audio.prefix(11_025))
    let skip = 8352 + index % 320
    late.test(matcher, query: convert(Array(device.dropFirst(skip)), from: 96_000, to: 44_100),
              offset: Int((Double(skip) * 44_100 / 96_000).rounded()))
    let other = convert(audio, from: 44_100, to: 48_000)
    let mid = 96_000 + index % 160
    switched.test(matcher, query: convert(Array(other.dropFirst(mid)), from: 48_000, to: 44_100),
                  offset: Int((Double(mid) * 44_100 / 48_000).rounded()))
}
print("Late 96 kHz", late, "96 to 48 kHz", switched)
precondition(late.missed == 0 && switched.missed == 0)

// At 96 kHz two callbacks put the next conversion 0.4 model frames
// off the original grid. Reuse only independently verified phase.
var recoveredOnsets = 0, recoveredWindows = 0
for path in paths.prefix(20) {
    let audio = try Data(contentsOf: path).withUnsafeBytes {
        Array($0.bindMemory(to: Float.self).prefix(44_100 * 8))
    }
    let device = convert(audio, from: 44_100, to: 96_000)
    let ref = convert(device, from: 96_000, to: 44_100)
    let query = convert(Array(device.dropFirst(1_024)), from: 96_000, to: 44_100)
    let matcher = ReplayMatcher(reference: ref, sampleRate: 44_100)
    for start in stride(from: 4_410, to: query.count - 35_000, by: 2_822) {
        let frame = start + 470
        let full = Array(query[start..<(start + 33_075)])
        var proof = ReplayMatcher.PhaseHistory()
        guard case .success(let found) = matcher.explainVerification(full, at: frame, history: &proof),
              found.frame == frame else { continue }
        for offset in [0, full.count] {
            let length = offset == 0 ? 2_646 : 2_822
            let position = frame + offset
            guard position + length + 1 < ref.count, start + offset + length <= query.count else { continue }
            let samples = Array(query[(start + offset)..<(start + offset + length)])
            var history = proof
            guard case .success(let hit) = matcher.explainVerification(samples, at: position, history: &history),
                  hit.frame == position, matcher.verify(samples, at: position)?.frame != position else { continue }
            precondition(hit.confidence >= 0.99)
            if offset == 0 { recoveredOnsets += 1 } else { recoveredWindows += 1 }
            let seek = Array(ref[(position + 1)..<(position + 1 + length)])
            let splice = Array(samples.prefix(400)) + Array(samples.dropFirst(400).reversed())
            let filtered = zip(samples, samples.dropFirst() + [0]).map { ($0 + $1) * 0.5 }
            for invalid in [seek, splice, filtered] {
                var check = proof
                if case .success(let match) = matcher.explainVerification(invalid, at: position, history: &check) {
                    precondition(match.frame != position, "Phase admitted a seek, splice or EQ change")
                }
            }
        }
    }
}
print("Phase recovered onsets", recoveredOnsets, "adjacent windows", recoveredWindows)
precondition(recoveredOnsets > 0 && recoveredWindows > 0)

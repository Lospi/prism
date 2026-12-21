import Foundation
import CryptoKit

// Input is mono 44.1 kHz Float32, decoded once and again through a 48 kHz round trip.
let root = URL(fileURLWithPath: CommandLine.arguments[1])
let files = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
    .filter { $0.pathExtension == "pcm" }.sorted { $0.path < $1.path }
guard files.count >= 100 else { fatalError("Expected at least 100 distinct recordings") }
func samples(_ url: URL) throws -> [Float] {
    try Data(contentsOf: url).withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
}
struct CorpusResult {
    var hits = [Double]()
    var misses = 0
    var wrong = 0
    mutating func test(_ matcher: ReplayMatcher, _ audio: [Float], at start: Int, known: Bool = false) {
        let began = DispatchTime.now().uptimeNanoseconds
        for ms in [100,120,130,140,150,250,350,500] {
            let count = ms * 441 / 10
            let input = Array(audio[start..<start+count])
            let match = known ? matcher.verify(input, at: start) : matcher.match(input)
            if let match {
                if match.frame != start { wrong += 1; return }
                hits.append(Double(ms) + Double(DispatchTime.now().uptimeNanoseconds - began) / 1e6)
                return
            }
        }
        misses += 1
    }
    func report(_ label: String) {
        let sorted = hits.sorted()
        let p95 = sorted.isEmpty ? -1 : sorted[Int(ceil(Double(sorted.count)*0.95))-1]
        print(label, "hits", hits.count, "misses", misses, "wrong", wrong,
              "within 150 ms", hits.filter { $0 <= 150 }.count, "successful P95 ms", p95)
    }
}
var opening = CorpusResult(), seek = CorpusResult(), converted = CorpusResult(), wrongSong = 0
var seen = Set<SHA256.Digest>()
var previous = try samples(files.last!)
for url in files {
    let audio = try samples(url)
    guard seen.insert(audio.withUnsafeBytes { SHA256.hash(data: $0) }).inserted else {
        fatalError("Duplicate decoded audio at \(url.lastPathComponent)")
    }
    let roundtrip = try samples(url.appendingPathExtension("48"))
    guard min(audio.count, roundtrip.count) > 44100 * 5 else { fatalError("short input") }
    let matcher = ReplayMatcher(reference: audio, sampleRate: 44100)
    opening.test(matcher, audio, at: 0, known: true)
    for numerator in [1,2,3] {
        let start = min(audio.count, roundtrip.count) * numerator / 4
        seek.test(matcher, audio, at: start)
        converted.test(matcher, roundtrip, at: start)
    }
    for ms in [120, 250, 500] {
        if matcher.match(Array(previous[44100..<44100+ms*441/10])) != nil { wrongSong += 1 }
    }
    previous = audio
}
opening.report("Known opening")
seek.report("Blind seek")
converted.report("48 kHz roundtrip")
print("Wrong recording matches", wrongSong)
// Refusing every query must never count as a safe passing implementation.
guard wrongSong + opening.wrong + seek.wrong + converted.wrong == 0,
      opening.hits.count == files.count,
      seek.hits.count * 100 >= files.count * 3 * 99,
      converted.hits.count * 100 >= files.count * 3 * 94 else { exit(1) }

struct SelectionResults {
    var startupFrames: [Int] = []
    var computeMilliseconds: [Double] = []
    var misses = 0
    var wrongPositions = 0

    mutating func run(_ pipeline: ReplayPipeline, audio: [Float], start: Int, step: Int) {
        let rate = ReplayIndex.rate
        let limit = rate / 2
        var received = 0
        let began = DispatchTime.now().uptimeNanoseconds
        while received < limit {
            let end = min(received + step, limit)
            let input = Array(audio[(start + received)..<(start + end)])
            switch pipeline.accept([input, input]) {
            case .collecting:
                received = end
            case .live(let input):
                precondition(input == Array(repeating: Array(audio[start..<(start + end)]), count: 2))
                misses += 1
                return
            case .cached(let block):
                let decodedEnd = pipeline.verifiedEndSeconds.map { Int(($0 * Double(rate)).rounded()) }
                guard decodedEnd == start + end, block.suffix(2).allSatisfy({
                    $0.elementsEqual(audio[start..<(start + end)])
                }) else { wrongPositions += 1; return }
                startupFrames.append(end)
                computeMilliseconds.append(Double(DispatchTime.now().uptimeNanoseconds - began) / 1e6)
                return
            }
        }
        fatalError("Selection held more than 500 ms of input")
    }

    func report(_ name: String) {
        func p95(_ values: [Double]) -> Double? {
            let sorted = values.sorted()
            return sorted.isEmpty ? nil : sorted[Int(ceil(Double(sorted.count) * 0.95)) - 1]
        }
        let input = p95(startupFrames.map { Double($0) * 1000 / Double(ReplayIndex.rate) })
        let compute = p95(computeMilliseconds)
        print(name, "hits", startupFrames.count, "misses", misses, "wrong", wrongPositions,
              "input p95 ms", input ?? -1, "offline compute p95 ms", compute ?? -1)
    }
}

struct NegativeResults {
    var wrong = 0
    var sticky = 0

    mutating func check(_ pipeline: ReplayPipeline, reject: [Float], then correct: [Float]) {
        if case .live(let input) = pipeline.accept([reject, reject]), input == [reject, reject] {
            if case .live(let input) = pipeline.accept([correct, correct]), input == [correct, correct] {
                sticky += 1
            } else {
                wrong += 1
            }
        } else {
            wrong += 1
        }
    }
}

func checkSelectionCorpus() throws {
    let rate = ReplayIndex.rate
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    var opening = SelectionResults(), seek = SelectionResults(), converted = SelectionResults()
    var wrongRecording = NegativeResults(), silence = NegativeResults(), spliced = NegativeResults()
    var previous = try samples(files.last!).map { $0 * 0.5 }
    var ineligible = 0

    for (index, url) in files.enumerated() {
        let audio = try samples(url).map { $0 * 0.5 }
        let roundtrip = try samples(url.appendingPathExtension("48")).map { $0 * 0.5 }
        let directory = root.appending(path: String(index))
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ReplayStore(root: directory, vault: try ReplayVault(root: directory, key: SymmetricKey(size: .bits256)))
        let duration = Double(audio.count) / Double(rate)
        let intent = ReplayIntent(source: "com.apple.Music", trackID: String(format: "%016llX", index + 1),
            title: "", artist: "", frames: audio.count, model: "fixture", quality: "Studio", continuous: false,
            limit: 100_000_000)
        func listen(pass: ReplayPass? = nil) throws -> ReplayPipeline {
            var request = intent
            request.pass = pass
            return try ReplayPipeline(intent: request, store: store, weights: "v1", channels: 2,
                                      verifiedStart: false, listening: { true })
        }

        let pass = ReplayPass(frames: audio.count, now: 0)
        let writer = try listen(pass: pass)
        for position in stride(from: 0.0, to: duration, by: 1) { pass.observe(position: position, now: position) }
        for i in stride(from: 0, to: audio.count, by: rate) {
            let dry = Array(audio[i..<min(audio.count, i + rate)])
            guard case .live = writer.accept([dry, dry]) else { fatalError("unexpected cached fixture") }
            writer.capture([dry, dry, dry, dry], elapsed: 0)
            store.queue.sync {}
        }
        pass.end(now: duration)
        writer.finishListening()
        let complete = try store.queue.sync { try store.open().1.entries.contains(where: \.isComplete) }
        guard complete else { ineligible += 1; previous = audio; continue }

        let step = [441, 997, 2_351, 3_011][index % 4]
        opening.run(try listen(), audio: audio, start: 0, step: step)
        for numerator in [1, 2, 3] {
            let start = min(audio.count, roundtrip.count) * numerator / 4
            seek.run(try listen(), audio: audio, start: start, step: step)
            converted.run(try listen(), audio: roundtrip, start: start, step: step)
        }
        let correct = Array(audio[rate..<(rate + rate / 2)])
        let foreign = Array(previous[rate..<(rate + rate / 2)])
        wrongRecording.check(try listen(), reject: foreign, then: correct)
        silence.check(try listen(), reject: Array(repeating: 0, count: rate / 2), then: correct)
        let splice = Array(foreign.prefix(rate / 10)) + correct.dropFirst(rate / 10)
        spliced.check(try listen(), reject: splice, then: correct)
        previous = audio
    }

    print("Production selection recordings", files.count, "ineligible captures", ineligible)
    opening.report("Production opening")
    seek.report("Production seeks")
    converted.report("Production 48 kHz roundtrip")
    print("Wrong recording rejection", wrongRecording.sticky, "failures", wrongRecording.wrong)
    print("Silence rejection", silence.sticky, "failures", silence.wrong)
    print("Spliced opening rejection", spliced.sticky, "failures", spliced.wrong)
    let eligible = files.count - ineligible
    guard eligible >= 100,
          opening.wrongPositions + seek.wrongPositions + converted.wrongPositions == 0,
          wrongRecording.wrong + silence.wrong + spliced.wrong == 0,
          opening.startupFrames.count * 100 >= eligible * 99 else { exit(1) }
}
try checkSelectionCorpus()

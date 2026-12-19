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

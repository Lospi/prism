import Foundation

// Replay the worker's measured pre-write occupancy against the real ring.
// Model the resampler as one write after 0% or 100% of its measured time.
// This reproduces capacity pressure, not the actual HAL callback schedule.
struct Chunk: Decodable {
    let time, headroom, emitted, resampleOut: Double
}

let rate = 96_000
let capacity = rate * 16
let decoder = JSONDecoder()
var chunks = [Chunk]()
while let line = readLine() {
    if let chunk = try? decoder.decode(Chunk.self, from: Data(line.utf8)) {
        chunks.append(chunk)
    }
}
precondition(!chunks.isEmpty, "Pipe a Studio performance log with chunk records to stdin")
for allowDrain in [false, true] {
    let ring = RingBuffer(channels: 1, capacity: capacity)
    var attempts = 0
    for chunk in chunks {
        let headroom = Int((chunk.headroom * Double(rate)).rounded())
        precondition((0...capacity).contains(headroom))
        ring.write(interleaved: nil, stride: 1, frames: headroom)
        if allowDrain {
            ring.consume(min(ring.available, Int((chunk.resampleOut * Double(rate)).rounded())))
        }
        let frames = Int((chunk.emitted * Double(rate)).rounded())
        let room = ring.space
        let before = ring.rejectedFrames
        ring.write([Array(repeating: 0, count: frames)])
        precondition(ring.rejectedFrames - before == max(0, frames - room))
        if ring.rejectedFrames > before { attempts += 1 }
        ring.consume(ring.available)
    }
    print("drain=\(allowDrain) clipped=\(attempts)/\(chunks.count) rejectedSeconds=\(Double(ring.rejectedFrames) / Double(rate))")
}

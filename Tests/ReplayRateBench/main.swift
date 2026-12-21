import Darwin
import Foundation

struct Scenario {
    let name: String
    let sourceRate: Int
    let targetRate: Int
    let channels: Int
    let blockMilliseconds: Int
    let writesToRing: Bool

    var inputFrames: Int { sourceRate * blockMilliseconds / 1000 }
    var outputCapacity: Int { Int(Double(inputFrames) * (Double(targetRate) / Double(sourceRate)) + 256) }
    var pcmBytes: Int { (inputFrames + outputCapacity) * channels * MemoryLayout<Float>.stride }
    var ringBytes: Int { writesToRing ? outputCapacity * 2 * channels * MemoryLayout<Float>.stride : 0 }

    func run() -> (cpu: Double, wall: Double, frames: Int) {
        guard let converter = StreamResampler(from: Double(sourceRate), to: Double(targetRate), channels: channels) else {
            fatalError("Cannot create converter for \(name) at \(sourceRate) → \(targetRate)")
        }
        // Integer frequencies in multiples of 50 Hz repeat across each tested block.
        let input = (0..<channels).map { channel in
            (0..<inputFrames).map { frame in
                Float(0.2 * sin(2 * Double.pi * Double(200 + 50 * channel) * Double(frame) / Double(sourceRate)))
            }
        }
        let ring = writesToRing ? RingBuffer(channels: channels, capacity: outputCapacity * 2) : nil
        func convert(_ iterations: Int) -> Int {
            var frames = 0
            if let ring {
                for _ in 0..<iterations {
                    converter.process(input, into: ring)
                    let produced = ring.available
                    precondition(produced < ring.capacity)
                    frames += produced
                    ring.consume(produced)
                }
            } else {
                for _ in 0..<iterations {
                    frames += converter.process(input).first?.count ?? 0
                }
            }
            return frames
        }

        _ = convert(2_000 / blockMilliseconds)
        let clock = ContinuousClock()
        let wallStart = clock.now
        let cpuStart = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        let frames = convert(measuredMilliseconds / blockMilliseconds)
        let cpu = Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - cpuStart) / 1e9
        let wallTime = (clock.now - wallStart).components
        let wall = Double(wallTime.seconds) + Double(wallTime.attoseconds) / 1e18
        let expectedFrames = measuredMilliseconds * targetRate / 1000
        precondition(abs(frames - expectedFrames) <= outputCapacity, "Unexpected frame count for \(name)")
        return (cpu, wall, frames)
    }
}

let measuredMilliseconds = 120_000
let rates = [48_000, 96_000]
let cases = rates.flatMap { rate in
    [
        Scenario(name: "input", sourceRate: rate, targetRate: 44_100, channels: 2,
                 blockMilliseconds: 20, writesToRing: false),
        Scenario(name: "output", sourceRate: 44_100, targetRate: rate, channels: 14,
                 blockMilliseconds: 1000, writesToRing: true)
    ]
}
var results = Array(repeating: [(cpu: Double, wall: Double, frames: Int)](), count: cases.count)
for trial in 0..<5 {
    let order = trial.isMultiple(of: 2) ? Array(cases.indices) : Array(cases.indices.reversed())
    for index in order { results[index].append(cases[index].run()) }
}

print("path,source_hz,target_hz,channels,block_ms,median_thread_cpu_ms,median_wall_ms,median_audio_realtime_multiple,median_output_frames,converter_pcm_payload_bytes,bench_ring_payload_bytes")
for (scenario, trials) in zip(cases, results) {
    let medianCPU = trials.map(\.cpu).sorted()[2]
    let medianWall = trials.map(\.wall).sorted()[2]
    let medianFrames = trials.map(\.frames).sorted()[2]
    let timing = String(format: "%.2f,%.2f,%.1f", medianCPU * 1000, medianWall * 1000,
                        Double(measuredMilliseconds) / 1000 / medianWall)
    print("\(scenario.name),\(scenario.sourceRate),\(scenario.targetRate),\(scenario.channels),\(scenario.blockMilliseconds),\(timing),\(medianFrames),\(scenario.pcmBytes),\(scenario.ringBytes)")
}

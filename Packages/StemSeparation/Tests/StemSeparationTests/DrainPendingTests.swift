import Testing
@testable import StemSeparation

private struct PassthroughModel: StreamingChunkModel {
    let stemNames = ["test"]
    let lastTiming = ChunkSeparator.Timing(prepare: 0, graph: 0, gpu: 0, readback: 0)
    let cumulativeGPUSeconds = 0.0
    let failures = 0
    func releaseCache() {}
    func separate(left: UnsafePointer<Float>, right: UnsafePointer<Float>, count: Int, output: Range<Int>?) -> [Float] {
        let range = output ?? (0..<count)
        return range.map { left[$0] } + range.map { right[$0] }
    }
}

@Test func drainPendingBeforeReplay() {
    let plan = StreamingPlan(context: 256, step: 40, lookahead: 22, crossfade: 5)
    let stream = StreamingSeparator(separator: PassthroughModel(), plan: plan)
    for size in [0, 1, 20, 40, 64, 105, 137] {
        let samples = (0..<size).map { Float($0 + 1) }
        let right = samples.map { -$0 }
        stream.append(left: samples, right: right)
        let tail = stream.drainPending(nextLeft: [999], nextRight: [-999])
        #expect(tail[2] == samples)
        #expect(tail[3] == right)
        #expect(stream.pending == 0)
    }
    let samples = (0..<plan.latency).map { Float($0) }
    stream.append(left: samples, right: samples)
    _ = stream.process()
    let tail = stream.drainPending(nextLeft: samples, nextRight: samples)
    #expect(tail[2] == Array(samples.dropFirst(plan.step)))
    #expect(stream.pending == 0)
}

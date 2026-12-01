import Foundation

/// A streaming native macOS separator that runs on one LiveEngine worker thread.
nonisolated protocol NativeSeparator: AnyObject, Sendable {
    var model: SeparationModel { get }
    var sampleRate: Double { get }
    var blockSize: Int { get }
    var stemNames: [String] { get }
    var latencyFrames: Int { get }
    func reset() throws
    /// Vocals L/R, backing L/R, and the matching dry L/R used by the Original preset.
    func process(left: ArraySlice<Float>, right: ArraySlice<Float>) throws -> [[Float]]
}

nonisolated struct StereoDelay {
    private var samples: [SIMD2<Float>]
    private var index = 0

    init(frames: Int) { samples = [SIMD2<Float>](repeating: .zero, count: frames) }

    mutating func push(_ sample: SIMD2<Float>) -> SIMD2<Float> {
        guard !samples.isEmpty else { return sample }
        let delayed = samples[index]
        samples[index] = sample
        index += 1
        if index == samples.count { index = 0 }
        return delayed
    }

    mutating func reset() {
        for i in samples.indices { samples[i] = .zero }
        index = 0
    }
}

/// A prepared single-stage Audio Mix (`D_FOA`) separator. Travels to one LiveEngine worker,
/// which alone renders and resets the graph.
nonisolated final class NativeAudioMix: NativeSeparator, @unchecked Sendable {
    static let sampleRate = NativeAudioGraph.sampleRate
    static let blockSize = NativeAudioGraph.blockSize
    static let stemNames = ["vocals", "backing"]
    static var hasSystemAssets: Bool { NativeAudioGraph.hasSystemAssets }

    var model: SeparationModel { .appleAudioMix }
    var sampleRate: Double { Self.sampleRate }
    var blockSize: Int { Self.blockSize }
    var stemNames: [String] { Self.stemNames }

    private let directory: URL
    private var dialogue: NativeAudioGraph
    private var delay: StereoDelay
    private var priming: Int
    let latencyFrames: Int

    @concurrent
    static func prepare() async throws -> NativeAudioMix {
        try Task.checkCancellation()
        return try NativeAudioMix()
    }

    init() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("Prism-AudioMix-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        do {
            dialogue = try NativeAudioGraph(node: "aunnet_dialog", directory: directory)
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
        self.directory = directory
        delay = StereoDelay(frames: dialogue.latencyFrames)
        latencyFrames = dialogue.latencyFrames
        priming = latencyFrames
    }

    deinit { try? FileManager.default.removeItem(at: directory) }

    func reset() throws {
        // AudioUnitReset leaves the neural network's temporal state in place on tested builds.
        // Recreate the graph on the worker so no audio from the previous track leaks through.
        let newDialogue = try NativeAudioGraph(node: "aunnet_dialog", directory: directory)
        guard newDialogue.latencyFrames == dialogue.latencyFrames else {
            throw NativeAudioGraph.Failure(operation: "Apple Audio Mix changed its latency while resetting.")
        }
        dialogue = newDialogue
        delay.reset()
        priming = latencyFrames
    }

    /// Vocals L/R, backing L/R, and the matching dry L/R used by the Original preset.
    func process(left: ArraySlice<Float>, right: ArraySlice<Float>) throws -> [[Float]] {
        let stereo = zip(left, right).map { SIMD2($0, $1) }
        let voice = try dialogue.process(stereo)
        let dry = stereo.map { delay.push($0) }
        let skip = min(priming, Self.blockSize)
        priming -= skip

        var stems = [[Float]](repeating: [], count: 6)
        for index in skip..<Self.blockSize {
            let vocal = voice[index]
            let original = dry[index]
            let instrumental = original - vocal
            guard vocal.x.isFinite, vocal.y.isFinite, instrumental.x.isFinite, instrumental.y.isFinite else {
                throw NativeAudioGraph.Failure(operation: "Apple Audio Mix produced invalid audio.")
            }
            stems[0].append(vocal.x)
            stems[1].append(vocal.y)
            stems[2].append(instrumental.x)
            stems[3].append(instrumental.y)
            stems[4].append(original.x)
            stems[5].append(original.y)
        }
        return stems
    }
}

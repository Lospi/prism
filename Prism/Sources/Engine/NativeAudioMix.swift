import Foundation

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
    private var stems: NativeStems
    private let vocalsLeft: UnsafeMutablePointer<Float>
    private let vocalsRight: UnsafeMutablePointer<Float>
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
        latencyFrames = dialogue.latencyFrames
        stems = NativeStems(latencyFrames: latencyFrames, blockSize: Self.blockSize)
        vocalsLeft = .allocate(capacity: Self.blockSize)
        vocalsRight = .allocate(capacity: Self.blockSize)
    }

    deinit {
        vocalsLeft.deallocate()
        vocalsRight.deallocate()
        try? FileManager.default.removeItem(at: directory)
    }

    func reset() throws {
        // AudioUnitReset leaves the neural network's temporal state in place on tested builds.
        // Recreate the graph on the worker so no audio from the previous track leaks through.
        let newDialogue = try NativeAudioGraph(node: "aunnet_dialog", directory: directory)
        guard newDialogue.latencyFrames == dialogue.latencyFrames else {
            throw NativeSeparatorFailure(operation: "Apple Audio Mix changed its latency while resetting.")
        }
        dialogue = newDialogue
        stems.reset()
    }

    /// Vocals L/R, backing L/R, and the matching dry L/R used by the Original preset.
    func process(left: ArraySlice<Float>, right: ArraySlice<Float>) throws -> [[Float]] {
        try dialogue.process(left: left, right: right, vocalsLeft: vocalsLeft, vocalsRight: vocalsRight)
        return try stems.assemble(left: left, right: right, vocalsLeft: vocalsLeft, vocalsRight: vocalsRight,
                                  invalidAudio: NativeSeparatorFailure(operation: "Apple Audio Mix produced invalid audio."))
    }
}

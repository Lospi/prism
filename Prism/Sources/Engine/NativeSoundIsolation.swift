import AudioToolbox
import AVFoundation
import Foundation

/// Hosts Apple's public `AUSoundIsolation` (`aufx`/`vois`/`appl`) Audio Unit in High Quality Voice
/// mode. Travels to one LiveEngine worker, which alone renders and resets the unit.
nonisolated final class NativeSoundIsolation: NativeSeparator, @unchecked Sendable {
    static let sampleRate = 48_000.0
    static let blockSize = 1_024
    static let stemNames = ["vocals", "backing"]

    private static let channels = 2
    private static let name = "Apple Sound Isolation"

    var model: SeparationModel { .appleSoundIsolation }
    var sampleRate: Double { Self.sampleRate }
    var blockSize: Int { Self.blockSize }
    var stemNames: [String] { Self.stemNames }

    static var isComponentAvailable: Bool {
        var description = componentDescription
        return AudioComponentFindNext(nil, &description) != nil
    }

    private static var componentDescription: AudioComponentDescription {
        AudioComponentDescription(componentType: kAudioUnitType_Effect,
                                  componentSubType: kAudioUnitSubType_AUSoundIsolation,
                                  componentManufacturer: kAudioUnitManufacturer_Apple,
                                  componentFlags: 0,
                                  componentFlagsMask: 0)
    }

    private var unit: AudioUnit
    private var input: NativeUnitInput
    private var output: AVAudioPCMBuffer
    private var sampleTime: Double = 0
    private var stems: NativeStems
    let latencyFrames: Int

    @concurrent
    static func prepare() async throws -> NativeSoundIsolation {
        try Task.checkCancellation()
        return try NativeSoundIsolation()
    }

    init() throws {
        let state = try Self.makeUnit()
        unit = state.unit
        input = state.input
        output = state.output
        latencyFrames = state.latencyFrames
        stems = NativeStems(latencyFrames: state.latencyFrames, blockSize: Self.blockSize)
    }

    deinit {
        // `input` is released after this body, once the unit can no longer call back into it.
        AudioUnitUninitialize(unit)
        AudioComponentInstanceDispose(unit)
    }

    func reset() throws {
        // Recreate the unit so no temporal state from the previous track leaks across skips.
        let fresh = try Self.makeUnit()
        guard fresh.latencyFrames == latencyFrames else {
            AudioUnitUninitialize(fresh.unit)
            AudioComponentInstanceDispose(fresh.unit)
            throw NativeSeparatorFailure(operation: "Apple Sound Isolation changed its latency while resetting.")
        }
        AudioUnitUninitialize(unit)
        AudioComponentInstanceDispose(unit)

        unit = fresh.unit
        input = fresh.input
        output = fresh.output
        sampleTime = 0
        stems.reset()
    }

    /// Vocals L/R, backing L/R, and the matching dry L/R used by the Original preset.
    func process(left: ArraySlice<Float>, right: ArraySlice<Float>) throws -> [[Float]] {
        let frames = Self.blockSize
        precondition(left.count == frames && right.count == frames)

        left.withUnsafeBufferPointer { input.plane(0).update(from: $0.baseAddress!, count: frames) }
        right.withUnsafeBufferPointer { input.plane(1).update(from: $0.baseAddress!, count: frames) }

        output.frameLength = UInt32(frames)
        var timestamp = AudioTimeStamp()
        timestamp.mSampleTime = sampleTime
        timestamp.mFlags = .sampleTimeValid
        var flags: AudioUnitRenderActionFlags = []
        let buffers = output.mutableAudioBufferList
        try Self.check(AudioUnitRender(unit, &flags, &timestamp, 0, UInt32(frames), buffers), "render")
        sampleTime += Double(frames)

        let rendered = UnsafeMutableAudioBufferListPointer(buffers)
        guard rendered.count >= Self.channels,
              let vocalLeft = rendered[0].mData?.assumingMemoryBound(to: Float.self),
              let vocalRight = rendered[1].mData?.assumingMemoryBound(to: Float.self) else {
            throw NativeSeparatorFailure(operation: "Apple Sound Isolation returned no audio buffers.")
        }
        return try stems.assemble(left: left, right: right, vocalsLeft: vocalLeft, vocalsRight: vocalRight,
                                  invalidAudio: NativeSeparatorFailure(operation: "Apple Sound Isolation produced invalid audio."))
    }

    private struct UnitState {
        let unit: AudioUnit
        let input: NativeUnitInput
        let output: AVAudioPCMBuffer
        let latencyFrames: Int
    }

    private static func makeUnit() throws -> UnitState {
        var description = componentDescription
        guard let component = AudioComponentFindNext(nil, &description) else {
            throw NativeSeparatorFailure(operation: "This macOS build does not provide Apple Sound Isolation.", isUnsupported: true)
        }
        var instance: AudioUnit?
        try check(AudioComponentInstanceNew(component, &instance), "open")
        guard let unit = instance else {
            throw NativeSeparatorFailure(operation: "Could not open Apple Sound Isolation.")
        }
        var keepUnit = false
        var initialized = false
        defer {
            if !keepUnit {
                if initialized { AudioUnitUninitialize(unit) }
                AudioComponentInstanceDispose(unit)
            }
        }

        guard let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: AVAudioChannelCount(channels)),
              let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: UInt32(blockSize)) else {
            throw NativeSeparatorFailure(operation: "Could not configure the Apple Sound Isolation audio format.")
        }
        output.frameLength = output.frameCapacity

        var stream = format.streamDescription.pointee
        for scope in [kAudioUnitScope_Input, kAudioUnitScope_Output] {
            try check(AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat, scope, 0,
                                           &stream, UInt32(MemoryLayout<AudioStreamBasicDescription>.size)), "set format")
        }
        var maxFrames = UInt32(blockSize)
        try check(AudioUnitSetProperty(unit, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0,
                                       &maxFrames, UInt32(MemoryLayout<UInt32>.size)), "set maximum frames")

        // High Quality Voice at 100% isolates vocals; backing is reconstructed as delayed dry - vocals.
        try check(AudioUnitSetParameter(unit, kAUSoundIsolationParam_SoundToIsolate, kAudioUnitScope_Global, 0,
                                        AudioUnitParameterValue(kAUSoundIsolationSoundType_HighQualityVoice), 0),
                  "set isolation mode")
        try check(AudioUnitSetParameter(unit, kAUSoundIsolationParam_WetDryMixPercent, kAudioUnitScope_Global, 0,
                                        100, 0), "set mix")

        let input = NativeUnitInput(channels: channels, frames: blockSize)
        try check(input.attach(to: unit), "set input callback")
        try check(AudioUnitInitialize(unit), "initialize")
        initialized = true
        let latencyFrames = try NativeUnitInput.latencyFrames(
            of: unit, sampleRate: sampleRate, backend: name,
            unsupported: "Apple Sound Isolation returned an unsupported latency.")

        keepUnit = true
        return UnitState(unit: unit, input: input, output: output, latencyFrames: latencyFrames)
    }

    private static func check(_ status: OSStatus, _ operation: String) throws {
        try NativeSeparatorFailure.check(status, name, operation)
    }
}

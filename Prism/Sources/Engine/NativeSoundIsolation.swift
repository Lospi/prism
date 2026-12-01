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
    private static let subtype: OSType = 0x766f6973 // 'vois'
    private static let wetDryMixParameter: AudioUnitParameterID = 0
    private static let soundToIsolateParameter: AudioUnitParameterID = 1
    private static let highQualityVoiceMode: AudioUnitParameterValue = 0

    struct Failure: LocalizedError {
        let operation: String
        var errorDescription: String? { operation }
    }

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
                                  componentSubType: subtype,
                                  componentManufacturer: kAudioUnitManufacturer_Apple,
                                  componentFlags: 0,
                                  componentFlagsMask: 0)
    }

    private var unit: AudioUnit
    private var input: UnsafeMutablePointer<Float>
    private var output: AVAudioPCMBuffer
    private var sampleTime: Double = 0
    private var delay: StereoDelay
    private var priming: Int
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
        delay = StereoDelay(frames: state.latencyFrames)
        priming = state.latencyFrames
    }

    deinit {
        AudioUnitUninitialize(unit)
        AudioComponentInstanceDispose(unit)
        input.deallocate()
    }

    func reset() throws {
        // Recreate the unit so no temporal state from the previous track leaks across skips.
        let fresh = try Self.makeUnit()
        guard fresh.latencyFrames == latencyFrames else {
            AudioUnitUninitialize(fresh.unit)
            AudioComponentInstanceDispose(fresh.unit)
            fresh.input.deallocate()
            throw Failure(operation: "Apple Sound Isolation changed its latency while resetting.")
        }
        AudioUnitUninitialize(unit)
        AudioComponentInstanceDispose(unit)
        input.deallocate()

        unit = fresh.unit
        input = fresh.input
        output = fresh.output
        sampleTime = 0
        delay.reset()
        priming = latencyFrames
    }

    /// Vocals L/R, backing L/R, and the matching dry L/R used by the Original preset.
    func process(left: ArraySlice<Float>, right: ArraySlice<Float>) throws -> [[Float]] {
        let frames = Self.blockSize
        precondition(left.count == frames && right.count == frames)

        var dry = [SIMD2<Float>]()
        dry.reserveCapacity(frames)
        for (index, (l, r)) in zip(left, right).enumerated() {
            input[index] = l
            input[frames + index] = r
            dry.append(delay.push(SIMD2(l, r)))
        }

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
            throw Failure(operation: "Apple Sound Isolation returned no audio buffers.")
        }

        let skip = min(priming, frames)
        priming -= skip

        var stems = [[Float]](repeating: [], count: 6)
        for index in skip..<frames {
            let vocal = SIMD2(vocalLeft[index], vocalRight[index])
            let original = dry[index]
            let instrumental = original - vocal
            guard vocal.x.isFinite, vocal.y.isFinite, instrumental.x.isFinite, instrumental.y.isFinite else {
                throw Failure(operation: "Apple Sound Isolation produced invalid audio.")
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

    private struct UnitState {
        let unit: AudioUnit
        let input: UnsafeMutablePointer<Float>
        let output: AVAudioPCMBuffer
        let latencyFrames: Int
    }

    private static func makeUnit() throws -> UnitState {
        var description = componentDescription
        guard let component = AudioComponentFindNext(nil, &description) else {
            throw Failure(operation: "This macOS build does not provide Apple Sound Isolation.")
        }
        var instance: AudioUnit?
        try check(AudioComponentInstanceNew(component, &instance), "open")
        guard let unit = instance else {
            throw Failure(operation: "Could not open Apple Sound Isolation.")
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
            throw Failure(operation: "Could not configure the Apple Sound Isolation audio format.")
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
        try check(AudioUnitSetParameter(unit, soundToIsolateParameter, kAudioUnitScope_Global, 0,
                                        highQualityVoiceMode, 0), "set isolation mode")
        try check(AudioUnitSetParameter(unit, wetDryMixParameter, kAudioUnitScope_Global, 0,
                                        100, 0), "set mix")

        let input = UnsafeMutablePointer<Float>.allocate(capacity: channels * blockSize)
        var keepInput = false
        defer { if !keepInput { input.deallocate() } }

        var callback = AURenderCallbackStruct(inputProc: renderInput, inputProcRefCon: input)
        try check(AudioUnitSetProperty(unit, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0,
                                       &callback, UInt32(MemoryLayout<AURenderCallbackStruct>.size)), "set input callback")
        try check(AudioUnitInitialize(unit), "initialize")
        initialized = true

        var latency = 0.0
        var size = UInt32(MemoryLayout<Double>.size)
        try check(AudioUnitGetProperty(unit, kAudioUnitProperty_Latency, kAudioUnitScope_Global, 0,
                                       &latency, &size), "read latency")
        guard latency > 0, latency < 2 else {
            throw Failure(operation: "Apple Sound Isolation returned an unsupported latency.")
        }

        keepInput = true
        keepUnit = true
        return UnitState(unit: unit, input: input, output: output, latencyFrames: Int((latency * sampleRate).rounded()))
    }

    private static let renderInput: AURenderCallback = { context, _, _, _, frames, data in
        guard let data, frames == UInt32(blockSize) else {
            return kAudioUnitErr_InvalidPropertyValue
        }
        let buffers = UnsafeMutableAudioBufferListPointer(data)
        guard buffers.count == channels else { return kAudioUnitErr_FormatNotSupported }
        let source = context.assumingMemoryBound(to: Float.self)
        let bytes = Int(frames) * MemoryLayout<Float>.size
        for channel in buffers.indices {
            let plane = source + channel * blockSize
            if let destination = buffers[channel].mData {
                guard buffers[channel].mDataByteSize >= UInt32(bytes) else { return kAudioUnitErr_InvalidPropertyValue }
                memcpy(destination, plane, bytes)
            } else {
                buffers[channel].mData = UnsafeMutableRawPointer(plane)
            }
            buffers[channel].mDataByteSize = UInt32(bytes)
        }
        return noErr
    }

    private static func check(_ status: OSStatus, _ operation: String) throws {
        guard status == noErr else { throw Failure(operation: "Apple Sound Isolation could not \(operation) (\(status)).") }
    }
}

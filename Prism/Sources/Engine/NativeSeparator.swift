import Accelerate
import AudioToolbox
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

nonisolated struct NativeSeparatorFailure: LocalizedError {
    let operation: String
    /// True only when this macOS build definitively lacks or mismatches the native backend.
    let isUnsupported: Bool
    var errorDescription: String? { operation }

    init(operation: String, isUnsupported: Bool = false) {
        self.operation = operation
        self.isUnsupported = isUnsupported
    }

    static func check(_ status: OSStatus, _ backend: String, _ operation: String) throws {
        guard status == noErr else { throw Self(operation: "\(backend) could not \(operation) (\(status)).") }
    }
}

nonisolated struct StereoDelay {
    private var left: [Float]
    private var right: [Float]
    private var index = 0

    init(frames: Int) {
        left = [Float](repeating: 0, count: frames)
        right = [Float](repeating: 0, count: frames)
    }

    mutating func process(left inputL: ArraySlice<Float>, right inputR: ArraySlice<Float>,
                          outLeft: UnsafeMutablePointer<Float>, outRight: UnsafeMutablePointer<Float>) {
        let frames = min(inputL.count, inputR.count)
        guard frames > 0 else { return }
        let capacity = left.count
        inputL.withUnsafeBufferPointer { lIn in
            inputR.withUnsafeBufferPointer { rIn in
                let srcL = lIn.baseAddress!, srcR = rIn.baseAddress!
                guard capacity > 0 else {
                    outLeft.update(from: srcL, count: frames)
                    outRight.update(from: srcR, count: frames)
                    return
                }
                left.withUnsafeMutableBufferPointer { lBuf in
                    right.withUnsafeMutableBufferPointer { rBuf in
                        let bufL = lBuf.baseAddress!, bufR = rBuf.baseAddress!
                        var done = 0
                        while done < frames {
                            let chunk = min(frames - done, capacity - index)
                            (outLeft + done).update(from: bufL + index, count: chunk)
                            (outRight + done).update(from: bufR + index, count: chunk)
                            (bufL + index).update(from: srcL + done, count: chunk)
                            (bufR + index).update(from: srcR + done, count: chunk)
                            index += chunk
                            if index == capacity { index = 0 }
                            done += chunk
                        }
                    }
                }
            }
        }
    }

    mutating func reset() {
        left.withUnsafeMutableBufferPointer { $0.update(repeating: 0) }
        right.withUnsafeMutableBufferPointer { $0.update(repeating: 0) }
        index = 0
    }
}

/// Aligns the dry input with a separator's vocals and derives backing as delayed dry - vocals.
nonisolated struct NativeStems {
    private let latencyFrames: Int
    private var delay: StereoDelay
    private var priming: Int
    private var dryLeft: [Float]
    private var dryRight: [Float]

    init(latencyFrames: Int, blockSize: Int) {
        self.latencyFrames = latencyFrames
        delay = StereoDelay(frames: latencyFrames)
        priming = latencyFrames
        dryLeft = [Float](repeating: 0, count: blockSize)
        dryRight = [Float](repeating: 0, count: blockSize)
    }

    mutating func reset() {
        delay.reset()
        priming = latencyFrames
    }

    /// `[vocals L, vocals R, backing L, backing R, dry L, dry R]`, dropping the first `latencyFrames` of output.
    mutating func assemble(left: ArraySlice<Float>, right: ArraySlice<Float>,
                           vocalsLeft: UnsafePointer<Float>, vocalsRight: UnsafePointer<Float>,
                           invalidAudio: @autoclosure () -> NativeSeparatorFailure) throws -> [[Float]] {
        let frames = dryLeft.count
        precondition(left.count == frames && right.count == frames)
        let skip = min(priming, frames)
        priming -= skip
        return try dryLeft.withUnsafeMutableBufferPointer { dryL in
            try dryRight.withUnsafeMutableBufferPointer { dryR in
                let dryLeft = dryL.baseAddress!, dryRight = dryR.baseAddress!
                delay.process(left: left, right: right, outLeft: dryLeft, outRight: dryRight)
                return try Self.stems(vocalsLeft: vocalsLeft + skip, vocalsRight: vocalsRight + skip,
                                      dryLeft: dryLeft + skip, dryRight: dryRight + skip,
                                      count: frames - skip, invalidAudio: invalidAudio())
            }
        }
    }

    /// Builds the six stems with exact capacities and vectorized backing subtraction.
    private static func stems(vocalsLeft: UnsafePointer<Float>, vocalsRight: UnsafePointer<Float>,
                              dryLeft: UnsafePointer<Float>, dryRight: UnsafePointer<Float>,
                              count: Int, invalidAudio: @autoclosure () -> NativeSeparatorFailure) throws -> [[Float]] {
        guard count > 0 else { return [[Float]](repeating: [], count: 6) }
        func isFinite(_ ptr: UnsafePointer<Float>) -> Bool {
            for i in 0..<count where !ptr[i].isFinite { return false }
            return true
        }
        guard isFinite(vocalsLeft), isFinite(vocalsRight) else { throw invalidAudio() }
        func backing(_ vocals: UnsafePointer<Float>, _ dry: UnsafePointer<Float>) -> [Float] {
            [Float](unsafeUninitializedCapacity: count) { buffer, initialized in
                // vDSP_vsub(B, 1, A, 1, C, 1, n) computes C = A - B (backing = dry - vocals).
                vDSP_vsub(vocals, 1, dry, 1, buffer.baseAddress!, 1, vDSP_Length(count))
                initialized = count
            }
        }
        func copy(_ source: UnsafePointer<Float>) -> [Float] {
            [Float](unsafeUninitializedCapacity: count) { $0.baseAddress!.update(from: source, count: count); $1 = count }
        }
        let backingLeft = backing(vocalsLeft, dryLeft)
        let backingRight = backing(vocalsRight, dryRight)
        let backingFinite = backingLeft.withUnsafeBufferPointer { l in
            backingRight.withUnsafeBufferPointer { r in isFinite(l.baseAddress!) && isFinite(r.baseAddress!) }
        }
        if !backingFinite { throw invalidAudio() }
        return [copy(vocalsLeft), copy(vocalsRight), backingLeft, backingRight, copy(dryLeft), copy(dryRight)]
    }
}

/// Planar Float32 input planes fed to an Audio Unit's input bus by a render callback.
/// The owner must dispose the unit before releasing this object.
nonisolated final class NativeUnitInput {
    private struct Planes {
        let data: UnsafeMutablePointer<Float>
        let channels: Int
        let frames: Int
    }

    /// The C callback reads this through its refCon, so it carries no Swift references.
    private let planes: UnsafeMutablePointer<Planes>

    init(channels: Int, frames: Int) {
        let data = UnsafeMutablePointer<Float>.allocate(capacity: channels * frames)
        data.initialize(repeating: 0, count: channels * frames)
        planes = .allocate(capacity: 1)
        planes.initialize(to: Planes(data: data, channels: channels, frames: frames))
    }

    deinit {
        planes.pointee.data.deallocate()
        planes.deallocate()
    }

    /// Plane `channel`, `frames` samples long.
    func plane(_ channel: Int) -> UnsafeMutablePointer<Float> {
        planes.pointee.data + channel * planes.pointee.frames
    }

    func attach(to unit: AudioUnit) -> OSStatus {
        var callback = AURenderCallbackStruct(inputProc: Self.render, inputProcRefCon: planes)
        return AudioUnitSetProperty(unit, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0,
                                    &callback, UInt32(MemoryLayout<AURenderCallbackStruct>.size))
    }

    private static let render: AURenderCallback = { context, _, _, _, frames, data in
        let planes = context.assumingMemoryBound(to: Planes.self).pointee
        guard let data, frames == UInt32(planes.frames) else {
            return kAudioUnitErr_InvalidPropertyValue
        }
        let buffers = UnsafeMutableAudioBufferListPointer(data)
        guard buffers.count == planes.channels else { return kAudioUnitErr_FormatNotSupported }
        let bytes = Int(frames) * MemoryLayout<Float>.size
        for channel in buffers.indices {
            let plane = planes.data + channel * planes.frames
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

    /// Reads an initialized unit's latency in frames, rejecting anything outside (0, 2) seconds.
    static func latencyFrames(of unit: AudioUnit, sampleRate: Double, backend: String,
                              unsupported: String) throws -> Int {
        var latency = 0.0
        var size = UInt32(MemoryLayout<Double>.size)
        try NativeSeparatorFailure.check(AudioUnitGetProperty(unit, kAudioUnitProperty_Latency, kAudioUnitScope_Global, 0,
                                                              &latency, &size), backend, "read latency")
        guard latency > 0, latency < 2 else { throw NativeSeparatorFailure(operation: unsupported, isUnsupported: true) }
        return Int((latency * sampleRate).rounded())
    }
}

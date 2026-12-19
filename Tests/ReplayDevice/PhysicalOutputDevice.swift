import AudioToolbox
import CoreAudio
import Foundation
import Synchronization

/// Read-only snapshot of the system's physical default output device.
/// Never writes any CoreAudio property or alters system audio settings.
nonisolated struct OutputDeviceSnapshot: Sendable, Equatable {
    let id: AudioDeviceID
    let name: String
    let uid: String
    let sampleRate: Double
    let bufferFrameSize: UInt32
    let outputChannels: Int
    let deviceLatencyFrames: UInt32
    let safetyOffsetFrames: UInt32
    let streamLatencyFrames: UInt32
    let transportType: UInt32
    let isAlive: Bool
    let isRunningSomewhere: Bool

    var nominalCallbackSeconds: Double {
        sampleRate > 0 ? Double(bufferFrameSize) / sampleRate : 0
    }

    var totalOutputLatencyFrames: Int {
        Int(deviceLatencyFrames) + Int(safetyOffsetFrames) + Int(streamLatencyFrames)
    }

    var totalOutputLatencyMs: Double {
        sampleRate > 0 ? Double(totalOutputLatencyFrames) / sampleRate * 1000 : 0
    }

    var transportDescription: String {
        switch transportType {
        case kAudioDeviceTransportTypeBuiltIn: "Built-In"
        case kAudioDeviceTransportTypeUSB: "USB"
        case kAudioDeviceTransportTypeBluetooth: "Bluetooth"
        case kAudioDeviceTransportTypeBluetoothLE: "Bluetooth LE"
        case kAudioDeviceTransportTypeDisplayPort: "DisplayPort"
        case kAudioDeviceTransportTypeHDMI: "HDMI"
        case kAudioDeviceTransportTypeThunderbolt: "Thunderbolt"
        case kAudioDeviceTransportTypeAirPlay: "AirPlay"
        case kAudioDeviceTransportTypeVirtual: "Virtual"
        case kAudioDeviceTransportTypeAggregate: "Aggregate"
        case kAudioDeviceTransportTypeContinuityCaptureWired, kAudioDeviceTransportTypeContinuityCaptureWireless: "Continuity"
        default: String(format: "0x%08X", transportType)
        }
    }

    static func inspectDefaultOutput() throws -> OutputDeviceSnapshot {
        let id = AudioObjects.defaultOutputDevice
        guard id != AudioDeviceID(kAudioObjectUnknown), id != 0 else {
            throw DeviceTestError.noOutputDevice
        }
        guard let uid = AudioObjects.uid(id) else {
            throw DeviceTestError.missingProperty("kAudioDevicePropertyDeviceUID")
        }
        let name = AudioObjects.name(id) ?? "Unknown Output"
        let sampleRate = AudioObjects.sampleRate(id)
        guard sampleRate > 0 else {
            throw DeviceTestError.missingProperty("kAudioDevicePropertyNominalSampleRate")
        }
        let bufferFrameSize = AudioObjects.value(id, kAudioDevicePropertyBufferFrameSize, default: UInt32(0))
        let deviceLatency = AudioObjects.value(
            id, kAudioDevicePropertyLatency, default: UInt32(0), scope: kAudioDevicePropertyScopeOutput)
        let safetyOffset = AudioObjects.value(
            id, kAudioDevicePropertySafetyOffset, default: UInt32(0), scope: kAudioDevicePropertyScopeOutput)
        let transportType = AudioObjects.value(id, kAudioDevicePropertyTransportType, default: UInt32(0))
        let isAlive = AudioObjects.value(id, kAudioDevicePropertyDeviceIsAlive, default: UInt32(0)) != 0
        let isRunning = AudioObjects.value(id, kAudioDevicePropertyDeviceIsRunningSomewhere, default: UInt32(0)) != 0

        let outputChannels = Self.outputChannelCount(for: id)
        let streamLatency = Self.firstOutputStreamLatency(for: id)

        return OutputDeviceSnapshot(
            id: id,
            name: name,
            uid: uid,
            sampleRate: sampleRate,
            bufferFrameSize: bufferFrameSize,
            outputChannels: outputChannels,
            deviceLatencyFrames: deviceLatency,
            safetyOffsetFrames: safetyOffset,
            streamLatencyFrames: streamLatency,
            transportType: transportType,
            isAlive: isAlive,
            isRunningSomewhere: isRunning
        )
    }

    private static func outputChannelCount(for device: AudioDeviceID) -> Int {
        var address = AudioObjects.address(kAudioDevicePropertyStreamConfiguration, kAudioDevicePropertyScopeOutput)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(device, &address, 0, nil, &size) == noErr, size > 0 else { return 0 }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, raw) == noErr else { return 0 }
        let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return list.reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    private static func firstOutputStreamLatency(for device: AudioDeviceID) -> UInt32 {
        let streams = AudioObjects.list(device, kAudioDevicePropertyStreams, scope: kAudioDevicePropertyScopeOutput)
        guard let first = streams.first else { return 0 }
        return AudioObjects.value(first, kAudioStreamPropertyLatency, default: UInt32(0))
    }
}

nonisolated enum DeviceTestError: LocalizedError {
    case noOutputDevice
    case missingProperty(String)
    case nonSilentOutput(Int)
    case verificationFailed(String)

    var errorDescription: String? {
        switch self {
        case .noOutputDevice:
            "CoreAudio returned no default output device (check sandbox / audiohald access)."
        case .missingProperty(let name):
            "Default output device is missing required property \(name)."
        case .nonSilentOutput(let count):
            "Hardware output silence invariant violated (\(count) non-zero callbacks)."
        case .verificationFailed(let message):
            message
        }
    }
}

/// Real-time timing and silence telemetry captured on the physical CoreAudio IOProc thread.
nonisolated struct DeviceCallbackMetrics: Sendable {
    let callbacks: Int
    let totalFrames: Int
    let minFrames: Int
    let maxFrames: Int
    let nominalIntervalMs: Double
    let intervalMinMs: Double
    let intervalP50Ms: Double
    let intervalP95Ms: Double
    let intervalP99Ms: Double
    let intervalMaxMs: Double
    let maxIntervalCallbackIndex: Int
    let wallP50Us: Double
    let wallP95Us: Double
    let wallMaxUs: Double
    let maxWallCallbackIndex: Int
    let cpuMaxUs: Double
    let lateCallbacks: Int
    let processorOverloads: Int
    let firstOverloadCallbackIndex: Int
    let nonZeroOutputViolations: Int
}

/// Attaches an output-only CoreAudio IOProc to the system's physical default output device.
///
/// Safety guarantees:
/// - Output-only (`outOutputData`); never opens any input stream or microphone.
/// - Never calls `AudioObjectSetPropertyData`; system audio settings remain untouched.
/// - Zeroes every output buffer before the render callback and verifies all bytes remain zero
///   afterward, guaranteeing silent hardware output.
nonisolated final class PhysicalOutputDevice: @unchecked Sendable {
    typealias RenderBlock = (_ frames: Int) -> Void

    let snapshot: OutputDeviceSnapshot
    var sampleRate: Double { snapshot.sampleRate }
    var deviceID: AudioDeviceID { snapshot.id }

    private var procID: AudioDeviceIOProcID?
    private var overloadListener: AudioListener?

    // Lock-free telemetry owned by the RT thread while running and read only after `stop()`.
    private let maxSamples = 16_384
    private let intervalNanos: UnsafeMutablePointer<UInt64>
    private let wallNanos: UnsafeMutablePointer<UInt64>
    private let cpuNanos: UnsafeMutablePointer<UInt64>
    private var sampleCount = 0
    private var intervalCount = 0
    private var lastCallbackTicks: UInt64 = 0
    private var totalCallbacks = 0
    private let observedCallbacks = Atomic<Int>(0)
    private var totalFrames = 0
    private var minFrames = Int.max
    private var maxFrames = 0
    private let lateCallbacks = Atomic<Int>(0)
    private let overloads = Atomic<Int>(0)
    private let firstOverloadCallback = Atomic<Int>(-1)
    private let nonZeroViolations = Atomic<Int>(0)
    private var lockedTelemetry = false

    private static let timebase: mach_timebase_info_data_t = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return info
    }()

    private static func nanos(_ ticks: UInt64) -> UInt64 {
        ticks &* UInt64(timebase.numer) / UInt64(timebase.denom)
    }

    init(snapshot: OutputDeviceSnapshot) throws {
        guard snapshot.outputChannels >= 1 else {
            throw DeviceTestError.missingProperty("output channels >= 1")
        }
        self.snapshot = snapshot
        intervalNanos = .allocate(capacity: maxSamples)
        wallNanos = .allocate(capacity: maxSamples)
        cpuNanos = .allocate(capacity: maxSamples)
        intervalNanos.initialize(repeating: 0, count: maxSamples)
        wallNanos.initialize(repeating: 0, count: maxSamples)
        cpuNanos.initialize(repeating: 0, count: maxSamples)
        let bytes = maxSamples * MemoryLayout<UInt64>.size
        lockedTelemetry = mlock(intervalNanos, bytes) == 0
            && mlock(wallNanos, bytes) == 0
            && mlock(cpuNanos, bytes) == 0
    }

    deinit {
        stop()
        if lockedTelemetry {
            let bytes = maxSamples * MemoryLayout<UInt64>.size
            munlock(intervalNanos, bytes)
            munlock(wallNanos, bytes)
            munlock(cpuNanos, bytes)
        }
        intervalNanos.deallocate()
        wallNanos.deallocate()
        cpuNanos.deallocate()
    }

    func start(_ render: @escaping RenderBlock) throws {
        stop()
        sampleCount = 0
        intervalCount = 0
        lastCallbackTicks = 0
        totalCallbacks = 0
        observedCallbacks.store(0, ordering: .relaxed)
        totalFrames = 0
        minFrames = Int.max
        maxFrames = 0
        lateCallbacks.store(0, ordering: .relaxed)
        overloads.store(0, ordering: .relaxed)
        firstOverloadCallback.store(-1, ordering: .relaxed)
        nonZeroViolations.store(0, ordering: .relaxed)

        overloadListener = AudioObjects.listen(
            snapshot.id, kAudioDeviceProcessorOverload, queue: .global()
        ) { [weak self] in
            guard let self else { return }
            let count = self.overloads.add(1, ordering: .relaxed).newValue
            if count == 1 {
                self.firstOverloadCallback.store(self.observedCallbacks.load(ordering: .relaxed), ordering: .relaxed)
            }
        }

        let rate = snapshot.sampleRate
        let block: AudioDeviceIOBlock = { [unowned self] _, _, _, outputData, _ in
            let nowTicks = mach_absolute_time()
            let cpuStart = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)

            let outputs = UnsafeMutableAudioBufferListPointer(outputData)
            var frames = 0
            for buffer in outputs {
                if let data = buffer.mData {
                    memset(data, 0, Int(buffer.mDataByteSize))
                }
                if frames == 0, buffer.mNumberChannels > 0 {
                    frames = Int(buffer.mDataByteSize) / (MemoryLayout<Float>.size * Int(buffer.mNumberChannels))
                }
            }

            if self.lastCallbackTicks != 0 {
                let delta = Self.nanos(nowTicks &- self.lastCallbackTicks)
                if self.intervalCount < self.maxSamples {
                    self.intervalNanos[self.intervalCount] = delta
                    self.intervalCount += 1
                }
            }
            self.lastCallbackTicks = nowTicks

            if frames > 0 {
                self.totalCallbacks += 1
                self.observedCallbacks.store(self.totalCallbacks, ordering: .relaxed)
                self.totalFrames += frames
                if frames < self.minFrames { self.minFrames = frames }
                if frames > self.maxFrames { self.maxFrames = frames }
                render(frames)
            }

            // Verify strict hardware silence: every byte handed to the physical output device must be zero.
            var foundNonZero = false
            for buffer in outputs {
                guard let data = buffer.mData else { continue }
                let bytes = UnsafeRawBufferPointer(start: data, count: Int(buffer.mDataByteSize))
                for byte in bytes where byte != 0 {
                    foundNonZero = true
                    break
                }
                if foundNonZero {
                    memset(data, 0, Int(buffer.mDataByteSize))
                }
            }
            if foundNonZero {
                self.nonZeroViolations.add(1, ordering: .relaxed)
            }

            let elapsedWall = Self.nanos(mach_absolute_time() &- nowTicks)
            let elapsedCPU = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) &- cpuStart
            if self.sampleCount < self.maxSamples {
                self.wallNanos[self.sampleCount] = elapsedWall
                self.cpuNanos[self.sampleCount] = elapsedCPU
                self.sampleCount += 1
            }
            if frames > 0, Double(elapsedWall) > Double(frames) / rate * 1e9 {
                self.lateCallbacks.add(1, ordering: .relaxed)
            }
        }

        try check(AudioDeviceCreateIOProcIDWithBlock(&procID, snapshot.id, nil, block), "Creating hardware output IOProc")
        do {
            try check(AudioDeviceStart(snapshot.id, procID), "Starting hardware output IOProc")
        } catch {
            stop()
            throw error
        }
    }

    func stop() {
        overloadListener = nil
        guard let procID else { return }
        AudioDeviceStop(snapshot.id, procID)
        AudioDeviceDestroyIOProcID(snapshot.id, procID)
        self.procID = nil
    }

    /// Call only after `stop()` so the RT thread is no longer mutating buffers.
    func metrics() -> DeviceCallbackMetrics {
        let rawIntervalsMs = (0..<intervalCount).map { Double(intervalNanos[$0]) / 1e6 }
        let rawWallsUs = (0..<sampleCount).map { Double(wallNanos[$0]) / 1e3 }
        let intervalsMs = rawIntervalsMs.sorted()
        let wallsUs = rawWallsUs.sorted()
        let cpusUs = (0..<sampleCount).map { Double(cpuNanos[$0]) / 1e3 }.sorted()
        let maxIntervalIdx = rawIntervalsMs.enumerated().max(by: { $0.element < $1.element })?.offset ?? -1
        let maxWallIdx = rawWallsUs.enumerated().max(by: { $0.element < $1.element })?.offset ?? -1

        func pct(_ sorted: [Double], _ p: Double) -> Double {
            guard !sorted.isEmpty else { return 0 }
            let idx = min(sorted.count - 1, max(0, Int((Double(sorted.count - 1) * p).rounded())))
            return sorted[idx]
        }

        return DeviceCallbackMetrics(
            callbacks: totalCallbacks,
            totalFrames: totalFrames,
            minFrames: minFrames == Int.max ? 0 : minFrames,
            maxFrames: maxFrames,
            nominalIntervalMs: snapshot.nominalCallbackSeconds * 1000,
            intervalMinMs: intervalsMs.first ?? 0,
            intervalP50Ms: pct(intervalsMs, 0.50),
            intervalP95Ms: pct(intervalsMs, 0.95),
            intervalP99Ms: pct(intervalsMs, 0.99),
            intervalMaxMs: intervalsMs.last ?? 0,
            maxIntervalCallbackIndex: maxIntervalIdx >= 0 ? maxIntervalIdx + 1 : -1,
            wallP50Us: pct(wallsUs, 0.50),
            wallP95Us: pct(wallsUs, 0.95),
            wallMaxUs: wallsUs.last ?? 0,
            maxWallCallbackIndex: maxWallIdx,
            cpuMaxUs: cpusUs.last ?? 0,
            lateCallbacks: lateCallbacks.load(ordering: .relaxed),
            processorOverloads: overloads.load(ordering: .relaxed),
            firstOverloadCallbackIndex: firstOverloadCallback.load(ordering: .relaxed),
            nonZeroOutputViolations: nonZeroViolations.load(ordering: .relaxed)
        )
    }
}

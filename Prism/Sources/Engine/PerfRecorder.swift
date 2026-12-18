import Foundation
import IOKit
import StemSeparation
import Synchronization

/// Watches how hard live separation is working and why it falls behind.
///
/// Every chunk the engine runs is timed stage by stage; every half second the recorder adds what
/// the rest of the Mac is doing (GPU busy-ness, thermal state, CPU). Everything goes to a JSON-lines
/// file in `~/Library/Logs/Prism` for `Prism --perf-report`, and the recent past stays in memory
/// for the Performance window.
@Observable
final class PerfRecorder {
    private nonisolated struct Session: Encodable, Sendable {
        let type = "session"
        let time: Date
        let machine: String
        let os: String
        let mode: String
        let plan: String
        let step: Double
        let device: String
        let rate: Double
        let source: String
    }

    nonisolated struct SystemSample: Codable, Sendable {
        var type: String? = "system"
        var time: Date
        /// Whole-GPU utilisation from the driver, 0…1.
        var gpuDevice: Double?
        /// The share of the last interval Prism's chunks spent on the GPU, 0…1.
        var gpuPrism: Double
        var thermal: String
        var lowPower: Bool
        var load: Double
        /// Prism's CPU use, in cores.
        var cpu: Double
        var callbackPeak: Double
        var callbackPeakCPU: Double?
        var callbackBudget: Double
        /// Running totals: callbacks slower than their buffer, and Core Audio overloads (audible glitches).
        var lateCallbacks: Int?
        var overloads: Int?
        /// Every few seconds: GPU share by app (excluding Prism), from the driver's per-client accounting.
        var gpuApps: [String: Double]?
        var latency: Double
        var underruns: Int
        var mode: String
        var playing: Bool
    }

    nonisolated struct Chunk: Codable, Identifiable, Sendable {
        var type: String? = "chunk"
        var id: Int
        var time: Date
        var emitted: Double
        var step: Double
        var backlog: Double
        var headroom: Double
        var resampleIn: Double
        var prepare: Double
        var graph: Double
        var gpu: Double
        var native: Double?
        var readback: Double
        var assemble: Double
        var resampleOut: Double
        var total: Double
        /// Slowest individual block inside an aggregated high-rate native window.
        var peakTotal: Double?
        /// Individual wall times in compact integer microseconds for session-wide percentiles.
        var blockTimesMicros: [Int]?
        /// Number of blocks represented by this record (nil or 1 for single chunks).
        var sampleCount: Int?
        var activeMemory: Int
        var cacheMemory: Int
        var peakMemory: Int?
        var afterRestart: Bool?
    }

    nonisolated struct Event: Codable, Identifiable, Sendable {
        var type: String? = "event"
        var id: Int
        var time: Date
        var name: String
        var detail: String
    }

    struct Snapshot {
        var analysis: PerfAnalysis?
        var windowChunks: [Chunk]
        var windowSamples: [SystemSample]
    }

    @ObservationIgnored private(set) var chunks: [Chunk] = []
    @ObservationIgnored private(set) var samples: [SystemSample] = []
    @ObservationIgnored private(set) var events: [Event] = []
    private(set) var snapshot = Snapshot(analysis: nil, windowChunks: [], windowSamples: [])
    private(set) var fileURL: URL?

    @ObservationIgnored private var nextID = 0
    @ObservationIgnored private var samplingEpoch = 0
    @ObservationIgnored private var activeViewers = 0
    @ObservationIgnored private var lastGPUMonotonic = ContinuousClock.now
    @ObservationIgnored private var lastSampleMonotonic: ContinuousClock.Instant?
    @ObservationIgnored private var lastCPU: Double?
    @ObservationIgnored private var lastCumulativeGPU = 0.0
    @ObservationIgnored private var lastUnderruns = 0
    @ObservationIgnored private var lastOverloads = 0
    @ObservationIgnored private var pendingCallback: LiveEngine.CallbackReport?
    @ObservationIgnored private let sampler = SystemSampler()
    @ObservationIgnored private let writer = LogWriter()

    /// True while the Performance window is visible and observing live samples.
    var isObserved: Bool { activeViewers > 0 }
    @ObservationIgnored var onObservationChanged: (() -> Void)?
    func addViewer() {
        let wasObserved = isObserved
        activeViewers += 1
        refreshSnapshot()
        if !wasObserved { onObservationChanged?() }
    }
    func removeViewer() {
        let wasObserved = isObserved
        activeViewers = max(0, activeViewers - 1)
        if wasObserved && !isObserved { onObservationChanged?() }
    }

    private func refreshSnapshot() {
        guard isObserved else { return }
        let windowChunks = Array(chunks.suffix(90))
        let start = windowChunks.first?.time ?? Date().addingTimeInterval(-180)
        let windowSamples = samples.filter { $0.time >= start }
        let analysis = PerfAnalysis(chunks: chunks, samples: samples, events: events)
        snapshot = Snapshot(analysis: analysis, windowChunks: windowChunks, windowSamples: windowSamples)
    }

    /// Runs IOKit GPU queries and process readings off the MainActor and caches `IOAccelerator`
    /// handles across ticks so we avoid repeated Mach service matching.
    private nonisolated final class SystemSampler: @unchecked Sendable {
        struct Reading: Sendable {
            let sampledAt: ContinuousClock.Instant
            let gpuDevice: Double?
            let gpuApps: [String: Double]?
            let thermal: String
            let lowPower: Bool
            let load: Double
            let cpu: Double
        }

        private let queue = DispatchQueue(label: "com.mattfalconer.Prism.perfsampler", qos: .utility)
        private let inFlight = Atomic<Bool>(false)
        private var accelerators: [io_service_t] = []
        private var lastGPUTimes: [String: UInt64] = [:]
        private var lastGPUTimesAt: ContinuousClock.Instant?

        deinit {
            for service in accelerators { IOObjectRelease(service) }
        }

        func reset() {
            queue.async { [self] in
                lastGPUTimes = [:]
                lastGPUTimesAt = nil
            }
        }

        /// Captures one system sample on the utility queue. Returns false if a prior sample is still in flight.
        @discardableResult
        func sample(includeApps: Bool, completion: @escaping @Sendable (Reading) -> Void) -> Bool {
            guard !inFlight.exchange(true, ordering: .acquiring) else { return false }
            queue.async { [self] in
                defer { inFlight.store(false, ordering: .releasing) }
                let monotonicNow = ContinuousClock.now
                let gpuDevice = readGPUUtilization()
                var gpuApps: [String: Double]?
                if includeApps {
                    let elapsed = lastGPUTimesAt.map { (monotonicNow - $0).seconds }
                    if elapsed == nil || elapsed! >= 5 {
                        let times = readGPUTimeByApp()
                        if let elapsed, elapsed >= 5, elapsed < 30 {
                            var shares: [String: Double] = [:]
                            for (app, time) in times where app != "Prism" {
                                // Ignore decreasing counters when a GPU client restarts.
                                if let previous = lastGPUTimes[app], time >= previous {
                                    let share = Double(time - previous) / 1e9 / elapsed
                                    if share > 0.01 { shares[app] = min(share, 1) }
                                }
                            }
                            gpuApps = shares
                        }
                        lastGPUTimes = times
                        lastGPUTimesAt = monotonicNow
                    }
                }
                let cpuSampledAt = ContinuousClock.now
                let reading = Reading(
                    sampledAt: cpuSampledAt,
                    gpuDevice: gpuDevice,
                    gpuApps: gpuApps,
                    thermal: PerfRecorder.thermalName,
                    lowPower: ProcessInfo.processInfo.isLowPowerModeEnabled,
                    load: PerfRecorder.loadAverage,
                    cpu: PerfRecorder.cpuSeconds()
                )
                completion(reading)
            }
            return true
        }

        private func ensureAccelerators() {
            guard accelerators.isEmpty else { return }
            var iterator: io_iterator_t = 0
            guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOAccelerator"), &iterator) == KERN_SUCCESS else {
                return
            }
            defer { IOObjectRelease(iterator) }
            while case let service = IOIteratorNext(iterator), service != 0 {
                accelerators.append(service)
            }
        }

        private func resetAccelerators() {
            for service in accelerators { IOObjectRelease(service) }
            accelerators.removeAll(keepingCapacity: true)
        }

        private func readGPUUtilization() -> Double? {
            ensureAccelerators()
            var result: Double?
            var failed = false
            for service in accelerators {
                guard let property = IORegistryEntryCreateCFProperty(service, "PerformanceStatistics" as CFString, kCFAllocatorDefault, 0),
                      let statistics = property.takeRetainedValue() as? [String: Any],
                      let utilisation = (statistics["Device Utilization %"] as? NSNumber)?.doubleValue else {
                    failed = true
                    continue
                }
                result = max(result ?? 0, utilisation / 100)
            }
            if result == nil, failed, !accelerators.isEmpty {
                resetAccelerators()
            }
            return result
        }

        private func readGPUTimeByApp() -> [String: UInt64] {
            ensureAccelerators()
            var result: [String: UInt64] = [:]
            for accelerator in accelerators {
                var clients: io_iterator_t = 0
                guard IORegistryEntryGetChildIterator(accelerator, kIOServicePlane, &clients) == KERN_SUCCESS else { continue }
                defer { IOObjectRelease(clients) }
                while case let client = IOIteratorNext(clients), client != 0 {
                    defer { IOObjectRelease(client) }
                    guard let creator = IORegistryEntryCreateCFProperty(client, "IOUserClientCreator" as CFString, kCFAllocatorDefault, 0)?
                            .takeRetainedValue() as? String,
                          let usage = IORegistryEntryCreateCFProperty(client, "AppUsage" as CFString, kCFAllocatorDefault, 0)?
                            .takeRetainedValue() as? [[String: Any]] else { continue }
                    // "pid 123, Name"
                    let name = creator.split(separator: ",", maxSplits: 1).last.map { $0.trimmingCharacters(in: .whitespaces) } ?? creator
                    let time = usage.compactMap { ($0["accumulatedGPUTime"] as? NSNumber)?.uint64Value }.reduce(0, +)
                    result[name, default: 0] += time
                }
            }
            return result
        }
    }
    /// Serialises JSON-lines file I/O off the MainActor and defers creating the file until a session
    /// actually produces data, so transient route-change rebuilds don't leave empty logs behind.
    private nonisolated final class LogWriter: @unchecked Sendable {
        private let queue = DispatchQueue(label: "com.mattfalconer.Prism.perflog", qos: .utility)
        private let encoder: JSONEncoder = {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .millisecondsSince1970
            encoder.outputFormatting = [.sortedKeys]
            return encoder
        }()

        private var url: URL?
        private var handle: FileHandle?
        private var pendingHeader: [Data] = []
        private var bytesWritten = 0
        private let limitReached = Atomic<Bool>(false)
        private static let maxBytes = 50_000_000

        func start(url: URL, session: Session) {
            limitReached.store(false, ordering: .relaxed)
            queue.async { [self] in
                try? handle?.close()
                handle = nil
                self.url = url
                pendingHeader = line(for: session).map { [$0] } ?? []
                bytesWritten = 0
                limitReached.store(false, ordering: .relaxed)
            }
        }

        func write<T: Encodable & Sendable>(_ value: T, activate: Bool) {
            guard !limitReached.load(ordering: .relaxed) else { return }
            queue.async { [self] in
                guard !limitReached.load(ordering: .relaxed), let url, let data = line(for: value) else { return }
                if handle == nil {
                    if !activate {
                        pendingHeader.append(data)
                        return
                    }
                    try? FileManager.default.createDirectory(at: PerfRecorder.folder, withIntermediateDirectories: true)
                    FileManager.default.createFile(atPath: url.path, contents: nil)
                    handle = try? FileHandle(forWritingTo: url)
                    PerfRecorder.pruneOldLogs()
                    for line in pendingHeader { appendLocked(line) }
                    pendingHeader.removeAll(keepingCapacity: false)
                }
                appendLocked(data)
            }
        }

        func end() {
            queue.async { [self] in
                try? handle?.close()
                handle = nil
                url = nil
                pendingHeader.removeAll(keepingCapacity: false)
                bytesWritten = 0
                limitReached.store(false, ordering: .relaxed)
            }
        }

        private func line(for value: some Encodable) -> Data? {
            guard var data = try? encoder.encode(value) else { return nil }
            data.append(0x0A)
            return data
        }

        private func appendLocked(_ data: Data) {
            guard let handle, bytesWritten < Self.maxBytes else {
                limitReached.store(true, ordering: .relaxed)
                return
            }
            try? handle.write(contentsOf: data)
            bytesWritten += data.count
            if bytesWritten >= Self.maxBytes {
                limitReached.store(true, ordering: .relaxed)
            }
        }
    }

    nonisolated static var folder: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Prism", isDirectory: true)
    }

    /// Opens a new log for a session on `engine`.
    func begin(mode: LatencyMode, engine: LiveEngine, source: String) {
        end()
        samplingEpoch += 1
        lastUnderruns = 0
        lastOverloads = 0
        lastGPUMonotonic = ContinuousClock.now
        lastSampleMonotonic = nil
        lastCPU = nil
        lastCumulativeGPU = engine.cumulativeGPUSeconds
        pendingCallback = nil
        sampler.reset()
        chunks = []
        samples = []
        events = []
        snapshot = Snapshot(analysis: nil, windowChunks: [], windowSamples: [])
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let stamp = formatter.string(from: Date())
        let url = Self.folder.appendingPathComponent("perf-\(stamp)-\(UUID().uuidString).jsonl")
        fileURL = url
        var size = 0
        sysctlbyname("hw.model", nil, &size, nil, 0)
        var model = [CChar](repeating: 0, count: max(size, 1))
        sysctlbyname("hw.model", &model, &size, nil, 0)
        let machine = String(decoding: model.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        let plan = engine.stats.plan
        let session = Session(
            time: Date(), machine: machine, os: ProcessInfo.processInfo.operatingSystemVersionString,
            mode: engine.separationModel.usesLatencyPresets ? mode.rawValue : engine.separationModel.rawValue,
            plan: plan.description, step: engine.stepSeconds, device: engine.outputDeviceName,
            rate: engine.sampleRate, source: source)
        writer.start(url: url, session: session)
    }

    func end() {
        samplingEpoch += 1
        lastSampleMonotonic = nil
        lastCPU = nil
        pendingCallback = nil
        sampler.reset()
        writer.end()
    }

    func event(_ name: String, _ detail: String = "") {
        let event = Event(id: nextID, time: Date(), name: name, detail: detail)
        nextID += 1
        events.append(event)
        if events.count > 200 { events.removeFirst(events.count - 200) }
        writer.write(event, activate: name != "start")
        refreshSnapshot()
    }

    /// Collects the engine's chunk records and schedules one off-main-thread system sample when active.
    func tick(engine: LiveEngine, stats: LiveEngine.Stats, mode: LatencyMode) {
        let now = Date()
        let step = engine.stepSeconds

        let drained = engine.drainChunkRecords()
        if step < 0.1, drained.count > 1 {
            // High-rate native models emit ~47 blocks/s. Keep one record per tick for the charts
            // and log, with individual wall times for percentiles across windows.
            let count = Double(drained.count)
            let mean = { (kp: KeyPath<LiveEngine.ChunkRecord, Double>) in drained.reduce(0.0) { $0 + $1[keyPath: kp] } / count }
            let blockTimesMicros = drained.map { max(1, Int(($0.total * 1_000_000).rounded())) }
            let last = drained.last!
            let chunk = Chunk(
                id: nextID, time: last.time, emitted: mean(\.emitted), step: step,
                backlog: drained.map(\.backlog).max() ?? 0, headroom: drained.map(\.headroom).min() ?? 0,
                resampleIn: mean(\.resampleIn), prepare: mean(\.prepare), graph: mean(\.graph),
                gpu: mean(\.gpu), native: mean(\.native), readback: mean(\.readback),
                assemble: mean(\.assemble), resampleOut: mean(\.resampleOut), total: mean(\.total),
                peakTotal: drained.map(\.total).max(), blockTimesMicros: blockTimesMicros, sampleCount: drained.count,
                activeMemory: last.activeMemory, cacheMemory: last.cacheMemory, peakMemory: drained.map(\.peakMemory).max(),
                afterRestart: drained.contains(where: \.afterRestart))
            nextID += 1
            chunks.append(chunk)
            writer.write(chunk, activate: true)
        } else {
            for record in drained {
                let chunk = Chunk(
                    id: nextID, time: record.time, emitted: record.emitted, step: step, backlog: record.backlog,
                    headroom: record.headroom, resampleIn: record.resampleIn, prepare: record.prepare,
                    graph: record.graph, gpu: record.gpu, native: record.native > 0 ? record.native : nil,
                    readback: record.readback, assemble: record.assemble, resampleOut: record.resampleOut,
                    total: record.total, activeMemory: record.activeMemory, cacheMemory: record.cacheMemory,
                    peakMemory: record.peakMemory, afterRestart: record.afterRestart)
                nextID += 1
                chunks.append(chunk)
                writer.write(chunk, activate: true)
            }
        }
        if chunks.count > 400 { chunks.removeFirst(chunks.count - 400) }

        if stats.underruns > lastUnderruns {
            event("underrun", String(format: "headroom ran out; delay now %.1f s", stats.latency))
        }
        lastUnderruns = stats.underruns

        let latestCallback = engine.drainCallbackReport()
        if latestCallback.overloads > lastOverloads {
            event("overload", String(format: "audio glitch: slowest callback %.1f ms (%.1f ms CPU) of %.1f ms",
                                     latestCallback.peak * 1000, latestCallback.peakCPU * 1000,
                                     Double(latestCallback.frames) / engine.sampleRate * 1000))
        }
        lastOverloads = latestCallback.overloads

        // Merge with any undelivered callback report so peaks are never lost if a prior sample is in flight.
        let callback: LiveEngine.CallbackReport
        if let previous = pendingCallback {
            let useLatestPeak = latestCallback.peak >= previous.peak
            callback = LiveEngine.CallbackReport(
                peak: max(previous.peak, latestCallback.peak),
                peakCPU: useLatestPeak ? latestCallback.peakCPU : previous.peakCPU,
                frames: latestCallback.frames > 0 ? latestCallback.frames : previous.frames,
                late: latestCallback.late,
                overloads: latestCallback.overloads
            )
        } else {
            callback = latestCallback
        }

        // When held, paused, or silent with no Performance window open, skip IOKit/system polling completely.
        let active = !stats.held && (stats.playing || stats.receivingAudio || !drained.isEmpty)
        guard active || isObserved else {
            samplingEpoch += 1
            lastGPUMonotonic = ContinuousClock.now
            lastSampleMonotonic = nil
            lastCumulativeGPU = engine.cumulativeGPUSeconds
            lastCPU = nil
            pendingCallback = nil
            return
        }

        let gpuSampledAt = ContinuousClock.now
        let cumulativeGPU = engine.cumulativeGPUSeconds
        let callbackBudget = Double(callback.frames) / engine.sampleRate
        let modeName = engine.separationModel.usesLatencyPresets ? mode.rawValue : engine.separationModel.rawValue
        let latency = stats.latency
        let underruns = stats.underruns
        let playing = stats.playing
        let epoch = samplingEpoch
        let includeApps = (playing && !stats.held) || isObserved

        let accepted = sampler.sample(includeApps: includeApps) { [weak self] reading in
            Task { @MainActor [weak self] in
                guard let self, self.samplingEpoch == epoch else { return }
                let gpuInterval = max((gpuSampledAt - self.lastGPUMonotonic).seconds, 0.05)
                let gpuPrism = min(max((cumulativeGPU - self.lastCumulativeGPU) / gpuInterval, 0), 1)
                let cpuShare: Double
                if let prevCPU = self.lastCPU, let prevAt = self.lastSampleMonotonic {
                    let cpuInterval = max((reading.sampledAt - prevAt).seconds, 0.05)
                    cpuShare = max(0, reading.cpu - prevCPU) / cpuInterval
                } else {
                    cpuShare = 0
                }
                self.lastGPUMonotonic = gpuSampledAt
                self.lastSampleMonotonic = reading.sampledAt
                self.lastCumulativeGPU = cumulativeGPU
                self.lastCPU = reading.cpu

                let sample = SystemSample(
                    time: now, gpuDevice: reading.gpuDevice, gpuPrism: gpuPrism,
                    thermal: reading.thermal, lowPower: reading.lowPower, load: reading.load,
                    cpu: cpuShare, callbackPeak: callback.peak, callbackPeakCPU: callback.peakCPU,
                    callbackBudget: callbackBudget, lateCallbacks: callback.late,
                    overloads: callback.overloads, gpuApps: reading.gpuApps, latency: latency,
                    underruns: underruns, mode: modeName, playing: playing)
                self.samples.append(sample)
                if self.samples.count > 720 { self.samples.removeFirst(self.samples.count - 720) }
                // Twice a second adds up over a day; while paused the samples say nothing new, so keep them in
                // memory for the Performance window only.
                if playing { self.writer.write(sample, activate: true) }
                self.refreshSnapshot()
            }
        }
        if accepted {
            pendingCallback = nil
        } else {
            pendingCallback = callback
            if !drained.isEmpty { refreshSnapshot() }
        }
    }

    /// Keeps the newest 20 logs.
    private nonisolated static func pruneOldLogs() {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        let modified = { (url: URL) in (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast }
        let logs = files.filter { $0.lastPathComponent.hasPrefix("perf-") }.sorted { modified($0) > modified($1) }
        for old in logs.dropFirst(20) { try? FileManager.default.removeItem(at: old) }
    }

    // MARK: System readings

    nonisolated static var thermalName: String {
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: "nominal"
        case .fair: "fair"
        case .serious: "serious"
        case .critical: "critical"
        @unknown default: "unknown"
        }
    }

    nonisolated static var loadAverage: Double {
        var loads = [Double](repeating: 0, count: 3)
        return getloadavg(&loads, 3) > 0 ? loads[0] : 0
    }

    /// CPU time this process has used, user plus system.
    nonisolated static func cpuSeconds() -> Double {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        func seconds(_ t: timeval) -> Double { Double(t.tv_sec) + Double(t.tv_usec) / 1e6 }
        return seconds(usage.ru_utime) + seconds(usage.ru_stime)
    }
}

import Foundation
import IOKit
import StemSeparation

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

    private(set) var chunks: [Chunk] = []
    private(set) var samples: [SystemSample] = []
    private(set) var events: [Event] = []
    private(set) var fileURL: URL?

    @ObservationIgnored private var nextID = 0
    @ObservationIgnored private var lastSampleTime = Date()
    @ObservationIgnored private var lastCPU = PerfRecorder.cpuSeconds()
    @ObservationIgnored private var lastCumulativeGPU = 0.0
    @ObservationIgnored private var lastUnderruns = 0
    @ObservationIgnored private var lastOverloads = 0
    @ObservationIgnored private var lastGPUTimes: [String: UInt64] = [:]
    @ObservationIgnored private var lastGPUTimesAt = Date.distantPast
    @ObservationIgnored private let writer = LogWriter()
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
        private static let maxBytes = 50_000_000

        func start(url: URL, session: Session) {
            queue.async { [self] in
                try? handle?.close()
                handle = nil
                self.url = url
                pendingHeader = line(for: session).map { [$0] } ?? []
                bytesWritten = 0
            }
        }

        func write<T: Encodable & Sendable>(_ value: T, activate: Bool) {
            queue.async { [self] in
                guard let url, let data = line(for: value) else { return }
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
            }
        }

        private func line(for value: some Encodable) -> Data? {
            guard var data = try? encoder.encode(value) else { return nil }
            data.append(0x0A)
            return data
        }

        private func appendLocked(_ data: Data) {
            guard let handle, bytesWritten < Self.maxBytes else { return }
            try? handle.write(contentsOf: data)
            bytesWritten += data.count
        }
    }

    nonisolated static var folder: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Prism", isDirectory: true)
    }

    /// Opens a new log for a session on `engine`.
    func begin(mode: LatencyMode, engine: LiveEngine, source: String) {
        end()
        lastUnderruns = 0
        lastOverloads = 0
        lastSampleTime = Date()
        lastCPU = Self.cpuSeconds()
        lastCumulativeGPU = engine.cumulativeGPUSeconds
        chunks = []
        samples = []
        events = []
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
        writer.end()
    }

    func event(_ name: String, _ detail: String = "") {
        let event = Event(id: nextID, time: Date(), name: name, detail: detail)
        nextID += 1
        events.append(event)
        if events.count > 200 { events.removeFirst(events.count - 200) }
        writer.write(event, activate: name != "start")
    }

    /// Collects the engine's chunk records and one system sample.
    func tick(engine: LiveEngine, stats: LiveEngine.Stats, mode: LatencyMode) {
        let now = Date()
        let interval = max(now.timeIntervalSince(lastSampleTime), 0.05)
        lastSampleTime = now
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

        let cpu = Self.cpuSeconds()
        let cumulativeGPU = engine.cumulativeGPUSeconds
        let gpuPrism = min(max((cumulativeGPU - lastCumulativeGPU) / interval, 0), 1)
        lastCumulativeGPU = cumulativeGPU

        let callback = engine.drainCallbackReport()
        if callback.overloads > lastOverloads {
            event("overload", String(format: "audio glitch: slowest callback %.1f ms (%.1f ms CPU) of %.1f ms",
                                     callback.peak * 1000, callback.peakCPU * 1000, Double(callback.frames) / engine.sampleRate * 1000))
        }
        lastOverloads = callback.overloads

        var gpuApps: [String: Double]?
        if now.timeIntervalSince(lastGPUTimesAt) >= 5 {
            let times = Self.gpuTimeByApp()
            let elapsed = now.timeIntervalSince(lastGPUTimesAt)
            if elapsed < 30 {
                var shares: [String: Double] = [:]
                for (app, time) in times where app != "Prism" {
                    let share = Double(time &- (lastGPUTimes[app] ?? time)) / 1e9 / elapsed
                    if share > 0.01 { shares[app] = min(share, 1) }
                }
                gpuApps = shares
            }
            lastGPUTimes = times
            lastGPUTimesAt = now
        }
        let sample = SystemSample(
            time: now, gpuDevice: Self.gpuUtilization(), gpuPrism: gpuPrism,
            thermal: Self.thermalName, lowPower: ProcessInfo.processInfo.isLowPowerModeEnabled, load: Self.loadAverage,
            cpu: (cpu - lastCPU) / interval, callbackPeak: callback.peak, callbackPeakCPU: callback.peakCPU,
            callbackBudget: Double(callback.frames) / engine.sampleRate, lateCallbacks: callback.late,
            overloads: callback.overloads, gpuApps: gpuApps, latency: stats.latency,
            underruns: stats.underruns, mode: engine.separationModel.usesLatencyPresets ? mode.rawValue : engine.separationModel.rawValue,
            playing: stats.playing)
        lastCPU = cpu
        samples.append(sample)
        if samples.count > 720 { samples.removeFirst(samples.count - 720) }
        // Twice a second adds up over a day; while paused the samples say nothing new, so keep them in
        // memory for the Performance window only.
        if stats.playing { writer.write(sample, activate: true) }
    }

    /// Keeps the newest 20 logs.
    private nonisolated static func pruneOldLogs() {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        let modified = { (url: URL) in (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast }
        let logs = files.filter { $0.lastPathComponent.hasPrefix("perf-") }.sorted { modified($0) > modified($1) }
        for old in logs.dropFirst(20) { try? FileManager.default.removeItem(at: old) }
    }

    // MARK: System readings

    /// The GPU's own utilisation figure (what Activity Monitor's GPU History shows).
    static func gpuUtilization() -> Double? {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOAccelerator"), &iterator) == KERN_SUCCESS else {
            return nil
        }
        defer { IOObjectRelease(iterator) }
        var result: Double?
        while true {
            let service = IOIteratorNext(iterator)
            guard service != 0 else { break }
            defer { IOObjectRelease(service) }
            guard let property = IORegistryEntryCreateCFProperty(service, "PerformanceStatistics" as CFString, kCFAllocatorDefault, 0),
                  let statistics = property.takeRetainedValue() as? [String: Any],
                  let utilisation = (statistics["Device Utilization %"] as? NSNumber)?.doubleValue else { continue }
            result = max(result ?? 0, utilisation / 100)
        }
        return result
    }

    /// Total GPU time (ns) per app so far, from each GPU client's `AppUsage`, keyed by process name.
    static func gpuTimeByApp() -> [String: UInt64] {
        var result: [String: UInt64] = [:]
        var accelerators: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOAccelerator"), &accelerators) == KERN_SUCCESS else {
            return result
        }
        defer { IOObjectRelease(accelerators) }
        while case let accelerator = IOIteratorNext(accelerators), accelerator != 0 {
            defer { IOObjectRelease(accelerator) }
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

    static var thermalName: String {
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: "nominal"
        case .fair: "fair"
        case .serious: "serious"
        case .critical: "critical"
        @unknown default: "unknown"
        }
    }

    static var loadAverage: Double {
        var loads = [Double](repeating: 0, count: 3)
        return getloadavg(&loads, 3) > 0 ? loads[0] : 0
    }

    /// CPU time this process has used, user plus system.
    static func cpuSeconds() -> Double {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        func seconds(_ t: timeval) -> Double { Double(t.tv_sec) + Double(t.tv_usec) / 1e6 }
        return seconds(usage.ru_utime) + seconds(usage.ru_stime)
    }
}

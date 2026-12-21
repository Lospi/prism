import AppKit
import CoreAudio
import MLX
import ServiceManagement
import StemSeparation
import SwiftUI

/// One stem's channel strip.
struct Stem: Identifiable, Equatable {
    let id: String
    let title: String
    let symbol: String
    let color: Color
    /// Fader position, 0…1 (gain is its square, so 1 is unity).
    var level: Double = 1
    var muted = false
    var soloed = false

    static let catalogue: [Stem] = [
        Stem(id: "vocals", title: "Vocals", symbol: "music.mic", color: Color(hex: 0xFF375F)),
        Stem(id: "drums", title: "Drums", symbol: "metronome", color: Color(hex: 0xFFD60A)),
        Stem(id: "bass", title: "Bass", symbol: "waveform.path", color: Color(hex: 0x5E5CE6)),
        Stem(id: "guitar", title: "Guitar", symbol: "guitars", color: Color(hex: 0xFF9F0A)),
        Stem(id: "piano", title: "Keys", symbol: "pianokeys", color: Color(hex: 0x66D4CF)),
        Stem(id: "other", title: "Other", symbol: "sparkles", color: Color(hex: 0x30B0C7)),
    ]

    static let twoStemCatalogue: [Stem] = [
        catalogue[0],
        Stem(id: "backing", title: "Backing Track", symbol: "music.note.list", color: Color(hex: 0x30B0C7)),
    ]
}

enum Preset: String, CaseIterable, Identifiable {
    case original, instrumental, karaoke, acappella, rhythm
    var id: Self { self }

    var title: String {
        switch self {
        case .original: "Original"
        case .instrumental: "Instrumental"
        case .karaoke: "Karaoke"
        case .acappella: "A Cappella"
        case .rhythm: "Rhythm"
        }
    }

    var symbol: String {
        switch self {
        case .original: "waveform"
        case .instrumental: "mic.slash"
        case .karaoke: "music.microphone"
        case .acappella: "person.wave.2"
        case .rhythm: "metronome"
        }
    }
}

/// How far behind real time Prism plays, traded against how much the model hears before deciding.
enum LatencyMode: String, CaseIterable, Identifiable {
    case responsive, balanced, studio
    var id: Self { self }

    var title: String {
        switch self {
        case .responsive: "Responsive"
        case .balanced: "Balanced"
        case .studio: "Studio"
        }
    }

    var detail: String {
        switch self {
        case .responsive: "about 3 s behind, works the GPU hardest"
        case .balanced: "about 5 s behind"
        case .studio: "about 8 s behind, cleanest and lightest"
        }
    }

    var plan: StreamingPlan {
        switch self {
        case .responsive: .seconds(context: 9.3, step: 1, lookahead: 0.5)
        case .balanced: .seconds(context: 9.3, step: 2, lookahead: 1)
        case .studio: .seconds(context: 9.3, step: 3, lookahead: 3)
        }
    }
}

nonisolated enum SeparationModel: String, CaseIterable, Identifiable {
    case roformer, appleAudioMix, appleSoundIsolation
    case instHQ3 = "inst-hq3"
    var id: Self { self }

    var title: String {
        switch self {
        case .roformer: "BS-RoFormer SW"
        case .appleAudioMix: "Apple Audio Mix (Experimental)"
        case .appleSoundIsolation: "Apple Sound Isolation"
        case .instHQ3: "Inst HQ3 (Experimental)"
        }
    }

    var shortTitle: String {
        switch self {
        case .roformer: "BS-RoFormer SW"
        case .appleAudioMix: "Audio Mix"
        case .appleSoundIsolation: "Sound Isolation"
        case .instHQ3: "Inst HQ3"
        }
    }

    var isNative: Bool { self == .appleAudioMix || self == .appleSoundIsolation }
    var usesLatencyPresets: Bool { self == .roformer }
    static let hq3Plan = StreamingPlan.seconds(context: 1.46, step: 0.3, lookahead: 0.08, crossfade: 0.03)

    /// Cheap check that the system pieces a native model needs are present. False for RoFormer.
    var hasNativeAssets: Bool {
        switch self {
        case .roformer, .instHQ3: false
        case .appleAudioMix: NativeAudioMix.hasSystemAssets
        case .appleSoundIsolation: NativeSoundIsolation.isComponentAvailable
        }
    }

    /// Builds the model's separator off the main actor; nil for RoFormer.
    @concurrent
    func prepareNativeSeparator() async throws -> (any NativeSeparator)? {
        switch self {
        case .roformer, .instHQ3: nil
        case .appleAudioMix: try await NativeAudioMix.prepare()
        case .appleSoundIsolation: try await NativeSoundIsolation.prepare()
        }
    }

    /// Synchronous variant for the CLI live test; nil for RoFormer.
    func makeNativeSeparator() throws -> (any NativeSeparator)? {
        switch self {
        case .roformer, .instHQ3: nil
        case .appleAudioMix: try NativeAudioMix()
        case .appleSoundIsolation: try NativeSoundIsolation()
        }
    }
}

@Observable
final class PrismModel {
    /// First run: where the stem model download has got to.
    struct Install: Equatable {
        enum Step: Equatable { case downloading, checking, preparing }
        var step = Step.downloading
        var received: Int64 = 0
        var total: Int64
        /// Smoothed estimate, once there's enough to go on.
        var secondsLeft: Double?
        var fraction: Double { total > 0 ? min(1, Double(received) / Double(total)) : 0 }
    }

    enum Status: Equatable {
        case off
        /// First run only: fetching and preparing the stem model.
        case installing(Install)
        case loading
        case waiting(String)
        case live
        case failed(String)
        case capturePermissionDenied
    }

    private(set) var status = Status.off {
        didSet {
            // Once Prism is listening, the first-run setup page has done its job.
            switch status {
            case .waiting, .live: settingUp = false
            default: break
            }
        }
    }
    var stems = Stem.catalogue {
        didSet {
            // Any change to the mix leaves the untouched original.
            if bypass, stems != stemCatalogue { bypass = false }
            applyGains()
        }
    }
    var bypass = false { didSet { applyGains() } }
    private(set) var separationModel = SeparationModel.roformer
    private var availableNativeModels: Set<SeparationModel> = []
    private var preparationTask: Task<Void, Never>?

    var availableModels: [SeparationModel] {
        SeparationModel.allCases.filter { !$0.isNative || availableNativeModels.contains($0) }
    }

    var usesNativeModel: Bool { separationModel.isNative }

    private var stemCatalogue: [Stem] { separationModel == .roformer ? Stem.catalogue : Stem.twoStemCatalogue }

    var presets: [Preset] {
        separationModel == .roformer ? Preset.allCases : Preset.allCases.filter { $0 != .rhythm }
    }
    private(set) var source = AudioSource.spotify
    private(set) var sources: [AudioSource] = []
    var mode: LatencyMode = LatencyMode(rawValue: UserDefaults.standard.string(forKey: "mode") ?? "") ?? .balanced {
        didSet {
            UserDefaults.standard.set(mode.rawValue, forKey: "mode")
            if separationModel.usesLatencyPresets, let engine {
                engine.setPlan(mode.plan)
                perf.event("mode", "\(mode.title): \(mode.plan)")
            }
        }
    }
    private(set) var stats: LiveEngine.Stats?
    private(set) var noAudioInput = false
    let nowPlaying = NowPlaying()
    let perf = PerfRecorder()

    private(set) var engine: LiveEngine?
    var sampleRates: (input: Double, model: Double, output: Double?)? {
        guard let engine else { return nil }
        return (engine.sampleRate, engine.modelSampleRate, outputNominalRate > 0 ? outputNominalRate : nil)
    }

    private var prepared: (model: SeparationModel, separator: any StreamingChunkModel)?
    private var separator: (any StreamingChunkModel)? {
        guard prepared?.model == separationModel else { return nil }
        return prepared?.separator
    }
    private var streamingPlan: StreamingPlan { separationModel == .instHQ3 ? SeparationModel.hq3Plan : mode.plan }
    private var tappedProcesses: [AudioObjectID] = []
    private var listeners: [AudioListener] = []
    private var statsTimer: Timer?
    private var statsTimerInterval: TimeInterval = 0
    private var idleStatsSince: Date?
    private var silentSince: ContinuousClock.Instant?
    private var visiblePanels = 0
    /// Rebuilds the tap if the output device's sample rate changes under it (AirPods switching to a call).
    private var rateListener: AudioListener?
    private var outputNominalRate = 0.0
    /// Coalesces rapid Core Audio route/process notifications so device switches don't rebuild twice.
    private var rebuildTask: Task<Void, Never>?
    /// Releases idle MLX model weights after Prism stays off for a while so unified RAM returns to macOS.
    private var idleUnloadTask: Task<Void, Never>?
    private var memoryPressureSource: DispatchSourceMemoryPressure?
    private static let idleUnloadDelay: Duration = .seconds(300)

    var isOn: Bool { status != .off }
    var isFailed: Bool {
        switch status {
        case .failed, .capturePermissionDenied: true
        default: false
        }
    }

    private static var unsupportedNativeKey: String {
        "unsupportedNativeModels.\(ProcessInfo.processInfo.operatingSystemVersionString)"
    }

    init() {
        let available = AudioSource.available()
        if let saved = UserDefaults.standard.string(forKey: "source"),
           let match = available.first(where: { $0.id == saved }) ?? (saved == "system" ? .system : nil) {
            source = match
        }
        var initialSources = available
        if !initialSources.contains(source), source != .system { initialSources.insert(source, at: 0) }
        sources = initialSources

        nowPlaying.shouldMonitorMusicEQ = {
            guard ReplayControl.musicAllowed else { return false }
            let replay = ReplayControl.shared
            return replay.enabled && replay.music && replay.store === ReplayStore.shared
        }
        nowPlaying.onMusicEQChange = { [weak self] in
            guard let self, engine != nil else { return }
            ReplayControl.shared.update(nowPlaying, model: separationModel, mode: mode)
        }
        nowPlaying.bundleID = source.bundleID
        nowPlaying.onEvent = { [weak self] event in self?.handle(event) }
        nowPlaying.refresh()
        perf.onObservationChanged = { [weak self] in self?.updateStatsTimerCadence() }

        // Assume native models with present system assets are usable until proven otherwise,
        // avoiding AudioUnit instantiation on every app launch.
        let unsupported = Set(UserDefaults.standard.stringArray(forKey: Self.unsupportedNativeKey) ?? [])
        availableNativeModels = Set(SeparationModel.allCases.filter {
            $0.isNative && $0.hasNativeAssets && !unsupported.contains($0.rawValue)
        })

        if let saved = UserDefaults.standard.string(forKey: "separationModel"),
           let model = SeparationModel(rawValue: saved),
           availableModels.contains(model) {
            separationModel = model
            stems = stemCatalogue
        }

        let pressure = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
        pressure.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.handleMemoryPressure() }
        }
        pressure.resume()
        memoryPressureSource = pressure
    }

    private func handleMemoryPressure() {
        #if PRISM_REPLAY
        engine?.requestReplayEviction()
        #endif
        if (!isOn && engine == nil) || usesNativeModel {
            unloadPreparedModel()
        } else if let engine, !engine.stats.playing {
            prepared?.separator.releaseCache()
        }
    }

    private func scheduleIdleModelUnload() {
        idleUnloadTask?.cancel()
        guard prepared != nil else { return }
        let delay: Duration = ReplayControl.available && ReplayControl.shared.enabled
            ? .seconds(15 * 60) : Self.idleUnloadDelay
        idleUnloadTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self else { return }
            guard (!self.isOn && self.engine == nil) || self.usesNativeModel else { return }
            self.unloadPreparedModel()
        }
    }

    private func cancelIdleModelUnload() {
        idleUnloadTask?.cancel()
        idleUnloadTask = nil
    }

    private func unloadPreparedModel() {
        cancelIdleModelUnload()
        guard prepared != nil else { return }
        prepared = nil
        Memory.clearCache()
    }

    private func handleNativePreparationFailure(_ model: SeparationModel, error: any Error) {
        if (error as? NativeSeparatorFailure)?.isUnsupported == true {
            availableNativeModels.remove(model)
            var unsupported = Set(UserDefaults.standard.stringArray(forKey: Self.unsupportedNativeKey) ?? [])
            unsupported.insert(model.rawValue)
            UserDefaults.standard.set(Array(unsupported), forKey: Self.unsupportedNativeKey)
            guard separationModel == model else { return }
            let wasOn = isOn
            turnOff()
            separationModel = .roformer
            stems = stemCatalogue
            UserDefaults.standard.set(separationModel.rawValue, forKey: "separationModel")
            if wasOn { status = .failed(error.localizedDescription) }
        } else {
            // Preserve transient errors as retryable without permanently hiding the model.
            stopStatsTimer()
            status = .failed(error.localizedDescription)
        }
    }

    #if PRISM_SERVICE_REPLAY
    private var switchTask: Task<Void, Never>?

    private func prepareSwitch(_ model: SeparationModel, from old: LiveEngine) {
        let plan = model == .instHQ3 ? SeparationModel.hq3Plan : mode.plan
        switchTask = Task { [weak self] in
            do {
                let loaded = try await Self.prepareStreamingModel(model, plan: plan)
                guard !Task.isCancelled, let self, engine === old else { return }
                let next = old.replacement(backend: .streaming(loaded,
                    model == .instHQ3 ? SeparationModel.hq3Plan : mode.plan, model: model))
                next.silenceOutput = debugSilent
                next.onFailure = { [weak self, weak next] message in
                    Task { @MainActor [weak self, weak next] in
                        guard let self, let next, self.engine === next else { return }
                        self.handleEngineFailure(message)
                    }
                }
                next.setHold(nowPlaying.supportsTransport && !nowPlaying.isPlaying && nowPlaying.track != nil)
                let preset = activePreset
                guard old.switchReplay(to: next, publish: {
                    ReplayControl.shared.update(nowPlaying, model: model, mode: mode)
                }) else { return }
                perf.end()
                engine = next
                prepared = (model, loaded)
                separationModel = model
                UserDefaults.standard.set(model.rawValue, forKey: "separationModel")
                stems = stemCatalogue
                bypass = false
                if let preset, presets.contains(preset) { apply(preset) }
                MeterHub.shared.engine = next
                applyGains()
                perf.begin(mode: mode, engine: next, source: source.name)
            } catch {
                guard !Task.isCancelled, self?.engine === old else { return }
                prismLog.error("Model switch preparation failed: \(error.localizedDescription)")
            }
        }
    }
    #endif

    func selectModel(_ model: SeparationModel) {
        #if PRISM_SERVICE_REPLAY
        switchTask?.cancel()
        switchTask = nil
        #endif
        guard model != separationModel, availableModels.contains(model) else { return }
        let resume = isOn && !isFailed && (!installing || startPlaybackAfterDownload)
        #if PRISM_SERVICE_REPLAY
        if resume, !model.isNative, !usesNativeModel, let engine,
           ReplayControl.shared.status == "Cached",
           (model == .instHQ3 ? ModelLocation.hasHQ3Weights : ModelLocation.isInstalled) {
            prepareSwitch(model, from: engine)
            return
        }
        #endif
        let preset = activePreset
        if isOn { turnOff() }
        separationModel = model
        if !model.isNative, prepared?.model != model {
            prepared = nil
            Memory.clearCache()
        } else if model.isNative, prepared != nil {
            scheduleIdleModelUnload()
        }
        UserDefaults.standard.set(model.rawValue, forKey: "separationModel")
        stems = stemCatalogue
        bypass = false
        if let preset, presets.contains(preset) { apply(preset) }
        if resume {
            turnOn()
        } else if model == .instHQ3 && !ModelLocation.hasHQ3Weights {
            download(startPlayback: false)
        }
    }

    // MARK: Presets

    var activePreset: Preset? {
        if bypass { return .original }
        // Every stem at unity is the song: the Original tile lights up by itself.
        return presets.first { stems == configured($0) }
    }

    func apply(_ preset: Preset) {
        guard presets.contains(preset) else { return }
        withAnimation(.snappy(duration: 0.25)) {
            if preset == .original {
                stems = stemCatalogue
                bypass = true
                return
            }
            bypass = false
            stems = configured(preset)
        }
    }

    private func configured(_ preset: Preset) -> [Stem] {
        stemCatalogue.map { stem in
            var stem = stem
            switch preset {
            case .original: break
            case .instrumental: stem.muted = stem.id == "vocals"
            case .karaoke: if stem.id == "vocals" { stem.level = 0.4 }   // a faint guide vocal (−16 dB)
            case .acappella: stem.muted = stem.id != "vocals"
            case .rhythm: stem.muted = !["drums", "bass"].contains(stem.id)
            }
            return stem
        }
    }

    func toggleMute(_ id: String) {
        guard let i = stems.firstIndex(where: { $0.id == id }) else { return }
        bypass = false
        stems[i].muted.toggle()
    }

    func toggleSolo(_ id: String) {
        guard let i = stems.firstIndex(where: { $0.id == id }) else { return }
        bypass = false
        stems[i].soloed.toggle()
    }

    /// Gains in the engine's slot order.
    private func applyGains() {
        guard let engine else { return }
        let soloing = stems.contains(where: \.soloed)
        for (slot, name) in engine.stemNames.enumerated() {
            guard let stem = stems.first(where: { $0.id == name }) else { continue }
            let audible = !bypass && (soloing ? stem.soloed : !stem.muted)
            engine.setTargetGain(audible ? Float(stem.level * stem.level) : 0, forSlot: slot)
        }
        engine.setTargetGain(bypass ? 1 : 0, forSlot: engine.stemNames.count)
    }

    #if PROMO
    /// A take shows the app live on a given track without running the engine.
    func promoGoLive(title: String, artist: String, album: String, artwork: URL, latency: Double) {
        nowPlaying.promoShow(title: title, artist: artist, album: album, artwork: artwork)
        status = .live
        stats = LiveEngine.Stats(latency: latency, chunkMilliseconds: 600, load: 0.2, underruns: 0, receivingAudio: true,
                                 playing: true, plan: mode.plan)
    }
    #endif

    /// The gain a stem is heard at (for the UI).
    func isAudible(_ stem: Stem) -> Bool {
        let soloing = stems.contains(where: \.soloed)
        return (soloing ? stem.soloed : !stem.muted) && stem.level > 0
    }

    // MARK: Sources

    var musicTransitionWarning: String? {
        guard ReplayControl.musicAllowed, nowPlaying.bundleID == NowPlaying.music,
              !usesNativeModel else { return nil }
        let replay = ReplayControl.shared
        guard replay.enabled, replay.music, replay.store === ReplayStore.shared else { return nil }
        return nowPlaying.musicTransition.title
    }

    func panelDidAppear() {
        nowPlaying.refreshMusicTransition()
        visiblePanels += 1
        refreshSources()
    }

    func panelDidDisappear() {
        visiblePanels = max(0, visiblePanels - 1)
    }

    func refreshSources() {
        var list = AudioSource.available()
        if !list.contains(source), source != .system { list.insert(source, at: 0) }
        sources = list
    }

    /// Debug: listen to one process, with the speakers silent.
    func debugTap(pid: pid_t) {
        source = AudioSource(id: "pid-\(pid)", name: "Test player", target: .pids([pid]), bundleID: nil)
        nowPlaying.bundleID = source.bundleID
        debugSilent = true
    }

    private var debugSilent = false

    func select(_ newSource: AudioSource) {
        guard newSource != source else { return }
        source = newSource
        UserDefaults.standard.set(newSource.id, forKey: "source")
        nowPlaying.bundleID = newSource.bundleID
        nowPlaying.refresh()
        if isOn { rebuild() }
    }

    // MARK: On / off

    func setOn(_ on: Bool) {
        if on { turnOn() } else { turnOff() }
    }

    func turnOn() {
        if isFailed { turnOff() }   // a retry starts from a clean slate
        guard status == .off else { return }
        if !usesNativeModel { cancelIdleModelUnload() }
        UserDefaults.standard.set(true, forKey: "on")
        if usesNativeModel || separator != nil {
            // The MLX model stays loaded while Prism is off, so turning back on is instant.
            status = .loading
            startListening()
            rebuild()
        } else if separationModel == .instHQ3 ? ModelLocation.hasHQ3Weights : ModelLocation.isInstalled {
            load()
        } else {
            download()
        }
    }

    var modelDownloadBytes: Int64 {
        separationModel == .instHQ3 ? ModelLocation.hq3Bytes : ModelLocation.downloadBytes
    }

    private var downloadTask: Task<Void, Never>?
    private var startPlaybackAfterDownload = true

    func retryDownload() {
        let startPlayback = startPlaybackAfterDownload
        turnOff()
        if startPlayback {
            turnOn()
        } else {
            download(startPlayback: false)
        }
    }
    /// True from a first-run download until Prism is up, so the panel shows its setup page throughout.
    private(set) var settingUp = false
    var showsSetup: Bool {
        guard settingUp else { return false }
        switch status {
        case .installing, .loading, .failed: return true
        default: return false
        }
    }
    private var installing: Bool { if case .installing = status { true } else { false } }
    private var lastSample: (time: Date, bytes: Int64)?
    private var bytesPerSecond: Double?
    private var downloadStart = Date()
    /// Counts download attempts, so one that was cancelled can't act on the next one's behalf.
    private var downloadGeneration = 0

    /// Fetch the selected model, and resume playback if Prism was enabled.
    private func download(startPlayback: Bool = true) {
        let model = separationModel
        startPlaybackAfterDownload = startPlayback
        settingUp = true
        status = .installing(Install(total: modelDownloadBytes))
        lastSample = nil
        bytesPerSecond = nil
        downloadStart = Date()
        downloadGeneration += 1
        let generation = downloadGeneration
        downloadTask = Task {
            do {
                let report: @Sendable (ModelLocation.Step) -> Void = { step in
                    Task { @MainActor in
                        guard generation == self.downloadGeneration else { return }
                        self.record(step)
                    }
                }
                if model == .instHQ3 {
                    try await ModelLocation.installHQ3(report: report)
                } else {
                    try await ModelLocation.install(report: report)
                }
                guard generation == downloadGeneration, installing, !Task.isCancelled else { return }
                downloadTask = nil
                if startPlayback {
                    load()
                } else {
                    settingUp = false
                    status = .off
                }
            } catch {
                guard generation == downloadGeneration, installing, !Task.isCancelled else { return }   // cancelled or retried
                status = .failed(error.localizedDescription)
            }
        }
    }

    private func record(_ step: ModelLocation.Step) {
        guard case .installing(var install) = status else { return }
        switch step {
        case .checking: install.step = .checking; install.received = install.total; install.secondsLeft = nil
        case .preparing: install.step = .preparing; install.received = install.total; install.secondsLeft = nil
        case .downloading(let received, let total):
            if install.step != .downloading {
                // Either a late update from the download that just finished, or the next copy starting over.
                guard received < install.received else { return }
                install.step = .downloading
            }
            if received < install.received {
                // Starting over (a retry or the next copy): the old speed no longer applies.
                install.secondsLeft = nil
                lastSample = nil
                bytesPerSecond = nil
                downloadStart = Date()
            }
            let now = Date()
            if let last = lastSample {
                let dt = now.timeIntervalSince(last.time)
                guard dt >= 0.25 || received >= total else { return }   // a few updates a second is plenty
                // A slow average keeps the estimate from jumping with every burst of the connection.
                let instant = Double(received - last.bytes) / dt
                bytesPerSecond = bytesPerSecond.map { $0 * 0.94 + instant * 0.06 } ?? instant   // about a 4 s average
            }
            lastSample = (now, received)
            install.received = received
            install.total = total
            if let rate = bytesPerSecond, rate > 0, now.timeIntervalSince(downloadStart) > 2 {
                install.secondsLeft = Double(max(0, total - received)) / rate
            }
        }
        status = .installing(install)
    }

    private func load() {
        status = .loading
        let plan = streamingPlan
        let model = separationModel
        preparationTask?.cancel()
        preparationTask = Task {
            do {
                let modelSeparator = try await Self.prepareStreamingModel(model, plan: plan)
                guard !Task.isCancelled else { return }
                prepared = (model, modelSeparator)
                startListening()
                rebuild()
            } catch ModelLocation.InstallError.corruptHQ3 {
                guard !Task.isCancelled else { return }
                download()
            } catch {
                guard !Task.isCancelled else { return }
                // A damaged copy would fail the same way every time; remove it so a retry downloads it again.
                let damaged = model == .roformer && ModelLocation.isDamaged
                if damaged { try? FileManager.default.removeItem(at: ModelLocation.sw) }
                settingUp = false
                status = .failed(damaged ? "Prism's model file was damaged, so it has been removed. Turn Prism on to download it again."
                                         : error.localizedDescription)
            }
        }
    }

    @concurrent
    private static func prepareStreamingModel(_ model: SeparationModel, plan: StreamingPlan) async throws -> any StreamingChunkModel {
        try Task.checkCancellation()
        let separator: any StreamingChunkModel
        if model == .instHQ3 {
            try ModelLocation.validateHQ3(at: ModelLocation.hq3)
            try Task.checkCancellation()
            // ConvTDFNet predicts the complex spectrum directly (not a mask), so float16
            // adds an audible signal-independent quantization floor (~-55 dBFS) on quiet audio.
            separator = try InstHQ3ChunkSeparator(weights: ModelLocation.hq3, precision: .float32)
        } else {
            separator = try ChunkSeparator(weights: ModelLocation.sw, precision: .bfloat16)
        }
        // Scale buffer cache limit to the model so small models don't pin excess unified memory.
        Memory.cacheLimit = model == .instHQ3 ? 1_000_000_000 : 1_400_000_000
        let silence = [Float](repeating: 1e-4, count: plan.context)
        let emitEnd = plan.context - plan.lookahead
        let wanted = (emitEnd - plan.step - plan.crossfade) ..< emitEnd
        silence.withUnsafeBufferPointer { s in
            _ = separator.separate(left: s.baseAddress!, right: s.baseAddress!, count: plan.context, output: wanted)
        }
        #if PRISM_REPLAY
        return ReplayResidentModel(separator, model: model)
        #else
        return separator
        #endif
    }

    func turnOff() {
        #if PRISM_SERVICE_REPLAY
        switchTask?.cancel()
        switchTask = nil
        #endif
        rebuildTask?.cancel()
        rebuildTask = nil
        preparationTask?.cancel()
        preparationTask = nil
        downloadTask?.cancel()
        downloadTask = nil
        settingUp = false
        if engine != nil { perf.event("off") }
        perf.end()
        engine?.stop()
        engine = nil
        MeterHub.shared.engine = nil
        listeners = []
        rateListener = nil
        stopStatsTimer()
        stats = nil
        tappedProcesses = []
        noAudioInput = false
        silentSince = nil
        status = .off
        UserDefaults.standard.set(false, forKey: "on")
        // Keep the model briefly for a quick restart, give its GPU buffers back immediately,
        // and unload its weights after prolonged idle.
        prepared?.separator.releaseCache()
        scheduleIdleModelUnload()
    }

    /// Rebuilds the tap when the output device or the source's processes change.
    private func startListening() {
        let system = AudioObjectID(kAudioObjectSystemObject)
        listeners = [
            AudioObjects.listen(system, kAudioHardwarePropertyDefaultOutputDevice) { [weak self] in
                MainActor.assumeIsolated { self?.scheduleRebuild() }
            },
            AudioObjects.listen(system, kAudioHardwarePropertyProcessObjectList) { [weak self] in
                MainActor.assumeIsolated { self?.processesChanged() }
            },
        ]
    }

    private func setStatsTimer(interval: TimeInterval, tolerance: TimeInterval) {
        guard engine != nil else { return }
        guard statsTimer == nil || statsTimerInterval != interval else { return }
        statsTimer?.invalidate()
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateStats() }
        }
        timer.tolerance = tolerance
        // Keep sampling while AppKit tracks a fader drag or an open menu.
        RunLoop.main.add(timer, forMode: .common)
        statsTimer = timer
        statsTimerInterval = interval
    }

    private func stopStatsTimer() {
        statsTimer?.invalidate()
        statsTimer = nil
        statsTimerInterval = 0
        idleStatsSince = nil
    }

    private func updateStatsTimerCadence() {
        guard isOn, engine != nil else { return }
        if perf.isObserved {
            idleStatsSince = nil
            setStatsTimer(interval: 0.5, tolerance: 0.15)
        }
    }

    private func processesChanged() {
        if visiblePanels > 0 { refreshSources() }
        guard isOn, source.target != .system else { return }
        // Debounce first so bursts of HAL process notifications don't repeatedly enumerate processes on MainActor.
        scheduleRebuild()
    }

    /// Coalesces bursts of route, sample-rate and process notifications (e.g. AirPods connecting).
    private func scheduleRebuild() {
        guard isOn, !isFailed else { return }
        rebuildTask?.cancel()
        rebuildTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled, let self, isOn, !isFailed else { return }
            rebuildTask = nil
            if let engine {
                let device = AudioObjects.defaultOutputDevice
                if device == engine.outputDeviceID,
                   AudioObjects.sampleRate(device) == outputNominalRate,
                   Set(ProcessTap.processes(for: source.target)) == Set(tappedProcesses) {
                    return
                }
            } else if source.target != .system {
                let current = ProcessTap.processes(for: source.target)
                if preparationTask != nil {
                    // Keep in-flight native preparation running if target processes didn't change;
                    // otherwise fall through to rebuild() to cancel stale prep or switch to waiting.
                    if Set(current) == Set(tappedProcesses) { return }
                } else if current.isEmpty {
                    return
                }
            }
            rebuild()
        }
    }

    private func rebuild() {
        rebuildTask?.cancel()
        rebuildTask = nil
        guard isOn, !isFailed, usesNativeModel ? availableNativeModels.contains(separationModel) : separator != nil else { return }
        preparationTask?.cancel()
        preparationTask = nil
        stopStatsTimer()
        perf.end()
        engine?.stop()
        engine = nil
        MeterHub.shared.engine = nil
        rateListener = nil
        noAudioInput = false
        silentSince = nil
        let processes = ProcessTap.processes(for: source.target)
        tappedProcesses = processes
        if source.target != .system && processes.isEmpty {
            status = .waiting("Play something in \(source.name)")
            return
        }
        if usesNativeModel {
            let targetModel = separationModel
            status = .loading
            preparationTask = Task {
                do {
                    let prepared = try await targetModel.prepareNativeSeparator()
                    guard !Task.isCancelled, let prepared else { return }
                    startEngine(backend: .native(prepared), processes: processes)
                } catch {
                    guard !Task.isCancelled else { return }
                    handleNativePreparationFailure(targetModel, error: error)
                }
            }
        } else if let separator {
            startEngine(backend: .streaming(separator, streamingPlan, model: separationModel), processes: processes)
        }
    }

    private func startEngine(backend: LiveEngine.Backend, processes: [AudioObjectID]) {
        do {
            let tap = try ProcessTap(target: source.target, processes: processes)
            let engine = LiveEngine(tap: tap, backend: backend, replaySource: source.bundleID, profiles: .shared)
            self.engine = engine
            if ReplayControl.available { ReplayControl.shared.update(nowPlaying, model: separationModel, mode: mode) }
            engine.silenceOutput = debugSilent
            engine.onFailure = { [weak self, weak engine] message in
                Task { @MainActor [weak self, weak engine] in
                    guard let self, let engine, self.engine === engine else { return }
                    self.handleEngineFailure(message)
                }
            }
            MeterHub.shared.engine = engine
            applyGains()
            if nowPlaying.supportsTransport { engine.setHold(!nowPlaying.isPlaying && nowPlaying.track != nil) }
            outputNominalRate = AudioObjects.sampleRate(engine.outputDeviceID)
            try engine.start()
            rateListener = AudioObjects.listen(engine.outputDeviceID, kAudioDevicePropertyNominalSampleRate) { [weak self] in
                MainActor.assumeIsolated { self?.scheduleRebuild() }
            }
            status = .live
            perf.begin(mode: mode, engine: engine, source: source.name)
            perf.event("start", "\(source.name) → \(engine.outputDeviceName) at \(Int(engine.sampleRate)) Hz")
            idleStatsSince = nil
            setStatsTimer(interval: 0.5, tolerance: 0.15)
        } catch {
            stopStatsTimer()
            engine = nil
            MeterHub.shared.engine = nil
            settingUp = false
            status = (error as? ProcessTap.CaptureError) == .permissionDenied
                ? .capturePermissionDenied : .failed(error.localizedDescription)
        }
    }

    private func handleEngineFailure(_ message: String) {
        stopStatsTimer()
        engine?.stop()
        engine = nil
        MeterHub.shared.engine = nil
        perf.end()
        status = .failed(message)
    }

    private func handle(_ event: NowPlaying.Event) {
        guard let engine else { return }
        prismLog.notice("event \(String(describing: event), privacy: .public)")
        // Performance reports can be shared. Keep listening history out of them.
        perf.event(String(describing: event))
        if ReplayControl.available { ReplayControl.shared.update(nowPlaying, model: separationModel, mode: mode) }
        switch event {
        case .ended: engine.setHold(false)
        case .paused: engine.setHold(true)
        case .resumed:
            engine.setHold(false)
            idleStatsSince = nil
            setStatsTimer(interval: 0.5, tolerance: 0.15)
        case .jumped:
            engine.flush()
            idleStatsSince = nil
            setStatsTimer(interval: 0.5, tolerance: 0.15)
        }
    }

    private func updateStats() {
        guard let engine else {
            stopStatsTimer()
            return
        }
        if let message = engine.failureMessage {
            handleEngineFailure(message)
            return
        }
        if ReplayControl.available { ReplayControl.shared.update(nowPlaying, model: separationModel, mode: mode) }
        engine.retireOutgoing()
        let latest = engine.stats
        perf.tick(engine: engine, stats: latest, mode: mode)
        if stats?.latency.rounded(toPlaces: 1) != latest.latency.rounded(toPlaces: 1) || stats?.playing != latest.playing
            || stats?.receivingAudio != latest.receivingAudio || stats?.chunkMilliseconds != latest.chunkMilliseconds
            || stats?.underruns != latest.underruns {
            if stats?.playing != latest.playing || stats?.receivingAudio != latest.receivingAudio || stats?.underruns != latest.underruns {
                prismLog.notice("output \(latest.playing ? "playing" : "stopped", privacy: .public), input \(latest.receivingAudio ? "sound" : "silent", privacy: .public), latency \(latest.latency), chunk \(latest.chunkMilliseconds) ms, load \(latest.load), underruns \(latest.underruns)")
            }
            stats = latest
        }
        // Slow stats polling while held, paused, or silent with the Performance window closed,
        // and restore 0.5 s cadence immediately when audio or observation resumes.
        let active = (!latest.held && (latest.playing || latest.receivingAudio)) || perf.isObserved
        if active {
            idleStatsSince = nil
            setStatsTimer(interval: 0.5, tolerance: 0.15)
        } else {
            let now = Date()
            let idleStart = idleStatsSince ?? now
            idleStatsSince = idleStart
            if now.timeIntervalSince(idleStart) >= 3 {
                setStatsTimer(interval: 2.0, tolerance: 0.5)
            }
        }
        // Core Audio can deliver silence even when permission is denied. Only show
        // recovery guidance when there's reason to expect audio from the source.
        if !latest.receivingAudio, sourceHasActiveOutput {
            let now = ContinuousClock.now
            let start = silentSince ?? now
            silentSince = start
            if !noAudioInput, now - start >= .seconds(4) { noAudioInput = true }
        } else {
            silentSince = nil
            if noAudioInput { noAudioInput = false }
        }
    }

    private var sourceHasActiveOutput: Bool {
        if nowPlaying.supportsTransport, !nowPlaying.automationDenied,
           nowPlaying.isPlaying || nowPlaying.track != nil {
            return nowPlaying.isPlaying
        }
        if source.target == .system {
            return AudioObjects.processes.contains {
                AudioObjects.isRunningOutput($0) && AudioObjects.pid(ofProcess: $0) != getpid()
            }
        }
        return tappedProcesses.contains(where: AudioObjects.isRunningOutput)
    }

    // MARK: Launch at login

    var launchesAtLogin: Bool {
        get { SMAppService.mainApp.status == .enabled }
        set {
            try? newValue ? SMAppService.mainApp.register() : SMAppService.mainApp.unregister()
        }
    }
}

extension Double {
    func rounded(toPlaces places: Int) -> Double {
        let scale = Foundation.pow(10, Double(places))
        return (self * scale).rounded() / scale
    }
}

extension Color {
    init(hex: UInt32) {
        self.init(red: Double((hex >> 16) & 0xFF) / 255, green: Double((hex >> 8) & 0xFF) / 255, blue: Double(hex & 0xFF) / 255)
    }
}

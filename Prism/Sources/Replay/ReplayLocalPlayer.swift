#if PRISM_REPLAY
import AVFoundation
import AppKit
import CryptoKit
import StemSeparation
import SwiftUI

/// Only the caller-selected file supplies Original. Never reconstruct it from stems.
actor LocalTrack {
    nonisolated let url: URL
    nonisolated let entry: ReplayEntry
    nonisolated let labels: [String]
    private let reader: ReplayReader
    private let dry: [[Float]]

    init(url: URL, entry: ReplayEntry, store: ReplayStore) throws {
        let audio = try AudioDecoding.read(url)
        guard entry.source == "local", audio.left.count == entry.frames, audio.right.count == entry.frames,
              try ModelLocation.sha256(of: url) == entry.trackID else { throw ReplayError.invalid }
        let names = entry.model == SeparationModel.instHQ3.rawValue ? ["vocals", "backing"] : BSRoformerConfig.sw.instruments
        labels = names.map { $0.capitalized } + ["Original"]
        self.url = url
        self.entry = entry
        dry = [audio.left, audio.right]
        let vault = try store.queue.sync { try store.open().0 }
        reader = try ReplayReader(entry: entry, vault: vault, channels: 2 * names.count)
    }

    func read(_ frame: Int) throws -> [[Float]] {
        guard frame >= 0, frame < entry.frames else { throw ReplayError.invalid }
        let end = min(entry.frames, frame + ReplayIndex.chunk)
        return try reader.render(dry.map { Array($0[frame..<end]) }, frame: frame, gain: 1)
    }
}

@Observable final class ReplayLocalPlayer {
    static let shared = ReplayLocalPlayer()
    var model = SeparationModel.roformer
    var progress: Double? {
        didSet { ReplayScheduler.setImporting(progress != nil) }
    }
    var notice = ""
    var track: LocalTrack?
    var gains: [Double] = []
    var position = 0
    var playing = false
    private var job: Task<Void, Never>?
    private var token = UUID()
    private var validatingOutput = false
    private var engine: AVAudioEngine?
    private var nodes: [AVAudioPlayerNode] = []
    private var next = 0
    private var reading = false

    func choose(_ control: ReplayControl) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.audio]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        prepare(url, control: control)
    }

    // Keep the file selection in memory only. Changing the picker alone should
    // never start inference for a file the listener may be about to replace.
    func prepare(_ url: URL, control: ReplayControl) {
        reset()
        let id = token, selected = model, store = control.store, limit = control.limit
        let minutes = control.maxMinutes
        progress = 0
        job = Task.detached(priority: .utility) {
            do {
                let file = try AVAudioFile(forReading: url)
                guard file.length > 0, minutes == 0 || Double(file.length) / file.fileFormat.sampleRate <= Double(minutes) * 60
                else { throw ReplayError.capacity }
                let before = try store.queue.sync { try Set(store.open().1.entries.map(\.id)) }
                let entry = try ReplayLocal.prepare(url: url, model: selected, store: store, limit: limit, progress: { fraction in
                    Task { @MainActor in
                        let player = ReplayLocalPlayer.shared
                        if player.token == id, player.progress != nil { player.progress = fraction }
                    }
                })
                try Task.checkCancellation()
                let prepared = try LocalTrack(url: url, entry: entry, store: store)
                await MainActor.run {
                    guard self.token == id else { return }
                    self.track = prepared
                    self.gains = prepared.labels.map { $0 == "Original" ? 0 : 1 }
                    self.progress = nil
                    let hit = before.contains(entry.id)
                    self.notice = hit ? "Loaded cached stems" : "Ready to play"
                    control.localResult(entry, hit: hit)
                }
            } catch {
                await MainActor.run {
                    guard self.token == id else { return }
                    self.progress = nil
                    switch error {
                    case ReplayVaultError.keychain: self.notice = "Device Keychain unavailable. Use the temporary cache for this session."
                    case ReplayError.capacity: self.notice = "Check the duration and storage limits."
                    default: self.notice = "Could not prepare audio. Check the file, installed model and available storage."
                    }
                }
            }
        }
    }

    func reset() {
        stop()
        job?.cancel()
        job = nil
        progress = nil
        track = nil
        notice = ""
    }

    func stop() {
        token = UUID()
        for node in nodes { node.stop() }
        engine?.stop()
        engine = nil
        nodes = []
        playing = false
        reading = false
        position = 0
    }

    func gain(_ value: Double, at index: Int) {
        guard gains.indices.contains(index) else { return }
        gains[index] = value
        if nodes.indices.contains(index) { nodes[index].volume = Float(value * value) }
    }

    func play(from frame: Int = 0) {
        guard let track else { return }
        stop()
        notice = ""
        let graph = AVAudioEngine()
        engine = graph
        let format = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 2)!
        for level in gains {
            let node = AVAudioPlayerNode()
            graph.attach(node)
            graph.connect(node, to: graph.mainMixerNode, format: format)
            nodes.append(node)
            node.volume = Float(level * level)
        }
        do {
            if validatingOutput {
                graph.mainMixerNode.outputVolume = 0
                guard graph.mainMixerNode.outputVolume == 0 else { throw ReplayError.invalid }
            }
            try graph.start()
            position = min(frame, track.entry.frames - 1)
            next = position
            playing = true
            refill()
        } catch { stop(); notice = "Could not start audio output." }
    }

    // Keep at most three half-second blocks queued. Decrypt away from the main and audio threads.
    private func refill() {
        guard let track, !reading, playing else { return }
        let id = token
        reading = true
        Task { [self] in
            do {
                while next < track.entry.frames && next - position < 3 * ReplayIndex.chunk {
                    let start = next
                    let block = try await track.read(start)
                    guard token == id else { return }
                    let count = block[0].count
                    let end = start + count
                    for (i, node) in nodes.enumerated() {
                        let format = node.outputFormat(forBus: 0)
                        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)),
                              let data = buffer.floatChannelData else { throw ReplayError.invalid }
                        buffer.frameLength = AVAudioFrameCount(count)
                        for side in 0..<2 {
                            block[2*i+side].withUnsafeBufferPointer { data[side].update(from: $0.baseAddress!, count: count) }
                        }
                        if i == 0 {
                            node.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
                                Task { @MainActor in
                                    guard let self, self.token == id else { return }
                                    self.position = end
                                    if end == track.entry.frames { self.stop() } else { self.refill() }
                                }
                            }
                        } else { node.scheduleBuffer(buffer, completionCallbackType: .dataConsumed) { _ in } }
                    }
                    next = end
                }
                reading = false
                if nodes.first?.isPlaying == false {
                    let when = AVAudioTime(hostTime: mach_absolute_time() + AVAudioTime.hostTime(forSeconds: 0.03))
                    for node in nodes { node.play(at: when) }
                }
            } catch {
                guard token == id else { return }
                stop()
                notice = "Cached audio is unavailable. Prepare this file again."
            }
        }
    }
}
#endif

#if PRISM_REPLAY
struct ReplayLocalSection: View {
    @Bindable var control: ReplayControl
    @Bindable private var player = ReplayLocalPlayer.shared

    @State private var seek: Double?

    var body: some View {
        Section("Local audio") {
            Picker("Model", selection: $player.model) {
                Text("BS-RoFormer SW · Studio").tag(SeparationModel.roformer)
                Text("Inst HQ3").tag(SeparationModel.instHQ3)
            }.disabled(player.progress != nil || player.playing)
            HStack {
                Button("Choose Audio File…") { player.choose(control) }
                    .disabled(player.progress != nil)
                if let progress = player.progress {
                    ProgressView(value: progress)
                    Button("Cancel") { player.reset() }
                }
            }
            if control.store === ReplayStore.shared {
                Button("Use Temporary Cache for This Session") { control.useTemporaryCache() }
                    .disabled(player.progress != nil || !control.entries.isEmpty)
            } else {
                Text("Temporary cache · The key expires when Prism quits.").font(.caption)
            }
            if !player.notice.isEmpty { Text(player.notice).font(.callout) }
            if let track = player.track {
                HStack {
                    Text(track.entry.title).lineLimit(1)
                    Spacer()
                    if !player.playing && track.entry.model != player.model.rawValue {
                        Button("Load with \(player.model.shortTitle)") {
                            player.prepare(track.url, control: control)
                        }
                    } else {
                        Button(player.playing ? "Stop" : "Play") {
                            if player.playing { player.stop() } else { player.play() }
                        }
                    }
                }
                if player.playing {
                    Slider(value: Binding(get: { seek ?? Double(player.position) }, set: { seek = $0 }),
                           in: 0...Double(track.entry.frames), onEditingChanged: { editing in
                        if !editing, let frame = seek {
                            seek = nil
                            if player.playing { player.play(from: Int(frame)) }
                        }
                    }).accessibilityLabel("Playback position").onDisappear { seek = nil }
                }
                if track.entry.model == player.model.rawValue {
                    ForEach(track.labels.indices, id: \.self) { i in
                        Slider(value: Binding(get: { player.gains.indices.contains(i) ? player.gains[i] : 0 }, set: { player.gain($0, at: i) }), in: 0...1) {
                            Text(track.labels[i])
                        }
                    }
                }
            }
            Text("Select a DRM-free recording you have permission to process. Choose the same file again to reuse its stems. Cancelling can retain encrypted progress for one file. Clear local audio to delete it.").font(.caption)
        }.disabled(!control.enabled)
    }
}
#endif

#if PRISM_REPLAY && PRISM_LOCAL_ENCLAVE
extension ReplayLocalPlayer {
    /// CLI-only. Keep the app mixer muted on every graph, including seeks.
    func validateOutput(_ prepared: LocalTrack) async throws {
        let frames = prepared.entry.frames
        guard frames >= 3 * ReplayIndex.rate else { throw ReplayError.incomplete }
        validatingOutput = true
        defer { reset(); validatingOutput = false }
        track = prepared
        gains = prepared.labels.map { $0 == "Original" ? 0 : 1 }

        func verifyProgress(from start: Int) async throws {
            let began = ContinuousClock.now
            play(from: start)
            while playing && position == start && ContinuousClock.now - began < .seconds(4) {
                try await Task.sleep(for: .milliseconds(10))
            }
            guard playing, position > start, let engine, engine.isRunning,
                  engine.mainMixerNode.outputVolume == 0, nodes.count == prepared.labels.count,
                  nodes.allSatisfy({ $0.isPlaying }) else { throw ReplayError.invalid }
            let clocks = nodes.compactMap { node in
                node.lastRenderTime.flatMap { node.playerTime(forNodeTime: $0) }?.sampleTime
            }
            guard clocks.count == nodes.count, let low = clocks.min(), let high = clocks.max(),
                  low > 0, high - low < 1024 else { throw ReplayError.invalid }
            print("Muted output", engine.outputNode.outputFormat(forBus: 0).sampleRate,
                  "Hz, start", start, "first played block", ContinuousClock.now - began,
                  "node clock spread", high - low)
        }

        try await verifyProgress(from: 0)
        gain(0.5, at: 0)
        gain(1, at: gains.count - 1)
        guard nodes.first?.volume == 0.25, nodes.last?.volume == 1 else { throw ReplayError.invalid }
        try await verifyProgress(from: frames / 3)
        stop()
        try await Task.sleep(for: .milliseconds(100))
        guard !playing, engine == nil, nodes.isEmpty, position == 0 else { throw ReplayError.invalid }
        let tail = frames - ReplayIndex.rate - 123
        try await verifyProgress(from: tail)
        let deadline = ContinuousClock.now + .seconds(3)
        while playing && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        guard !playing, notice.isEmpty, engine == nil, nodes.isEmpty else { throw ReplayError.invalid }
        print("Physical playback passed including gains, seek, stop, restart and final partial block")
    }
}
#endif

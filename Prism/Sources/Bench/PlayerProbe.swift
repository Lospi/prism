#if PRISM_PLAYER_PROBE
import Foundation
import Security
import CoreAudio
import StemSeparation

enum PlayerProbe {
    // Never use production storage or key identifiers, even on malformed invocation.
    nonisolated static let service: String = {
        let id = CommandLine.arguments.dropFirst().first.flatMap(UUID.init(uuidString:)) ?? UUID()
        return "dev.lospi.Prism.Probe." + id.uuidString
    }()

    static func run(_ args: [String]) -> Int32 {
        guard args.count > 3, UUID(uuidString: args[1]) != nil else { return 2 }
        do {
            let store = ReplayStore.shared
            if args[2] == "cleanup" {
                try store.queue.sync { try store.deleteAll() }
                let item: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: service,
                    kSecAttrAccount: "local-enclave-v1", kSecUseDataProtectionKeychain: false]
                let status = SecItemDelete(item as CFDictionary)
                return status == errSecSuccess || status == errSecItemNotFound ? 0 : 1
            }
            guard ["early", "create", "reopen", "alternate", "verify", "switchBack", "transition"].contains(args[2]) else { return 2 }
            let fullPass = args[2] == "create" || args[2] == "alternate"
            let source = args[3]
            guard [NowPlaying.music, NowPlaying.spotify].contains(source) else { return 2 }
            let player = NowPlaying()
            player.bundleID = source
            let control = ReplayControl.shared
            let starting = try store.queue.sync { try store.open().1.entries }
            print("Initial entries", starting.count, "enabled", control.enabled, control.music, control.spotify)
            let target = TapTarget.apps([source])
            let processes = ProcessTap.processes(for: target)
            guard !processes.isEmpty else { print("No Core Audio process"); return 3 }
            let adding = args[2] == "alternate"
            let useDestination = adding || args[2] == "verify"
            let model: SeparationModel = useDestination != args.contains("--reverse") ? .roformer : .instHQ3
            if args[2] == "transition" {
                guard args.contains("--audible"), starting.count == 2 else { return 12 }
                return try transition(player, source: source, processes: processes, from: model, entries: starting)
            }
            let separator: any StreamingChunkModel
            if model == .roformer {
                separator = try ChunkSeparator(weights: ModelLocation.sw, precision: .bfloat16)
            } else {
                separator = try InstHQ3ChunkSeparator(weights: ModelLocation.hq3, precision: .float32)
            }
            // Match the production model warm-up before measuring startup.
            let plan = model == .instHQ3 ? SeparationModel.hq3Plan : LatencyMode.responsive.plan
            let silence = [Float](repeating: 1e-4, count: plan.context)
            let end = plan.context - plan.lookahead
            silence.withUnsafeBufferPointer { samples in
                _ = separator.separate(left: samples.baseAddress!, right: samples.baseAddress!, count: plan.context,
                                       output: (end - plan.step - plan.crossfade)..<end)
            }
            if adding {
                guard starting.count == 1, let original = starting.first, original.model != model.rawValue else { return 7 }
                try store.queue.sync {
                    let catalog = try store.open().1
                    try catalog.pin(original.id)
                }
            }
            print("Model", model.rawValue, "pass", args[2])
            let tap = try ProcessTap(target: target, processes: processes)
            let resident = ReplayResidentModel(separator, model: model)
            let engine = LiveEngine(tap: tap, backend: .streaming(resident, model == .instHQ3 ? SeparationModel.hq3Plan : LatencyMode.responsive.plan, model: model), replaySource: source)
            engine.silenceOutput = !args.contains("--audible")
            if !engine.silenceOutput { attenuate(engine) }
            player.onEvent = { event in
                control.update(player, model: model, mode: .responsive)
                switch event {
                case .ended: engine.setHold(false)
                case .paused: engine.setHold(true)
                case .resumed: engine.setHold(false)
                case .jumped: engine.flush()
                }
            }
            try engine.start()
            print("READY", tap.sampleRate)
            let start = Date()
            var heard = false, played = false, hits = 0, last = ""
            var started = false, fellBack = false
            var playingID: String?
            var deadline = start.addingTimeInterval(35)
            var ended: Date?
            let expectedID = starting.first { $0.model == model.rawValue }?.id
            var wrongVersion = false
            let gpu = resident.cumulativeGPUSeconds
            while Date() < deadline {
                RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
                control.update(player, model: model, mode: .responsive)
                let stats = engine.stats
                heard = heard || stats.receivingAudio
                played = played || stats.playing
                if playingID == nil, player.isPlaying, control.hasTrack,
                   let track = player.track, let duration = track.duration {
                    playingID = track.id
                    if fullPass { deadline = Date().addingTimeInterval(duration + 25) }
                }
                if player.isPlaying { started = true }
                if player.isPlaying && hits > 0 && control.status == "Live" { fellBack = true }
                if control.status == "Cached" && stats.playing {
                    if let expectedID, control.currentID == expectedID { hits += 1 }
                    else { wrongVersion = true }
                }
                let state = "active=\(player.isPlaying) idLength=\(player.track?.id.count ?? 0) duration=\(player.track?.duration != nil) selected=\(control.hasTrack) status=\(control.status) input=\(stats.receivingAudio) output=\(stats.playing)"
                if state != last { print(state); last = state }
                if started && (!player.isPlaying || (playingID != nil && player.track?.id != playingID)) {
                    if ended == nil { ended = Date() }
                    // Keep the worker alive to emit lookahead before examining the catalog.
                }
                if let ended, !fullPass || Date().timeIntervalSince(ended) >= 8 { break }
            }
            engine.stop()
            engine.waitForWorker()
            let callbacks = engine.drainCallbackReport()
            print("SyncDiag transport", "late", callbacks.late, "overloads", callbacks.overloads,
                  "dropped", engine.droppedInputFrames, "unequal", tap.unequalCallbacks,
                  "discontinuities", tap.discontinuities)
            let after = try store.queue.sync { try store.open().1.entries }
            for (index, chunk) in engine.drainChunkRecords().enumerated() {
                print("SyncDiag chunk", index, "emitted", chunk.emitted, "headroom", chunk.headroom, "total", chunk.total)
            }
            print("Underruns", engine.stats.underruns)
            if !engine.silenceOutput {
                let output = tap.probeOutput
                print("SyncDiag output peak", output.peak)
                guard output.peak > 0.0001, output.peak < 1, !output.invalid else { return 11 }
            }
            print("Entries", after.count, "cached ticks", hits, "GPU seconds", resident.cumulativeGPUSeconds - gpu)
            guard !wrongVersion else { print("Probe failed cache identity"); return 10 }
            if args[2] == "early" {
                guard playingID != nil, heard, played, ended != nil, resident.cumulativeGPUSeconds > gpu,
                      starting.isEmpty, after.isEmpty else { return 16 }
                print("Verified early pause left no entry")
                return 0
            }
            guard heard, played, let entry = after.first(where: { $0.model == model.rawValue }),
                  entry.source == source, entry.trackID == playingID, entry.isComplete,
                  !fullPass || ended != nil else { return 4 }
            guard after.count == (adding || args[2] == "verify" || args[2] == "switchBack" ? 2 : 1),
                  entry.weights == (try ModelLocation.sha256(of: model == .roformer ? ModelLocation.sw : ModelLocation.hq3)),
                  entry.quality == (model == .roformer ? "Responsive" : "Inst HQ3"),
                  after.allSatisfy({ $0.trackID == entry.trackID && $0.source == source && !$0.isExpired() })
            else { return 7 }
            if adding {
                guard resident.cumulativeGPUSeconds > gpu, let old = starting.first, let kept = after.first(where: { $0.id == old.id }),
                      kept.model == old.model, kept.createdAt == old.createdAt, kept.pinned,
                      !entry.pinned, entry.id != old.id else { return 8 }
                print("Verified independent versions and pin")
                return 0
            }
            if args[2] == "create" { return starting.isEmpty ? 0 : 5 }
            if after.count == 2 {
                guard after.filter(\.pinned).count == 1, entry.pinned == (args[2] == "switchBack") else { return 9 }
            }
            guard Set(starting.map(\.id)) == Set(after.map(\.id)), hits >= 80,
                  !fellBack, resident.cumulativeGPUSeconds == gpu else { return 6 }
            return 0
        } catch { print("Probe failed", error); return 1 }
    }

    private static func attenuate(_ engine: LiveEngine) {
        for slot in engine.stemNames.indices { engine.setTargetGain(0.18, forSlot: slot) }
    }

    // Exercise a model change without pausing the desktop player. Both models
    // are already loaded. Keep one IOProc running and measure every signal gap.
    private static func transition(_ player: NowPlaying, source: String, processes: [AudioObjectID],
                                   from: SeparationModel, entries: [ReplayEntry]) throws -> Int32 {
        let control = ReplayControl.shared
        let tap = try ProcessTap(target: .apps([source]), processes: processes)
        let to: SeparationModel = from == .roformer ? .instHQ3 : .roformer
        func make(_ model: SeparationModel) throws -> LiveEngine {
            let separator: any StreamingChunkModel
            if model == .roformer {
                separator = try ChunkSeparator(weights: ModelLocation.sw, precision: .bfloat16)
            } else {
                separator = try InstHQ3ChunkSeparator(weights: ModelLocation.hq3, precision: .float32)
            }
            let plan = model == .roformer ? LatencyMode.responsive.plan : SeparationModel.hq3Plan
            let engine = LiveEngine(tap: tap, backend: .streaming(ReplayResidentModel(separator, model: model),
                                    plan, model: model), replaySource: source)
            attenuate(engine)
            return engine
        }
        let first = try make(from), second = try make(to)
        guard let original = entries.first(where: { $0.model == from.rawValue }),
              let destination = entries.first(where: { $0.model == to.rawValue }) else { return 13 }

        func select(_ model: SeparationModel) {
            player.onEvent = { _ in control.update(player, model: model, mode: .responsive) }
            control.update(player, model: model, mode: .responsive)
        }
        func verify(_ engine: LiveEngine, _ model: SeparationModel, _ entry: ReplayEntry) -> Bool {
            let began = Date()
            var hits = 0
            while Date().timeIntervalSince(began) < 14 {
                RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
                control.update(player, model: model, mode: .responsive)
                if control.status == "Cached", engine.stats.playing {
                    guard control.currentID == entry.id else { return false }
                    hits += 1
                    if hits == 40 { return true }
                }
                if hits > 0 && !player.isPlaying { break }
            }
            return false
        }

        select(from)
        try first.start()
        print("READY", tap.sampleRate)
        func runSwitch() -> UInt64? {
            var active = first
            defer {
                active.stop()
                first.waitForWorker()
                second.waitForWorker()
                player.onEvent = nil
            }
            guard verify(first, from, original) else { return nil }
            let switched = DispatchTime.now().uptimeNanoseconds
            guard first.switchReplay(to: second, publish: { select(to) }) else { return nil }
            active = second
            guard verify(second, to, destination) else { return nil }
            return switched
        }

        guard let switched = runSwitch() else { return 14 }
        guard second.handoffComplete else { return 15 }
        print("SyncDiag crossfade live handoff complete")
        let output = tap.probeOutput
        print("SyncDiag output gap ms", Double(output.largestGap) / 1e6, "peak", output.peak)
        guard output.first > 0, output.first < switched, output.last > switched + 1_000_000_000,
              output.peak > 0.0001, output.peak < 1, !output.invalid else { return 14 }
        for (engine, model) in [(first, from), (second, to)] {
            let timing = engine.drainCallbackReport()
            print("SyncDiag audible", model.rawValue, "hits", 40,
                  "underruns", engine.stats.underruns, "late", timing.late, "overloads", timing.overloads)
            guard engine.cumulativeGPUSeconds == 0, engine.stats.underruns == 0 else { return 14 }
        }
        return 0
    }
}
#endif

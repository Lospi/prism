#if PRISM_SERVICE_REPLAY
import Foundation
import StemSeparation
import Synchronization

/// Upgrade only a verified BS-RoFormer interval from its first frame to its last.
nonisolated final class ReplayServiceWork: @unchecked Sendable {
    private let queue = DispatchQueue(label: "Prism.service.upgrade", qos: .utility)
    private let cancelled = Atomic(false)
    private let buffered = Atomic(0)
    private let store: ReplayStore
    private let intent: ReplayIntent
    private let listening: @Sendable () -> Bool
    private let source: ReplayEntry
    private var checked = 0
    private var upgrade: ReplayUpgrade?
    private var owned = false
    private var finished = false

    private static func channels(_ model: String) -> Int {
        model == SeparationModel.instHQ3.rawValue ? 4 : BSRoformerConfig.sw.instruments.count * 2
    }

    init?(_ store: ReplayStore, _ intent: ReplayIntent, entries: [ReplayEntry],
          listening: @escaping @Sendable () -> Bool) {
        let ladder = ["Responsive", "Balanced", "Studio"]
        guard intent.model == SeparationModel.roformer.rawValue,
              let entry = entries.first, entry.model == intent.model,
              let old = ladder.firstIndex(of: entry.quality),
              let new = ladder.firstIndex(of: intent.quality), new > old else { return nil }
        self.store = store
        self.intent = intent
        self.listening = listening
        source = entry
    }

    private func eligible() -> Bool {
        guard !cancelled.load(ordering: .acquiring), listening(), !source.isExpired() else { return false }
        return store.queue.sync {
            (try? store.open().1.entries.contains { $0.id == source.id }) == true
        }
    }

    private func release() {
        if owned { owned = false; ReplayScheduler.release() }
    }

    func cancel() {
        cancelled.store(true, ordering: .releasing)
        queue.async { [self] in
            if !finished { upgrade?.cancel(); release() }
        }
    }

    func submit(_ dry: [[Float]], entry: ReplayEntry, frame: Int) {
        let count = dry[0].count
        guard !cancelled.load(ordering: .acquiring) else { return }
        guard buffered.add(count, ordering: .relaxed).newValue <= 10 * ReplayIndex.rate else { cancel(); return }
        queue.async { [self] in
            defer { buffered.subtract(count, ordering: .relaxed) }
            guard !finished, !cancelled.load(ordering: .acquiring) else { return }
            do {
                guard checked == frame, entry.id == source.id,
                      count <= source.frames - checked, listening(), !source.isExpired() else { throw ReplayError.invalid }
                if checked == 0 { try start() }
                upgrade?.submit(dry)
                checked += count
                if checked == source.frames {
                    finished = true
                    if let upgrade {
                        upgrade.finish { [self] saved in
                            queue.async { [self] in
                                release()
                                if saved { Task { @MainActor in ReplayControl.shared.refresh() } }
                            }
                        }
                    }
                }
            } catch {
                captureDiagnostic("service frame=\(frame) checked=\(checked) error=\(error)")
                cancel()
            }
        }
    }

    private func start() throws {
        guard eligible() else { throw ReplayError.invalid }
        var next = intent
        next.frames = source.frames
        guard try ModelLocation.sha256(of: ModelLocation.sw) == source.weights,
              ReplayScheduler.acquire(batteryAllowed: intent.batteryUpgrades) else { throw ReplayError.invalid }
        owned = true
        let entry = ReplayEntry(id: UUID(), source: source.source, trackID: source.trackID, title: source.title,
                                artist: source.artist, model: next.model, weights: source.weights, quality: next.quality,
                                frames: source.frames, createdAt: source.createdAt)
        let writer = ReplayCapture(store: store, entry: entry, replacing: source.id,
                                   limit: intent.limit,
                                   canPublish: { [weak self] in
            // Called on store.queue. eligible() would synchronously re-enter that queue.
            guard let self, !self.cancelled.load(ordering: .acquiring), self.listening(),
                  !self.source.isExpired() else { return false }
            return ReplayScheduler.canContinue(batteryAllowed: self.intent.batteryUpgrades)
        })
        upgrade = ReplayUpgrade(intent: next, writer: writer, allowed: { [weak self] in
            guard let self else { return false }
            return self.eligible() && ReplayScheduler.canContinue(batteryAllowed: self.intent.batteryUpgrades)
        })
    }

    static func previousReader(_ store: ReplayStore, _ intent: ReplayIntent, from: String) throws -> ReplayReader? {
        let (vault, entry) = try store.queue.sync {
            let (vault, catalog) = try store.open()
            return (vault, catalog.entries.first {
                $0.model == from && $0.source == intent.source && $0.trackID == intent.trackID
            })
        }
        guard let entry, !entry.isExpired() else { return nil }
        let file = from == SeparationModel.instHQ3.rawValue ? ModelLocation.hq3 : ModelLocation.sw
        guard try ModelLocation.sha256(of: file) == entry.weights else { return nil }
        return try ReplayReader(entry: entry, vault: vault, channels: channels(from))
    }

    static func crossfade(from reader: ReplayReader?, into incoming: [[Float]], dry: [[Float]]) -> [[Float]] {
        guard let reader, !reader.entry.isExpired(),
              let match = reader.locate(zip(dry[0], dry[1]).map({ ($0 + $1) * 0.5 })),
              let old = try? reader.render(dry, frame: match.frame, gain: match.gain) else { return incoming }
        let names = BSRoformerConfig.sw.instruments
        guard let vocals = names.firstIndex(of: "vocals"),
              Set([incoming.count, old.count]) == Set([6, names.count * 2 + 2]) else { return incoming }
        var result = incoming
        let length = min(1323, dry[0].count)
        #if PRISM_PLAYER_PROBE
        print("SyncDiag crossfade", reader.entry.model, "frames", length, "position", match.frame)
        #endif
        for c in 0..<2 {
            for i in 0..<length {
                let amount = Float(length - i) / Float(length)
                if incoming.count == 6 {
                    var backing: Float = 0
                    for j in names.indices where j != vocals { backing += old[j * 2 + c][i] }
                    result[c][i] += amount * (old[vocals * 2 + c][i] - result[c][i])
                    result[c + 2][i] += amount * (backing - result[c + 2][i])
                } else {
                    var backing: Float = 0
                    var sum: Float = 0
                    for j in names.indices where j != vocals {
                        backing += incoming[j * 2 + c][i]
                        sum += abs(incoming[j * 2 + c][i])
                    }
                    for j in names.indices where j != vocals {
                        let share = sum > 0 ? abs(incoming[j * 2 + c][i]) / sum : 1 / Float(names.count - 1)
                        result[j * 2 + c][i] += amount * share * (old[c + 2][i] - backing)
                    }
                    result[vocals * 2 + c][i] += amount * (old[c][i] - result[vocals * 2 + c][i])
                }
            }
        }
        return result
    }
}
#endif

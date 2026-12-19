import Foundation
import IOKit.ps
import StemSeparation
import Synchronization

/// Own a separate model on a utility queue. Playback never waits for its inference.
/// An interrupted upgrade is discarded, so the last complete recording stays usable.
nonisolated final class ReplayUpgrade: @unchecked Sendable {
    private let queue = DispatchQueue(label: "Prism.replay.upgrade", qos: .utility)
    private let cancelled = Atomic(false)
    private let buffered = Atomic(0)
    private let writer: ReplayCapture
    private let intent: ReplayIntent
    private let allowed: @Sendable () -> Bool
    private var model: (any StreamingChunkModel)?
    private var streaming: StreamingSeparator?
    private var received = 0
    private var emitted = 0

    static func permitted(_ intent: ReplayIntent) -> Bool {
        let process = ProcessInfo.processInfo
        guard !process.isLowPowerModeEnabled,
              process.thermalState == .nominal || process.thermalState == .fair else { return false }
        if intent.batteryUpgrades { return true }
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let type = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() else { return false }
        return type as String == "AC Power"
    }

    init(intent: ReplayIntent, writer: ReplayCapture,
         allowed: @escaping @Sendable () -> Bool = { true }) {
        self.allowed = allowed
        self.writer = writer
        self.intent = intent
    }

    func cancel() {
        cancelled.store(true, ordering: .releasing)
        writer.cancel()
    }

    func submit(_ dry: [[Float]]) {
        let count = dry[0].count
        guard !cancelled.load(ordering: .acquiring),
              buffered.add(count, ordering: .relaxed).newValue <= ReplayIndex.rate * 10 else { cancel(); return }
        queue.async { [self] in
            defer { buffered.subtract(count, ordering: .relaxed) }
            guard !cancelled.load(ordering: .acquiring), Self.permitted(intent), allowed() else { cancel(); return }
            do {
                if streaming == nil {
                    let model: any StreamingChunkModel
                    let plan: StreamingPlan
                    if intent.model == SeparationModel.instHQ3.rawValue {
                        model = try InstHQ3ChunkSeparator(weights: ModelLocation.hq3, precision: .float32)
                        plan = SeparationModel.hq3Plan
                    } else {
                        model = try ChunkSeparator(weights: ModelLocation.sw, precision: .bfloat16)
                        plan = intent.quality == "Studio"
                            ? .seconds(context: 9.3, step: 3, lookahead: 3)
                            : .seconds(context: 9.3, step: 2, lookahead: 1)
                    }
                    self.model = model
                    streaming = StreamingSeparator(separator: model, plan: plan)
                }
                received += count
                streaming?.append(left: dry[0], right: dry[1])
                process()
            } catch { cancel() }
        }
    }

    private func process() {
        guard let streaming, let model else { cancel(); return }
        while streaming.canProcess && emitted < intent.frames {
            guard !cancelled.load(ordering: .acquiring), Self.permitted(intent), allowed() else { cancel(); return }
            let startedProcessing = ContinuousClock.now
            let block = streaming.process()
            let elapsed = (ContinuousClock.now - startedProcessing).seconds
            guard model.failures == 0, allowed() else { cancel(); return }
            emitted += block[0].count
            writer.append(block, elapsed: elapsed)
        }
    }

    func finish(_ report: @escaping @Sendable (Bool) -> Void) {
        queue.async { [self] in
            guard let streaming, received == intent.frames, !cancelled.load(ordering: .acquiring)
            else { cancel(); report(false); return }
            let zeros = [Float](repeating: 0, count: streaming.requiredPending)
            streaming.append(left: zeros, right: zeros)
            process()
            guard emitted >= intent.frames, !cancelled.load(ordering: .acquiring), allowed()
            else { cancel(); report(false); return }
            writer.complete(report)
        }
    }
}

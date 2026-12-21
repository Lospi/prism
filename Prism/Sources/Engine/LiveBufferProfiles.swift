import Foundation
import IOKit.ps
import Synchronization

nonisolated enum LiveBufferCondition: String, Sendable {
    case normal, battery, constrained

    static func current() -> Self {
        let process = ProcessInfo.processInfo
        let thermal = process.thermalState
        guard !process.isLowPowerModeEnabled, thermal == .nominal || thermal == .fair else { return .constrained }
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let source = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() else { return .normal }
        return source as String == "Battery Power" ? .battery : .normal
    }
}

/// Worker-maintained history of successful live inference times. No audio, track IDs
/// or device identifiers. The real-time mixer only reads the engine's atomics.
nonisolated final class LiveBufferProfiles: Sendable {
    static let shared = LiveBufferProfiles(defaults: .standard)
    static func key(model: String, context: Int, step: Int, lookahead: Int, crossfade: Int) -> String {
        "\(model)/\(context)/\(step)/\(lookahead)/\(crossfade)"
    }

    private static let storageKey = "liveBuffer.profiles.v1"
    private static let maximumProfiles = 24
    private static let sampleCount = 24

    private struct Sample: Codable, Sendable {
        var date: Date
        var seconds: Double

        func usable(at now: Date) -> Bool {
            let age = now.timeIntervalSince(date)
            return age >= 0 && age < 30 * 86400 && seconds > 0 && seconds <= 8
        }
    }

    private struct State {
        let defaults: UserDefaults
        var histories: [String: [Sample]] = [:]
        var lastWrite = Date.distantPast
        var dirty = false
    }

    private let state: Mutex<State>
    private let now: @Sendable () -> Date

    init(defaults: sending UserDefaults, now: @escaping @Sendable () -> Date = { Date() }) {
        self.now = now
        var initial = State(defaults: defaults)
        if let data = defaults.data(forKey: Self.storageKey), data.count <= 128 * 1024,
           let stored = try? PropertyListDecoder().decode([String: [Sample]].self, from: data),
           stored.count <= Self.maximumProfiles {
            let date = now()
            initial.histories = stored.compactMapValues { history in
                let valid = history.suffix(Self.sampleCount).filter { $0.usable(at: date) }
                return valid.isEmpty ? nil : valid
            }
        }
        state = Mutex(initial)
    }

    /// Nearest-rank p90 protects against ordinary variation without letting
    /// isolated stalls dominate the next startup once enough samples exist.
    func estimate(key: String, condition: LiveBufferCondition) -> Double? {
        guard let history = state.withLock({ $0.histories["\(condition.rawValue)/\(key)"] }) else { return nil }
        let date = now()
        let times = history.filter { $0.usable(at: date) }.map(\.seconds).sorted()
        guard !times.isEmpty else { return nil }
        return times[times.count - 1 - times.count / 10]
    }

    func record(seconds: Double, key: String, condition: LiveBufferCondition) {
        // A suspended process can resume minutes later. Ignore that interval
        // and bound estimates to the useful range of the streaming plans.
        guard seconds > 0, seconds <= 30, !key.isEmpty, key.utf8.count <= 256 else { return }
        let id = "\(condition.rawValue)/\(key)"
        state.withLock { state in
            let date = now()
            var history = state.histories[id] ?? []
            history.removeAll { !$0.usable(at: date) }
            if state.histories.count >= Self.maximumProfiles, state.histories[id] == nil {
                let oldest = state.histories.min {
                    ($0.value.last?.date ?? .distantPast) < ($1.value.last?.date ?? .distantPast)
                }
                if let oldest { state.histories[oldest.key] = nil }
            }
            if history.count == Self.sampleCount { history.removeFirst() }
            history.append(Sample(date: date, seconds: min(seconds, 8)))
            state.histories[id] = history
            state.dirty = true
            let elapsed = date.timeIntervalSince(state.lastWrite)
            if history.count == 1 || elapsed >= 15 || elapsed < 0 { save(&state, date: date) }
        }
    }

    /// Save the final partial batch when a live worker exits.
    func flush() {
        state.withLock { state in
            if state.dirty { save(&state, date: now()) }
        }
    }

    private func save(_ state: inout State, date: Date) {
        guard let data = try? PropertyListEncoder().encode(state.histories) else { return }
        state.defaults.set(data, forKey: Self.storageKey)
        state.lastWrite = date
        state.dirty = false
    }
}

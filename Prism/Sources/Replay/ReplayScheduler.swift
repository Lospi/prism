import Foundation
import IOKit.ps
import Synchronization

/// Workers check this between inference windows. The audio callback never waits on this lock.
nonisolated enum ReplayScheduler {
    private struct State: Sendable {
        var busy = false
        var suspendedUntil = Date.distantPast
        var importing = false
    }
    private static let state = Mutex(State())

    static func pressure(seconds: Double) {
        state.withLock { $0.suspendedUntil = max($0.suspendedUntil, Date().addingTimeInterval(seconds)) }
    }
    static func setImporting(_ value: Bool) { state.withLock { $0.importing = value } }
    private static func permitted(_ batteryAllowed: Bool) -> Bool {
        let process = ProcessInfo.processInfo
        guard !process.isLowPowerModeEnabled,
              process.thermalState == .nominal || process.thermalState == .fair else { return false }
        if batteryAllowed { return true }
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let source = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() else { return false }
        return source as String == "AC Power"
    }

    static func acquire(batteryAllowed: Bool) -> Bool {
        guard permitted(batteryAllowed) else { return false }
        return state.withLock { state in
            guard !state.busy, !state.importing, state.suspendedUntil <= Date() else { return false }
            state.busy = true
            return true
        }
    }

    static func canContinue(batteryAllowed: Bool) -> Bool {
        state.withLock { state in
            state.busy && !state.importing && state.suspendedUntil <= Date()
        } && permitted(batteryAllowed)
    }

    static func release() { state.withLock { $0.busy = false } }
}

import Foundation

// The production transition uses these model identifiers to open the correct
// cached layout. The fixture supplies deterministic identities in place of MLX.
nonisolated enum SeparationModel: String { case instHQ3 = "inst-hq3", roformer }
nonisolated enum ModelLocation {
    static let sw = "roformer", hq3 = "inst-hq3"
    static func sha256(of file: String) throws -> String { file }
}
nonisolated enum ReplayScheduler {
    static func acquire(batteryAllowed: Bool) -> Bool { false }
    static func canContinue(batteryAllowed: Bool) -> Bool { false }
    static func release() {}
}
extension ReplayControl { func refresh() {} }
extension ReplayUpgrade {
    nonisolated convenience init(intent: ReplayIntent, writer: ReplayCapture, allowed: @escaping @Sendable () -> Bool) {
        fatalError("No background upgrades expected")
    }
}

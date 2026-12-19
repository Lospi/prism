import Foundation

/// Minimal standalone shims for the two UI/upgrade types referenced by `ReplayPipeline.swift`
/// so the production `ReplayPipeline` compiles unmodified without MLX, StemSeparation, or AppKit.

nonisolated struct ReplayIntent: Sendable, Equatable {
    var source: String
    var trackID: String
    var title: String
    var artist: String
    var frames: Int
    var model: String
    var quality: String
    var continuous: Bool
    var batteryUpgrades: Bool
    var idleMinutes: Int
    var limit: Int64
    var action: Action = .normal
    enum Action { case normal, bypass, rebuild }
}

/// Only touched by `ReplayPipeline.report` when `store === ReplayStore.shared`.
/// Every test in this harness uses an isolated temporary `ReplayStore`, so this is never called.
final class ReplayControl {
    static let shared = ReplayControl()
    private init() {}
    func report(_ value: String, for intent: ReplayIntent, id: UUID?, hit: Bool? = nil, saved: Double = 0) {}
}

/// Upgrades run MLX `ChunkSeparator` in the app build and are intentionally disabled in the
/// standalone device harness.
nonisolated final class ReplayUpgrade: @unchecked Sendable {
    static func permitted(_ intent: ReplayIntent) -> Bool { false }
    init(intent: ReplayIntent, writer: ReplayCapture) {}
    func submit(_ dry: [[Float]]) {}
    func cancel() {}
    func finish(_ report: @escaping @Sendable (Bool) -> Void) { report(false) }
}

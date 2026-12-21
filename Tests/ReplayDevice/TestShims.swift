import Foundation

/// Minimal standalone shims for the UI types referenced by `ReplayPipeline.swift`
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
    var limit: Int64
    var action: Action = .normal
    var pass: ReplayPass? = nil
    var allowsOverlap = false
    var musicEQKey: String? = "off"
    enum Action { case normal, bypass, rebuild }
}

/// Only touched by `ReplayPipeline.report` when `store === ReplayStore.shared`.
/// Every test in this harness uses an isolated temporary `ReplayStore`, so this is never called.
final class ReplayControl {
    static let shared = ReplayControl()
    private init() {}
    func refresh() {}
    func report(_ value: String, for intent: ReplayIntent, id: UUID?, hit: Bool? = nil, saved: Double = 0, reason: String? = nil) {}
    func recordSync(for intent: ReplayIntent, retry: Bool, failure: Bool, fallback: Bool) {}
}

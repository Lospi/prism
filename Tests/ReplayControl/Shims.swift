import CryptoKit
import Foundation

/// ReplayControl uses the same preference keys and calls as the app. Store them
/// in the harness directory so neither process reads or changes macOS preferences.
final class UserDefaults {
    static let standard = UserDefaults()
    private let url = fixtureRoot.appending(path: "preferences.plist")
    private var values: [String: Any]

    private init() {
        if FileManager.default.fileExists(atPath: url.path) {
            let data = try! Data(contentsOf: url)
            values = try! PropertyListSerialization.propertyList(from: data, format: nil) as! [String: Any]
        } else {
            values = [:]
        }
    }

    func bool(forKey key: String) -> Bool { values[key] as? Bool ?? false }
    func object(forKey key: String) -> Any? { values[key] }
    func set(_ value: Any, forKey key: String) {
        values[key] = value
        let data = try! PropertyListSerialization.data(fromPropertyList: values, format: .binary, options: 0)
        try! data.write(to: url, options: .atomic)
    }
}

nonisolated let fixtureRoot = URL(filePath: ProcessInfo.processInfo.environment["PRISM_REPLAY_CONTROL_FIXTURE"]!, directoryHint: .isDirectory)

/// Open the real catalog and vault using a test key and a scratch directory.
nonisolated final class ReplayStore: @unchecked Sendable {
    static let shared = ReplayStore(root: fixtureRoot.appending(path: "cache"))
    let root: URL
    let queue = DispatchQueue(label: "Prism.ReplayControlTest")
    private let supplied: ReplayVault?
    private var opened: (ReplayVault, ReplayCatalog)?

    init(root: URL, vault: ReplayVault? = nil) {
        self.root = root
        supplied = vault
    }

    func open() throws -> (ReplayVault, ReplayCatalog) {
        dispatchPrecondition(condition: .onQueue(queue))
        if let opened { return opened }
        let fixtureKey = SymmetricKey(data: Data(repeating: 0x51, count: 32))
        let vault = try supplied ?? ReplayVault(root: root, key: fixtureKey)
        let result = (vault, try ReplayCatalog(root: root, vault: vault))
        opened = result
        return result
    }

    func maintain(limit: Int64, force: Bool) throws { try open().1.maintain(limit: limit) }

    // The harness opens complete catalog fixtures without an active audio writer.
    func invalidate(source: String?) {}
    func invalidate(model: String) {}
    func deleteAll() throws {
        opened = nil
        try FileManager.default.removeItem(at: root)
    }
}

nonisolated enum ReplayIndex {
    static let rate = 44_100
}

nonisolated enum SeparationModel: String {
    case roformer, instHQ3
}

enum LatencyMode: String {
    case responsive, balanced, studio
    var title: String { rawValue.capitalized }
}

nonisolated final class ReplayPositionClock: Sendable, Equatable {
    static func == (lhs: ReplayPositionClock, rhs: ReplayPositionClock) -> Bool { lhs === rhs }
}

final class NowPlaying {
    var musicEQKey: String? = "off"
    var awaitingTransitionSetting = false
    static let music = "com.apple.Music"
    static let spotify = "com.spotify.client"

    struct Track {
        let id: String
        let title: String
        let artist: String
        let duration: Double?
    }

    var bundleID: String?
    var track: Track?
    var isPlaying = true
    var stopped = false
    var allowsOverlap = false
    var replayClock = ReplayPositionClock()
    var transportStamp: Double { ProcessInfo.processInfo.systemUptime }

    func checkReplayPosition(_ pass: ReplayPass?, trackID: String) {}
}

final class ReplayLocalPlayer {
    static let shared = ReplayLocalPlayer()
    var track: (url: URL, entry: ReplayEntry)?
    func reset() { track = nil }
}

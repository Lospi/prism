import AppKit

nonisolated enum ReplayIndex { static let rate = 44_100 }

@main
struct ReplayEQ {
    static func main() {
        var bands: [Double] = [0, 5, 4, 3, 1.5, -0.5, -1, 0.5, 2.5, 3.5, 4.5]
        let original = NowPlaying.eqKey(preset: "Rock", levels: bands)!
        precondition(NowPlaying.musicEQName(original) == "Rock")
        precondition(NowPlaying.musicEQName("off") == nil && NowPlaying.musicEQName(nil) == nil)
        precondition(NowPlaying.eqKey(preset: "Rock", levels: bands) == original)
        bands[0] = -0.0
        precondition(NowPlaying.eqKey(preset: "Rock", levels: bands) == original)
        let renamed = NowPlaying.eqKey(preset: "Custom: Rock", levels: bands)
        precondition(renamed != original && NowPlaying.musicEQName(renamed) == "Custom: Rock")
        for i in bands.indices {
            var edited = bands
            edited[i] += 0.1
            precondition(NowPlaying.eqKey(preset: "Rock", levels: edited) != original)
        }
        precondition(NowPlaying.eqKey(preset: "Rock", levels: []) == nil)
        bands[1] = .nan
        precondition(NowPlaying.eqKey(preset: "Rock", levels: bands) == nil)
        print("PASS preset identity, all 11 settings, malformed levels, disabled and unknown EQ")
        if CommandLine.arguments.contains("--live") {
            _ = NSApplication.shared
            let player = NowPlaying()
            player.shouldMonitorMusicEQ = { true }
            player.bundleID = NowPlaying.music
            let deadline = Date(timeIntervalSinceNow: 5)
            while player.musicEQKey == nil, Date() < deadline {
                RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
            }
            guard let key = player.musicEQKey else { print("Music EQ unavailable"); exit(1) }
            print("Music EQ query:", key == "off" ? "off" : "enabled")
            player.bundleID = NowPlaying.spotify
            precondition(player.musicEQKey == nil)
        }
    }
}

import AppKit

@main
enum Main {
    static func main() {
        let arguments = CommandLine.arguments
        #if PRISM_PLAYER_PROBE
        exit(PlayerProbe.run(arguments))
        #else
        #if PRISM_REPLAY
        if arguments.contains("--replay-local-test") { exit(ReplayLocalBench.run(arguments)) }
        if arguments.contains("--replay-test") { exit(ReplayBench.run(arguments)) }
        #endif
        if arguments.contains("--bench") { exit(Bench.run(arguments)) }
        if arguments.contains("--live-test") { exit(LiveTest.run(arguments)) }
        if arguments.contains("--perf-report") { exit(PerfReport.run(arguments)) }
        #if PROMO
        if arguments.contains("--capture-app") { exit(PromoCommands.capture(arguments)) }
        if arguments.contains("--promo-stems") { exit(PromoCommands.stems(arguments)) }
        if arguments.contains("--promo-take") { exit(PromoTake.run(arguments)) }
        #endif
        // Two copies would both tap and play the same app, which sounds like an echo. Hand off to
        // the running one before any scene, model or status item exists.
        if let bundleID = Bundle.main.bundleIdentifier, !bundleID.isEmpty,
           let other = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
               .first(where: { $0.processIdentifier != getpid() && !$0.isTerminated }) {
            DistributedNotificationCenter.default().postNotificationName(
                .prismReopenMainWindow,
                object: bundleID,
                userInfo: nil,
                deliverImmediately: true
            )
            other.activate()
            exit(0)
        }
        PrismApp.main()
        #endif
    }
}

import Foundation

/// `Prism --perf-report [log.jsonl]`: summarises a live session's performance log (the newest one
/// in `~/Library/Logs/Prism` by default).
enum PerfReport {
    static func run(_ arguments: [String]) -> Int32 {
        let index = arguments.firstIndex(of: "--perf-report")!
        let explicit = arguments.indices.contains(index + 1) ? URL(fileURLWithPath: arguments[index + 1]) : nil
        guard let url = explicit ?? newestLog() else {
            print("No performance logs in \(PerfRecorder.folder.path)")
            return 1
        }
        do {
            let log = try PerfAnalysis.load(url)
            print("Prism performance — \(url.lastPathComponent)")
            if let machine = log.session["machine"], let mode = log.session["mode"], let plan = log.session["plan"] {
                print("\(machine), \(mode) (\(plan)), output \(log.session["device"] ?? "?") at \(log.session["rate"] ?? "?") Hz")
            }
            if let sample = log.samples.last, let gaps = sample.interruptions,
               let seconds = sample.interruptedSeconds {
                print(String(format: "Output gaps  %d interruptions, %.3f s of active input without output", gaps, seconds))
            }
            let native = (log.session["mode"] as? String).flatMap(SeparationModel.init(rawValue:))?.isNative == true
            guard let analysis = PerfAnalysis(chunks: log.chunks, samples: log.samples, events: log.events,
                                              legacyNative: native) else {
                print("No chunks recorded yet.")
                return 0
            }
            if let first = log.samples.first?.time, let last = log.samples.last?.time {
                print(String(format: "%.1f minutes, %d chunks", last.timeIntervalSince(first) / 60, analysis.chunkCount))
            }
            let ms = { (x: Double) in String(format: "%5.0f ms", x * 1000) }
            print("")
            let timingLabel = analysis.usesWindowAverages ? "Log record time" : "Chunk time"
            print("\(timingLabel)   typical \(ms(analysis.p50))   slow (p95) \(ms(analysis.p95))   fast (p5) \(ms(analysis.best))")
            print("Peak chunk   worst \(ms(analysis.worst))   budget \(ms(analysis.step))")
            let total = analysis.stages.map(\.seconds).reduce(0, +)
            for stage in analysis.stages {
                print("  " + stage.name.padding(toLength: 20, withPad: " ", startingAt: 0) + ms(stage.seconds) + String(format: "  %4.1f%%", stage.seconds / total * 100))
            }
            print(String(format: "Headroom     closest %.2f s, late chunks %d, underruns %d, catch-ups %d",
                         analysis.minHeadroom, analysis.lateChunks, analysis.underruns, analysis.catchUpChunks))
            print(String(format: "GPU          Prism %.0f%%, everything else %@", analysis.prismGPU * 100,
                         analysis.otherGPU.map { String(format: "%.0f%%", $0 * 100) } ?? "unknown"))
            if let slowdown = analysis.contentionSlowdown {
                print(String(format: "             chunks %.1f× slower while other apps load the GPU", slowdown))
            }
            print(String(format: "Delay        %.1f s", analysis.latency))
            print(String(format: "Audio thread slowest callback %.2f ms (%.2f ms CPU) of %.2f ms, late %d, Core Audio overloads %d",
                         analysis.callbackPeak * 1000, analysis.callbackPeakCPU * 1000, analysis.callbackBudget * 1000,
                         analysis.lateCallbacks, analysis.overloads))
            printSlowChunks(chunks: log.chunks, samples: log.samples)
            print("")
            for finding in analysis.findings {
                let mark = switch finding.severity { case .good: "✓"; case .note: "•"; case .warning: "!" }
                print("\(mark) \(finding.title): \(finding.detail)")
            }
            if !log.events.isEmpty {
                print("")
                print("Events")
                let format = Date.FormatStyle.dateTime.hour().minute().second()
                for event in log.events.suffix(30) {
                    print("  \(event.time.formatted(format))  \(event.name)\(event.detail.isEmpty ? "" : " — \(event.detail)")")
                }
            }
            return 0
        } catch {
            print("Couldn't read \(url.path): \(error)")
            return 1
        }
    }

    /// The slowest chunks next to what else held the GPU while they ran. Uses the ~1 s per-app windows of
    /// audited builds when present, else the ~5 s windows, and the whole-GPU reading in either case.
    private static func printSlowChunks(chunks: [PerfRecorder.Chunk], samples: [PerfRecorder.SystemSample]) {
        // A Studio restart can trigger the maximum reserve without missing
        // its three-second deadline. Include it in the contention report.
        let slow = chunks.filter {
            ($0.peakTotal ?? $0.total) > $0.step || $0.afterRestart == true || $0.recoveryPriming == true
        }
            .sorted { ($0.peakTotal ?? $0.total) > ($1.peakTotal ?? $1.total) }.prefix(5)
        guard !slow.isEmpty else { return }
        let hasFine = samples.contains { $0.gpuAppsFine != nil }
        print("")
        print("Slow chunks and restarts (\(hasFine ? "~1 s" : "~5 s") GPU windows)")
        let format = Date.FormatStyle.dateTime.hour().minute().second()
        for chunk in slow.sorted(by: { $0.time < $1.time }) {
            let total = chunk.peakTotal ?? chunk.total
            let span = (start: chunk.time.addingTimeInterval(-total), end: chunk.time)
            var line = String(format: "  %@  %5.0f ms (budget %.0f ms, GPU %.0f ms)", chunk.time.formatted(format),
                              total * 1000, chunk.step * 1000, chunk.gpu * 1000)
            var context: [String] = []
            if let idle = chunk.idleBefore, idle > 0 { context.append(String(format: "idle %.2f s before", idle)) }
            if let discarded = chunk.discardedChunks, discarded > 0 { context.append("\(discarded) discarded") }
            if chunk.recoveryPriming == true { context.append("recovery priming") }
            if chunk.afterRestart == true { context.append("after restart") }
            if let target = chunk.targetSeconds { context.append(String(format: "target %.1f s", target)) }
            context.append(String(format: "headroom %.2f s", chunk.headroom))
            line += "  " + context.joined(separator: ", ")
            print(line)
            print("      GPU " + overlappingGPU(span, samples: samples, fine: hasFine))
        }
    }

    /// Whole-GPU peak and per-app shares weighted by how much of each sample window overlaps `span`.
    private static func overlappingGPU(_ span: (start: Date, end: Date), samples: [PerfRecorder.SystemSample],
                                       fine: Bool) -> String {
        func overlap(_ windowEnd: Date, _ length: Double) -> Double {
            let start = max(span.start, windowEnd.addingTimeInterval(-length)), end = min(span.end, windowEnd)
            return max(0, end.timeIntervalSince(start))
        }
        // Whole-GPU readings are instantaneous every ~0.5 s: take those inside the chunk or just after it.
        let device = samples.filter { $0.time >= span.start && $0.time <= span.end.addingTimeInterval(0.5) }
            .compactMap(\.gpuDevice).max()
        var weighted: [String: Double] = [:], covered = 0.0
        for sample in samples {
            let apps = fine ? sample.gpuAppsFine : sample.gpuApps
            guard let apps else { continue }
            let length = fine ? (sample.gpuAppsFineWindow ?? 1) : 5
            let seconds = overlap(sample.time, length)
            guard seconds > 0 else { continue }
            covered += seconds
            for (app, share) in apps { weighted[app, default: 0] += share * seconds }
        }
        var parts = [device.map { String(format: "device peak %.0f%%", $0 * 100) } ?? "device unknown"]
        if covered > 0 {
            let others = weighted.map { ($0.key, $0.value / covered) }.filter { $0.1 >= 0.02 }.sorted { $0.1 > $1.1 }
            parts.append(others.isEmpty ? "no other app above 2%"
                         : others.prefix(3).map { String(format: "%@ %.0f%%", $0.0, $0.1 * 100) }.joined(separator: ", "))
            let duration = span.end.timeIntervalSince(span.start)
            if duration > 0, covered < duration * 0.9 {
                parts.append(String(format: "app windows cover %.0f%% of the chunk", min(covered / duration, 1) * 100))
            }
        } else {
            parts.append("no per-app window overlaps")
        }
        return parts.joined(separator: "; ")
    }

    private static func newestLog() -> URL? {
        let files = (try? FileManager.default.contentsOfDirectory(at: PerfRecorder.folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        let modified = { (url: URL) in (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast }
        return files.filter { $0.lastPathComponent.hasPrefix("perf-") }.max { modified($0) < modified($1) }
    }
}

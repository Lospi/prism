import Charts
import SwiftUI

/// Live view of how hard separation is working: where each chunk's time goes, how close each one
/// came to a dropout, and who else is using the GPU.
struct PerformanceView: View {
    let model: PrismModel
    private var perf: PerfRecorder { model.perf }

    var body: some View {
        let snapshot = perf.snapshot
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                if let rates = model.sampleRates {
                    Section(title: "Sample rates", caption: nil) {
                        GlassEffectContainer {
                            HStack(spacing: 10) {
                                Metric(title: "Input", value: sampleRate(rates.input), detail: "Audio capture")
                                Metric(title: "Model", value: sampleRate(rates.model), detail: "Separation")
                                Metric(title: "Output", value: sampleRate(rates.output), detail: "Output device")
                            }
                        }
                    }
                }
                if ReplayControl.available {
                    CacheDiagnostics(replay: .shared)
                }
                if let latest = snapshot.windowSamples.last {
                    Section(title: "Output continuity", caption: "Time without output while input was active, including rebuffering after seeks. Startup and pauses are excluded.") {
                        LabeledContent("Output Delay", value: String(format: "%.3f s", latest.latency))
                            .monospacedDigit()
                        if let gaps = latest.interruptions, let seconds = latest.interruptedSeconds {
                            HStack {
                                Text(gaps == 1 ? "1 interruption" : "\(gaps) interruptions")
                                Spacer()
                                Text(String(format: "%.3f s total", seconds)).monospacedDigit()
                            }
                        }
                    }
                }
                if let analysis = snapshot.analysis {
                    Metrics(analysis: analysis)
                    Section(title: "Chunk time", caption: "Each bar is one model step; it has to finish inside the step (dashed) to keep up.") {
                        ChunkChart(chunks: snapshot.windowChunks)
                    }
                    Section(title: "Closest calls", caption: "Separated audio still queued when each chunk landed. At zero you hear a gap.") {
                        HeadroomChart(chunks: snapshot.windowChunks)
                    }
                    Section(title: "GPU", caption: "The whole GPU's utilisation, and the part of it that is Prism.") {
                        GPUChart(samples: snapshot.windowSamples)
                    }
                    Section(title: "Findings", caption: nil) {
                        VStack(alignment: .leading, spacing: 10) {
                            ForEach(analysis.findings) { FindingRow(finding: $0) }
                        }
                    }
                } else if let latest = snapshot.windowSamples.last, latest.replaySelected == true {
                    Text(latest.playing ? "Playing cached audio" : "Buffering cached audio")
                        .foregroundStyle(.secondary)
                } else {
                    ContentUnavailableView("No measurements yet", systemImage: "gauge.with.dots.needle.33percent",
                                           description: Text(model.isOn ? "Play something and Prism will start measuring." : "Turn Prism on and play something."))
                        .frame(maxWidth: .infinity, minHeight: 300)
                }
                if let url = perf.fileURL {
                    HStack {
                        Text(url.lastPathComponent).font(.caption).foregroundStyle(.tertiary).textSelection(.enabled)
                        Spacer()
                        Button("Show Log in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                            .buttonStyle(.glass)
                            .controlSize(.small)
                    }
                }
            }
            .padding(20)
        }
        .frame(minWidth: 560, idealWidth: 620, minHeight: 520, idealHeight: 760)
        .onAppear { perf.addViewer() }
        .onDisappear { perf.removeViewer() }
    }

    private func sampleRate(_ rate: Double?) -> String {
        guard let rate else { return "Unavailable" }
        return "\((rate / 1_000).formatted(.number.precision(.fractionLength(0...3)))) kHz"
    }
}

private struct CacheDiagnostics: View {
    let replay: ReplayControl

    var body: some View {
        Section(title: "Smart Cache", caption: "A verification retry can recover without switching to live output.") {
            LabeledContent("Hit Rate", value: replay.hitRate.formatted(.percent.precision(.fractionLength(0))))
            LabeledContent("Estimated Processing Time Saved",
                           value: Duration.seconds(replay.secondsSaved).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .abbreviated)))
            LabeledContent("Verification Retries", value: replay.verificationRetries.formatted())
            LabeledContent("Sync Failures", value: replay.syncFailures.formatted())
            LabeledContent("Switches from Cached to Live", value: replay.liveFallbacks.formatted())
        }
        .monospacedDigit()
    }
}

private struct Section<Content: View>: View {
    let title: String
    let caption: String?
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.headline)
                if let caption { Text(caption).font(.caption).foregroundStyle(.secondary) }
            }
            content
        }
    }
}

private struct Metrics: View {
    let analysis: PerfAnalysis

    var body: some View {
        let ms = { (x: Double) in "\(Int((x * 1000).rounded())) ms" }
        GlassEffectContainer {
            HStack(spacing: 10) {
                Metric(title: "Typical chunk", value: ms(analysis.p50), detail: "of \(ms(analysis.step))")
                Metric(title: "Slow chunks", value: ms(analysis.p95), detail: "95th percentile")
                Metric(title: "Closest call", value: String(format: "%.2f s", analysis.minHeadroom),
                       detail: analysis.underruns == 0 ? "no underruns" : "\(analysis.underruns) underrun\(analysis.underruns == 1 ? "" : "s")",
                       warning: analysis.underruns > 0)
            }
        }
    }
}

private struct Metric: View {
    let title: String
    let value: String
    let detail: String
    var warning = false

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.title2.weight(.semibold)).monospacedDigit()
                .foregroundStyle(warning ? AnyShapeStyle(.orange) : AnyShapeStyle(.primary))
            Text(detail).font(.caption2).foregroundStyle(.tertiary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .glassEffect(.regular, in: .rect(cornerRadius: 14))
    }
}

private struct ChunkChart: View {
    let chunks: [PerfRecorder.Chunk]

    private struct Slice: Identifiable {
        let id: String
        let chunk: Int
        let stage: String
        let seconds: Double
    }

    private var slices: [Slice] {
        chunks.enumerated().flatMap { index, chunk in
            let other = chunk.resampleIn + chunk.resampleOut + chunk.prepare + chunk.readback + chunk.assemble
            let items: [(String, Double)] = if let native = chunk.native, native > 0 {
                [("Model", native), ("Other", other)]
            } else {
                [("GPU", chunk.gpu), ("Graph build", chunk.graph), ("Other", other)]
            }
            return items.map { Slice(id: "\(chunk.id)-\($0.0)", chunk: index, stage: $0.0, seconds: $0.1) }
        }
    }

    var body: some View {
        Chart {
            ForEach(slices) { slice in
                // Categorical x: bars on a numeric axis get no width.
                BarMark(x: .value("Chunk", String(slice.chunk)), y: .value("Seconds", slice.seconds), width: .ratio(0.7))
                    .foregroundStyle(by: .value("Stage", slice.stage))
            }
            if let step = chunks.last?.step {
                RuleMark(y: .value("Step", step))
                    .lineStyle(StrokeStyle(lineWidth: 1, dash: [4, 3]))
                    .foregroundStyle(.secondary)
                    .annotation(position: .top, alignment: .leading) {
                        Text("step").font(.caption2).foregroundStyle(.secondary)
                    }
            }
        }
        .chartForegroundStyleScale(["GPU": Palette.accent, "Model": Palette.accent, "Graph build": Palette.accent.opacity(0.45),
                                    "Other": Color.secondary.opacity(0.5)])
        .chartXAxis(.hidden)
        .chartYAxis { AxisMarks { value in
            AxisGridLine()
            AxisValueLabel { if let s = value.as(Double.self) { Text(String(format: "%.1f s", s)) } }
        } }
        .chartLegend(position: .bottom, alignment: .leading)
        .frame(height: 170)
    }
}

private struct HeadroomChart: View {
    let chunks: [PerfRecorder.Chunk]

    var body: some View {
        Chart {
            ForEach(Array(chunks.enumerated()), id: \.element.id) { index, chunk in
                AreaMark(x: .value("Chunk", index), y: .value("Queued", chunk.headroom))
                    .foregroundStyle(Palette.accent.opacity(0.15))
                    .interpolationMethod(.monotone)
                LineMark(x: .value("Chunk", index), y: .value("Queued", chunk.headroom))
                    .foregroundStyle(Palette.accent)
                    .interpolationMethod(.monotone)
                if chunk.headroom < 0.01 && index > 0 && chunk.afterRestart != true {
                    PointMark(x: .value("Chunk", index), y: .value("Queued", 0))
                        .foregroundStyle(.orange)
                        .symbolSize(30)
                }
            }
        }
        .chartXAxis(.hidden)
        .chartYAxis { AxisMarks { value in
            AxisGridLine()
            AxisValueLabel { if let s = value.as(Double.self) { Text(String(format: "%.1f s", s)) } }
        } }
        .frame(height: 120)
    }
}

private struct GPUChart: View {
    let samples: [PerfRecorder.SystemSample]

    var body: some View {
        Chart {
            ForEach(samples, id: \.time) { sample in
                if let device = sample.gpuDevice {
                    AreaMark(x: .value("Time", sample.time), y: .value("GPU", device), series: .value("Who", "All apps"))
                        .foregroundStyle(Color.secondary.opacity(0.25))
                        .interpolationMethod(.monotone)
                }
                LineMark(x: .value("Time", sample.time), y: .value("GPU", sample.gpuPrism), series: .value("Who", "Prism"))
                    .foregroundStyle(Palette.accent)
                    .interpolationMethod(.monotone)
            }
        }
        .chartYScale(domain: 0...1)
        .chartYAxis { AxisMarks(values: [0, 0.5, 1]) { value in
            AxisGridLine()
            AxisValueLabel { if let v = value.as(Double.self) { Text("\(Int(v * 100))%") } }
        } }
        .chartXAxis { AxisMarks(values: .automatic(desiredCount: 4)) { _ in AxisValueLabel(format: .dateTime.hour().minute().second()) } }
        .frame(height: 120)
    }
}

private struct FindingRow: View {
    let finding: PerfAnalysis.Finding

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: symbol)
                .foregroundStyle(tint)
                .frame(width: 16)
            VStack(alignment: .leading, spacing: 2) {
                Text(finding.title).font(.callout.weight(.semibold))
                Text(finding.detail).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var symbol: String {
        switch finding.severity {
        case .good: "checkmark.circle.fill"
        case .note: "info.circle.fill"
        case .warning: "exclamationmark.triangle.fill"
        }
    }

    private var tint: Color {
        switch finding.severity {
        case .good: .green
        case .note: .secondary
        case .warning: .orange
        }
    }
}

import SwiftUI

enum Palette {
    /// Prism's one accent.
    static let accent = Color(hex: 0x7B6CFF)
}

struct PrismPanel: View {
    @Bindable var model: PrismModel
    var visibility: AppVisibility = AppDelegate.visibility
    @AppStorage("musicTransitionWarningCollapsed") private var musicTransitionWarningCollapsed = false

    var body: some View {
        VStack(spacing: 14) {
            if model.showsSetup {
                SetupView(model: model)
                    .transition(.opacity)
            } else {
                NowPlayingHeader(model: model)
                if let title = model.musicTransitionWarning, !musicTransitionWarningCollapsed {
                    MusicTransitionNotice(title: title) { musicTransitionWarningCollapsed = true }
                }
                if model.nowPlaying.bundleID == NowPlaying.music,
                   let warning = ReplayControl.shared.musicEQWarning {
                    Notice(symbol: "slider.horizontal.3", tint: .orange, text: warning)
                }
                if case .failed(let message) = model.status {
                    Notice(symbol: "exclamationmark.triangle.fill", tint: .orange, text: message)
                } else if model.status == .capturePermissionDenied {
                    AudioCaptureNotice(permissionDenied: true)
                } else if model.noAudioInput && model.nowPlaying.allowsOverlap && model.nowPlaying.isPlaying {
                    Notice(symbol: "waveform.slash", tint: .orange,
                           text: "Music reports playback, but Prism is receiving silence. Check whether the song is advancing in Music. If it’s stuck, pause and resume there.")
                } else if model.noAudioInput {
                    AudioCaptureNotice(permissionDenied: false)
                } else if model.nowPlaying.automationDenied {
                    AutomationNotice(app: model.source.name)
                }
                PresetStrip(model: model)
                VStack(spacing: 6) {
                    ForEach($model.stems) { $stem in
                        StemRow(model: model, stem: $stem)
                    }
                }
            }
            Footer(model: model, visibility: visibility,
                   musicTransitionWarningCollapsed: $musicTransitionWarningCollapsed)
        }
        .animation(.smooth(duration: 0.45), value: model.showsSetup)
        .padding(16)
        .frame(width: 360)
        .onAppear {
            MeterHub.shared.engine = model.engine
            model.panelDidAppear()
        }
        .onDisappear {
            model.panelDidDisappear()
        }
        .onChange(of: model.engine === nil) { MeterHub.shared.engine = model.engine }
    }
}

// MARK: - Header

private struct NowPlayingHeader: View {
    let model: PrismModel

    var body: some View {
        HStack(spacing: 12) {
            Artwork(url: model.nowPlaying.track?.artwork, hasTrack: model.nowPlaying.track != nil, fallback: model.source.icon)
                .frame(width: 52, height: 52)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.headline)
                    .lineLimit(1)
                Text(subtitle)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                SourceMenu(model: model)
            }
            Spacer(minLength: 8)
            // A failed start shows as off, so turning it on is the retry.
            Toggle("Prism", isOn: Binding(get: { model.isOn && !model.isFailed }, set: { model.setOn($0) }))
                .toggleStyle(.switch)
                .labelsHidden()
                .tint(Palette.accent)
                .help(model.isOn ? "Turn off and hand the audio back" : "Split \(model.source.name) live")
        }
    }

    private var title: String {
        if let track = model.nowPlaying.track, !track.title.isEmpty { return track.title }
        return model.source.name
    }

    private var subtitle: String {
        if let track = model.nowPlaying.track, !track.artist.isEmpty { return track.artist }
        if model.source.target == .system { return "Everything this Mac plays" }
        // Only Spotify and Music say what they're playing; for other apps Prism can't tell.
        return model.nowPlaying.supportsTransport ? "Nothing playing" : "Everything \(model.source.name) plays"
    }
}

private struct Artwork: View {
    let url: URL?
    /// False once the source changes: then the old cover goes, instead of waiting for a new one.
    let hasTrack: Bool
    let fallback: NSImage?
    @State private var image: NSImage?

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 10, style: .continuous).fill(.quaternary)
            if let image {
                Image(nsImage: image).resizable().aspectRatio(contentMode: .fill)
                    .transition(.opacity)
            } else {
                placeholder.transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.25), value: image)
        // The last cover stays up until the next one has loaded, then cross-fades: no flash of the app
        // icon on every track change.
        .task(id: "\(url?.absoluteString ?? "")|\(hasTrack)") {
            guard let url else {
                if !hasTrack { image = nil }
                return
            }
            guard let (data, _) = try? await URLSession.shared.data(from: url), let loaded = NSImage(data: data) else { return }
            image = loaded
        }
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(.white.opacity(0.08)))
        .shadow(color: .black.opacity(0.18), radius: 6, y: 2)
    }

    @ViewBuilder private var placeholder: some View {
        if let fallback {
            Image(nsImage: fallback).resizable().padding(8)
        } else {
            Image(systemName: "hifispeaker.2").font(.title2).foregroundStyle(.secondary)
        }
    }
}

private struct SourceMenu: View {
    let model: PrismModel

    var body: some View {
        Menu {
            // Toggles, so the menu ticks the source Prism is listening to.
            ForEach(model.sources) { source in
                Toggle(isOn: Binding(get: { model.source == source }, set: { _ in model.select(source) })) {
                    if let icon = source.menuIcon {
                        Label { Text(source.name) } icon: { Image(nsImage: icon) }
                    } else {
                        Text(source.name)
                    }
                }
            }
            Divider()
            Toggle(isOn: Binding(get: { model.source == .system }, set: { _ in model.select(.system) })) {
                Label("All Mac Audio", systemImage: "macbook")
            }
        } label: {
            HStack(spacing: 3) {
                Text("from \(model.source.name)")
                Image(systemName: "chevron.up.chevron.down").imageScale(.small)
            }
            .font(.caption)
            .foregroundStyle(.tertiary)
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .fixedSize()
        .promoAnchor("source")
    }
}

// MARK: - Presets

private struct PresetStrip: View {
    let model: PrismModel

    var body: some View {
        GlassEffectContainer(spacing: 6) {
            HStack(spacing: 6) {
                ForEach(model.presets) { preset in
                    let selected = model.activePreset == preset
                    Button {
                        model.apply(preset)
                    } label: {
                        VStack(spacing: 4) {
                            Image(systemName: preset.symbol)
                                .font(.system(size: 15, weight: .medium))
                                .frame(height: 18)
                            Text(preset.title)
                                .font(.system(size: 9, weight: .medium))
                                .lineLimit(1)
                                .minimumScaleFactor(0.8)
                        }
                        .foregroundStyle(selected ? .white : .primary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 9)
                        // A solid fill: a tinted glass loses its colour when the window isn't in front.
                        .background(selected ? Palette.accent : .clear, in: .rect(cornerRadius: 12))
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                    .glassEffect(selected ? .regular.tint(Palette.accent).interactive() : .regular.interactive(),
                                 in: .rect(cornerRadius: 12))
                    .promoAnchor("preset.\(preset.rawValue)")
                }
            }
        }
    }
}

// MARK: - Stems

private struct StemRow: View {
    let model: PrismModel
    @Binding var stem: Stem
    @State private var dragStart: Double?
    /// Set once a drag has really moved, so returning to the start point doesn't count as a click.
    @State private var dragged = false

    private var slot: Int { model.engine?.stemNames.firstIndex(of: stem.id) ?? model.stems.firstIndex { $0.id == stem.id } ?? 0 }
    private var audible: Bool { model.isAudible(stem) }

    var body: some View {
        HStack(spacing: 8) {
            fader
            RowButton(symbol: stem.muted ? "speaker.slash.fill" : "speaker.wave.2.fill", active: stem.muted,
                      tint: .secondary, help: stem.muted ? "Unmute \(stem.title)" : "Mute \(stem.title)") { model.toggleMute(stem.id) }
                .promoAnchor("mute.\(stem.id)")
            RowButton(symbol: "headphones", active: stem.soloed, tint: Palette.accent,
                      help: stem.soloed ? "Stop Soloing \(stem.title)" : "Solo \(stem.title)") { model.toggleSolo(stem.id) }
                .promoAnchor("solo.\(stem.id)")
        }
    }

    private var fader: some View {
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                Capsule().fill(.quaternary.opacity(0.5))
                // Fader position: neutral, so colour only ever means sound.
                Capsule()
                    .fill(.primary.opacity(audible ? 0.07 : 0.035))
                    .frame(width: max(geometry.size.height, geometry.size.width * stem.level))
                    .opacity(stem.level > 0 ? 1 : 0)
                // Live level.
                StemMeter(slot: slot, color: stem.color, gain: stem.level, audible: audible)
                    .allowsHitTesting(false)
                HStack(spacing: 8) {
                    Image(systemName: stem.symbol)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(audible ? stem.color : .secondary)
                        .frame(width: 18)
                    Text(stem.title)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(audible ? .primary : .secondary)
                    Spacer()
                    Text(valueLabel)
                        .font(.system(size: 11, weight: .medium).monospacedDigit())
                        .foregroundStyle(.secondary)
                        .contentTransition(.numericText())
                }
                .padding(.horizontal, 12)
            }
            .clipShape(Capsule())
            .contentShape(Capsule())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        let start = dragStart ?? stem.level
                        dragStart = start
                        if abs(value.translation.width) > 2 { dragged = true }
                        guard dragged else { return }
                        stem.level = min(1, max(0, start + value.translation.width / geometry.size.width))
                    }
                    .onEnded { _ in
                        if !dragged { model.toggleMute(stem.id) }
                        dragStart = nil
                        dragged = false
                    }
            )
            .help("Drag to set the \(stem.title.lowercased()) level, click to mute")
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(stem.title)
            .accessibilityValue(valueLabel)
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment: stem.level = min(1, stem.level + 0.05)
                case .decrement: stem.level = max(0, stem.level - 0.05)
                @unknown default: break
                }
            }
            .accessibilityAction(named: stem.muted ? "Unmute" : "Mute") { model.toggleMute(stem.id) }
        }
        .frame(height: 32)
        .promoAnchor("fader.\(stem.id)")
    }

    private var valueLabel: String {
        if stem.soloed { return "Solo" }
        // While dragging a muted stem, show the level it will come back at.
        if !audible && dragStart == nil { return stem.muted ? "Muted" : "Off" }
        let gain = stem.level * stem.level
        if gain >= 0.999 { return "0 dB" }
        if gain < 0.001 { return "−∞" }
        let db = Int((20 * log10(gain)).rounded())
        return db == 0 ? "0 dB" : "−\(-db) dB"
    }
}

private struct RowButton: View {
    let symbol: String
    let active: Bool
    let tint: Color
    let help: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 11, weight: .semibold))
                .frame(width: 28, height: 28)
                .foregroundStyle(active ? AnyShapeStyle(.white) : AnyShapeStyle(.secondary))
                .background(Circle().fill(active ? AnyShapeStyle(tint) : AnyShapeStyle(.quaternary.opacity(0.6))))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel(help)
        .accessibilityAddTraits(active ? .isSelected : [])
        .animation(.snappy(duration: 0.15), value: active)
    }
}

// MARK: - Footer

private struct Footer: View {
    @Bindable var model: PrismModel
    let visibility: AppVisibility
    @Binding var musicTransitionWarningCollapsed: Bool
    var replay: ReplayControl = .shared
    @State private var cacheNotice: String?
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        HStack(spacing: 10) {
            if model.nowPlaying.supportsTransport && !model.showsSetup {
                HStack(spacing: 2) {
                    TransportButton(symbol: "backward.fill", label: "Previous Track") { model.nowPlaying.send("previous track") }
                    TransportButton(symbol: model.nowPlaying.isPlaying ? "pause.fill" : "play.fill",
                                    label: model.nowPlaying.isPlaying ? "Pause" : "Play", large: true) {
                        model.nowPlaying.send("playpause")
                    }
                    .keyboardShortcut(.space, modifiers: [])
                    TransportButton(symbol: "forward.fill", label: "Next Track") { model.nowPlaying.send("next track") }
                }
            }
            Spacer()
            if !model.showsSetup, musicTransitionWarningCollapsed, model.musicTransitionWarning != nil {
                Button {
                    musicTransitionWarningCollapsed = false
                } label: {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .fixedSize()
                .help("Show Music transition warning")
                .accessibilityLabel("Show Music transition warning")
            }
            if !model.showsSetup {
                if ReplayControl.available && replay.enabled && model.isOn { ReplayBadge(replay: replay) }
                if let cacheNotice, replay.enabled {
                    Text(cacheNotice)
                        .font(.caption)
                        .lineLimit(2)
                        .minimumScaleFactor(0.85)
                        .accessibilityAddTraits(.updatesFrequently)
                } else {
                    StatusLabel(model: model)
                }
            }
            Menu {
                if model.availableModels.count > 1 {
                    Picker("Separation Model", selection: Binding(
                        get: { model.separationModel }, set: model.selectModel
                    )) {
                        ForEach(model.availableModels) { model in
                            Text(model.title).tag(model)
                        }
                    }
                    .pickerStyle(.inline)
                }
                if model.separationModel.usesLatencyPresets {
                    Picker("Latency", selection: $model.mode) {
                        ForEach(LatencyMode.allCases) { mode in
                            Text("\(mode.title) — \(mode.detail)").tag(mode)
                        }
                    }
                    .pickerStyle(.inline)
                }
                if ReplayControl.available {
                    Divider()
                    ReplayMenu(replay: replay)
                }
                Divider()
                Button("Performance…") {
                    openWindow(id: "performance")
                    NSApp.activate()
                }
                CheckForUpdatesButton()
                ReportProblemButton()
                Divider()
                Toggle("Open at Login", isOn: Binding(get: { model.launchesAtLogin }, set: { model.launchesAtLogin = $0 }))
                Toggle("Show in Dock", isOn: Binding(get: { visibility.showsInDock }, set: { visibility.setShowsInDock($0) }))
                    .disabled(!visibility.canToggleDock)
                Toggle("Show in Menu Bar", isOn: Binding(get: { visibility.showsMenuBarIcon }, set: { visibility.setShowsMenuBarIcon($0) }))
                    .disabled(!visibility.canToggleMenuBarIcon)
                Divider()
                Button("Quit Prism") { NSApp.terminate(nil) }.keyboardShortcut("q")
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 13, weight: .semibold))
                    .frame(width: 28, height: 28)
                    .contentShape(Circle())
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .help("More")
            .accessibilityLabel("More")
            .glassEffect(.regular.interactive(), in: .circle)
            .fixedSize()
        }
        .onChange(of: model.separationModel) { _, selected in
            guard ReplayControl.available, replay.enabled, !selected.isNative else {
                cacheNotice = nil
                return
            }
            let count = replay.storageSummary(for: selected.rawValue).readySongs
            cacheNotice = count == 0 ? "\(selected.shortTitle) · No songs stored"
                : "\(selected.shortTitle) · \(count) \(count == 1 ? "song" : "songs") ready"
        }
        .task(id: cacheNotice) {
            guard cacheNotice != nil else { return }
            do { try await Task.sleep(for: .seconds(3)) } catch { return }
            cacheNotice = nil
        }
    }
}

/// Smart Cache actions for the track selected in the mixer.
private struct ReplayMenu: View {
    let replay: ReplayControl
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        Menu("Smart Cache") {
            if replay.enabled && replay.hasTrack {
                if replay.status == "Cached" {
                    Button("Use Live Processing for This Listen") { replay.processLive() }
                }
                if let version = replay.selectedVersion {
                    if !replay.protectingTransitions && !replay.rebuildQueued {
                        Button("Rebuild on Next Play") { replay.rebuild() }
                    }
                    Button(version.pinned ? "Unpin Version" : "Pin Version") {
                        replay.pin(version.id)
                    }
                    Button("Remove Saved Version", role: .destructive) {
                        replay.remove(version.id)
                    }
                }
                if !replay.currentTrackExcluded {
                    Button("Never Cache This Song", role: .destructive) { replay.exclude() }
                }
                if !replay.currentTrackExcluded || replay.selectedVersion != nil {
                    Divider()
                }
            }
            Button("Smart Cache Settings…") {
                openSettings()
                NSApp.activate()
            }
        }
    }
}

private struct TransportButton: View {
    let symbol: String
    let label: String
    var large = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: large ? 15 : 12, weight: .semibold))
                .contentTransition(.symbolEffect(.replace))
                .frame(width: large ? 34 : 28, height: 28)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .help(label)
        .accessibilityLabel(label)
    }
}

private struct StatusLabel: View {
    let model: PrismModel

    var body: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(dotColor)
                .frame(width: 6, height: 6)
            Text(text)
                .font(.caption.monospacedDigit())
                .lineLimit(1)
                .foregroundStyle(.secondary)
                .contentTransition(.numericText())
        }
        .help(helpText)
        // Animate mode changes only: the delay ticks down 0.1 s at a time when the music stops, and
        // animating every tick drew text on the CPU at up to a third of a core.
        .animation(.default, value: model.mode)
    }

    private var dotColor: Color {
        switch model.status {
        case .live: model.stats?.playing == true ? .green : .secondary
        case .installing, .loading, .waiting: .orange
        case .failed, .capturePermissionDenied: .red
        case .off: .secondary.opacity(0.5)
        }
    }

    private var text: String {
        switch model.status {
        case .off: return "Off"
        case .installing(let install):
            switch install.step {
            case .downloading: return "Downloading \(Int(install.fraction * 100))%"
            case .checking: return "Checking…"
            case .preparing: return "Preparing…"
            }
        case .loading: return "Loading model…"
        case .waiting(let message): return message
        case .failed, .capturePermissionDenied: return "Couldn't start"
        case .live:
            guard let stats = model.stats else { return "Listening" }
            let label = model.separationModel.usesLatencyPresets ? model.mode.title : model.separationModel.shortTitle
            if model.nowPlaying.supportsTransport && !model.nowPlaying.isPlaying { return "Paused · \(label)" }
            if !stats.playing { return stats.receivingAudio ? "Separating…" : "Listening" }
            return String(format: "%.1f s behind · %@", stats.latency, label)
        }
    }

    private var helpText: String {
        guard let stats = model.stats else { return "" }
        return String(format: "Each %.1f s step takes %d ms to split (%.0f%% of real time). Playing through %@. Dropouts: %d.",
                      Double(stats.plan.step) / 44_100, stats.chunkMilliseconds, stats.load * 100,
                      model.engine?.outputDeviceName ?? "the speakers", stats.underruns)
    }
}

// MARK: - Notices

private struct Notice: View {
    let symbol: String
    let tint: Color
    let text: String

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: symbol).foregroundStyle(tint)
            Text(text).font(.callout).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(12)
        .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 12))
    }
}

private struct MusicTransitionNotice: View {
    let title: String
    let collapse: () -> Void
    @State private var showsInstructions = false

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 5) {
                Text(title)
                    .font(.caption.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                Text("Prism uses live processing while Song Transitions are enabled and keeps your saved versions.")
                    .font(.caption)
                DisclosureGroup("How to disable", isExpanded: $showsInstructions) {
                    Text("In Music, go to Music → Settings → Playback and turn off Song Transitions.")
                        .padding(.top, 4)
                }
                .font(.caption)
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            Button(action: collapse) {
                Image(systemName: "chevron.down")
                    .font(.caption.weight(.semibold))
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Collapse Music transition warning")
            .accessibilityLabel("Collapse Music transition warning")
        }
        .padding(10)
        .background(.orange.opacity(0.12), in: .rect(cornerRadius: 10))
    }
}

private struct AudioCaptureNotice: View {
    let permissionDenied: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Notice(
                symbol: permissionDenied ? "lock.fill" : "waveform.slash", tint: .orange,
                text: permissionDenied
                    ? "macOS denied Prism access to the audio tap. Allow Prism under Screen & System Audio Recording, then turn Prism off and on."
                    : "Prism isn’t receiving audio. If audio is playing, check that Prism can record system audio, then turn Prism off and on."
            )
            Button("Open Audio Recording Settings") {
                NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AudioCapture")!)
            }
            .buttonStyle(.glass)
            .controlSize(.small)
        }
    }
}

private struct AutomationNotice: View {
    let app: String

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Notice(symbol: "hand.raised.fill", tint: .orange,
                   text: "Prism isn't allowed to control \(app), so play, pause and skip won't work. Allow it under Automation.")
            Button("Open Automation Settings") {
                NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation")!)
            }
            .buttonStyle(.glass)
            .controlSize(.small)
        }
    }
}

#if !PROMO
extension View {
    @inline(__always) func promoAnchor(_ id: String) -> some View { self }
}
#endif

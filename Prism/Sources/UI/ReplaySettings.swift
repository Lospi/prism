import StemSeparation
import SwiftUI

struct ReplaySettings: View {
    @Bindable var replay: ReplayControl = .shared
    @State private var query = ""
    @State private var filter = ""
    @State private var confirmingDisable = false
    @State private var confirmingDelete = false
    @State private var confirmingSource: ReplaySource?
    @State private var clearing: ClearTarget?

    var body: some View {
        if ReplayControl.available {
            Form {
                smartCache
                playback
                storage
                #if PRISM_REPLAY
                ReplayLocalSection(control: replay)
                #endif
                savedSongs
                excludedSongs
            }
            .formStyle(.grouped)
            .frame(minWidth: 520, idealWidth: 560, minHeight: 480, idealHeight: 640)
            .confirmationDialog("Turn off Smart Cache?", isPresented: $confirmingDisable) {
                Button("Disable and Keep Cache") { replay.disable(delete: false) }
                Button("Disable and Delete Cache…", role: .destructive) { confirmingDelete = true }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Prism stops using saved versions while Smart Cache is off. You can keep them for later or delete the cache.")
            }
            .alert("Delete the whole cache?", isPresented: $confirmingDelete) {
                Button("Delete Cache", role: .destructive) { replay.disable(delete: true) }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("This removes all saved versions, including pins, and resets song exclusions.")
            }
            .alert(clearing?.title ?? "", isPresented: Binding(get: { clearing != nil }, set: { if !$0 { clearing = nil } }),
                   presenting: clearing) { target in
                Button("Clear", role: .destructive) {
                    if case .model(let model) = target { replay.clear(model: model.rawValue) }
                    else { replay.clear(source: target.source) }
                }
                Button("Cancel", role: .cancel) {}
            } message: { target in
                switch target {
                case .all:
                    Text("This removes all saved versions, including pins, and resets song exclusions.")
                case .source:
                    Text("This removes the source’s saved versions, including pins, and resets its song exclusions.")
                case .model:
                    Text("This removes the model’s saved versions, including pins. Prism may cache these songs again on a later listen.")
                }
            }
            .alert(confirmingSource.map { "Enable Smart Cache for \($0.name)?" } ?? "",
                   isPresented: Binding(get: { confirmingSource != nil }, set: { if !$0 { confirmingSource = nil } }),
                   presenting: confirmingSource) { source in
                Button("Enable \(source.name)") { confirmSource(source) }
                Button("Cancel", role: .cancel) {}
            } message: { source in
                Text(Self.optInExplanation(for: source))
            }
            .onChange(of: isTemporaryCache) { _, temporary in
                if temporary { confirmingSource = nil }
            }
            .onChange(of: replay.enabled) { _, enabled in
                if !enabled { confirmingSource = nil }
            }
        }
    }

    private var smartCache: some View {
        Section {
            Toggle(isOn: Binding(get: { replay.enabled }, set: { on in
                if on { replay.enabled = true } else { confirmingDisable = true }
            })) {
                Text("Enable Smart Cache")
                Text("Reuse saved stems when you listen to a song again.")
            }
            .tint(Palette.accent)
            Group {
                ServiceToggle(name: ReplaySource.music.name, isOn: $replay.music,
                              permitted: ReplayControl.musicAllowed, temporaryCache: isTemporaryCache) {
                    confirmingSource = .music
                }
                ServiceToggle(name: ReplaySource.spotify.name, isOn: $replay.spotify,
                              permitted: ReplayControl.spotifyAllowed, temporaryCache: isTemporaryCache) {
                    confirmingSource = .spotify
                }
            }
            .disabled(!replay.enabled)
            if !replay.message.isEmpty {
                Label(replay.message, systemImage: "info.circle")
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
            }
        } header: {
            Text("Smart Cache")
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                Text("Prism encrypts saved stems on this Mac. Service versions require a complete listen and Automation access to verify playback in the selected app.")
                #if PRISM_LOCAL_ENCLAVE
                if !isTemporaryCache {
                    Text("The login Keychain holds a Secure Enclave reference for this Mac’s cache.")
                }
                #endif
            }
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var playback: some View {
        Section("Playback") {
            Picker("Timing", selection: $replay.continuous) {
                Text("Continuous Playback").tag(true)
                Text("Instant Replay").tag(false)
            }
            .disabled(!replay.enabled)
            Text(replay.continuous
                 ? "Keep delay consistent across saved and unsaved songs for the selected model and latency preset."
                 : "Minimize delay when using saved stems. Switching to a song that needs live processing may require buffering.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if replay.enabled && !replay.continuous {
                ReplayWaitEstimates()
            }
            if let warning = replay.musicEQWarning {
                Label(warning, systemImage: "slider.horizontal.3")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if replay.protectingTransitions {
                Label("Crossfade or AutoMix is enabled in Music. Prism uses live processing and keeps your saved versions. Smart Cache resumes at the next eligible start after you turn off Song Transitions in Music.",
                      systemImage: "info.circle")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var storage: some View {
        let summary = replay.storageSummary()
        let capacity = Double(replay.limit)
        let usage = min(1, Double(summary.bytes) / capacity)
        return Section {
            LabeledContent("Used") {
                Text("\(Self.bytes(summary.bytes)) of \(Self.bytes(replay.limit))")
                    .monospacedDigit()
            }
            Gauge(value: usage) { EmptyView() }
                .gaugeStyle(.linearCapacity)
                .tint(usage > 0.9 ? .orange : Palette.accent)
                .accessibilityLabel("Cache usage")
                .accessibilityValue(usage.formatted(.percent.precision(.fractionLength(0))))
            Picker("Cache Size", selection: $replay.capacityGB) {
                ForEach(Self.options([2, 5, 10, 25, 50, 100], including: replay.capacityGB), id: \.self) { gb in
                    Text("\(gb) GB").tag(gb)
                }
            }
            .disabled(!replay.enabled)
            ForEach(supported) { model in
                LabeledContent(model.shortTitle, value: Self.bytes(replay.storageSummary(for: model.rawValue).bytes))
            }
        } header: {
            Text("Storage")
        } footer: {
            Text("All models share this limit. Apple Music and Spotify versions expire seven days after saving, including pinned versions. Local files have no time expiry. Pin a version to protect it from space-based eviction.")
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var savedSongs: some View {
        let summary = replay.storageSummary()
        let sources = Dictionary(grouping: filtered, by: \.source)
        return Section {
            if summary.storedVersions == 0 {
                Text(replay.enabled ? "Songs appear after a complete listen or after you prepare a local file." : "Turn on Smart Cache to save songs.")
                    .foregroundStyle(.secondary)
            } else {
                Picker("Model", selection: $filter) {
                    Text("All Models").tag("")
                    ForEach(supported) { Text($0.shortTitle).tag($0.rawValue) }
                }
                TextField("Search Saved Songs", text: $query, prompt: Text("Title or artist"))
                    .textFieldStyle(.roundedBorder)
                if sources.isEmpty {
                    Text("No saved songs match the current filters.")
                        .foregroundStyle(.secondary)
                }
                ForEach(sources.keys.sorted(), id: \.self) { source in
                    if let versions = sources[source] {
                        SavedSourceGroup(source: source, versions: versions, replay: replay)
                    }
                }
            }
        } header: {
            HStack {
                Text("Saved Songs")
                Spacer()
                Text(counts(songs: summary.storedSongs, versions: summary.storedVersions))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                Menu("Clear") {
                    ForEach(ReplaySource.allCases, id: \.self) { source in
                        if replay.entries.contains(where: { $0.source == source.rawValue }) ||
                            replay.exclusions.contains(where: { $0.source == source.rawValue }) {
                            Button("Clear \(source.name)…") { clearing = .source(source) }
                        }
                    }
                    ForEach(supported) { model in
                        if replay.entries.contains(where: { $0.model == model.rawValue }) {
                            Button("Clear \(model.shortTitle) Versions…") { clearing = .model(model) }
                        }
                    }
                    Button("Clear All…", role: .destructive) { clearing = .all }
                }
                .menuStyle(.button)
                .fixedSize()
                .accessibilityLabel("Clear saved songs")
            }
        }
    }

    private var excludedSongs: some View {
        Section("Excluded Songs") {
            if replay.exclusions.isEmpty {
                Text("No songs excluded.")
                    .foregroundStyle(.secondary)
            }
            ForEach(replay.exclusions) { exclusion in
                let title = exclusion.title.flatMap { $0.isEmpty ? nil : $0 } ?? exclusion.trackID
                let artist = exclusion.artist ?? ""
                let source = ReplaySource.name(for: exclusion.source)
                LabeledContent {
                    Button("Allow Caching") { replay.restore(exclusion) }
                        .accessibilityLabel("Allow caching \(title) from \(source)")
                } label: {
                    Text(title)
                    Text(artist.isEmpty ? source : "\(artist) · \(source)")
                }
            }
        }
    }

    private var isTemporaryCache: Bool { replay.store !== ReplayStore.shared }
    private var supported: [SeparationModel] { [.roformer, .instHQ3] }

    private func confirmSource(_ source: ReplaySource) {
        guard replay.enabled, !isTemporaryCache else { return }
        switch source {
        case .music where ReplayControl.musicAllowed:
            replay.music = true
        case .spotify where ReplayControl.spotifyAllowed:
            replay.spotify = true
        default:
            break
        }
    }

    private static func optInExplanation(for source: ReplaySource) -> String {
        "\(source.name)’s terms may restrict retention of audio or stems. Enable caching only if you have permission. Prism uses encrypted stems only during authorized playback in \(source.name), and they expire seven days after saving."
    }

    private var filtered: [ReplayEntry] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let now = Date()
        return replay.entries.filter {
            $0.isComplete && !$0.isExpired(at: now) &&
            (filter.isEmpty || $0.model == filter) &&
            (needle.isEmpty || $0.title.localizedStandardContains(needle) || $0.artist.localizedStandardContains(needle))
        }
    }

    private func counts(songs: Int, versions: Int) -> String {
        "\(songs) \(songs == 1 ? "song" : "songs") · \(versions) \(versions == 1 ? "version" : "versions")"
    }

    private static func options(_ standard: [Int], including current: Int) -> [Int] {
        standard.contains(current) ? standard : (standard + [current]).sorted()
    }

    static func bytes(_ count: Int64) -> String { count.formatted(.byteCount(style: .file)) }
}

// MARK: - Sources

/// The sources Smart Cache supports, keyed by the bundle identifiers `ReplayEntry.source` uses.
enum ReplaySource: String, CaseIterable {
    case music = "com.apple.Music"
    case spotify = "com.spotify.client"
    case local = "local"

    var name: String {
        switch self {
        case .music: "Apple Music"
        case .spotify: "Spotify"
        case .local: "Local Files"
        }
    }

    static func name(for bundleID: String) -> String { ReplaySource(rawValue: bundleID)?.name ?? bundleID }
}

private func modelName(_ raw: String) -> String {
    SeparationModel(rawValue: raw)?.shortTitle ?? raw
}

private enum ClearTarget: Identifiable {
    case source(ReplaySource)
    case model(SeparationModel)
    case all

    var id: String { title }
    var source: String? {
        if case .source(let source) = self { return source.rawValue }
        return nil
    }
    var title: String {
        switch self {
        case .source(let source): "Clear the \(source.name) cache?"
        case .model(let model): "Clear all \(model.shortTitle) versions?"
        case .all: "Clear the whole cache?"
        }
    }
}

// MARK: - Rows

private struct ServiceToggle: View {
    let name: String
    @Binding var isOn: Bool
    let permitted: Bool
    let temporaryCache: Bool
    let requestEnable: () -> Void

    private var canToggle: Bool { permitted && !temporaryCache }

    private var toggleBinding: Binding<Bool> {
        guard canToggle else { return .constant(false) }
        return Binding(
            get: { isOn },
            set: { on in
                if on {
                    requestEnable()
                } else {
                    isOn = false
                }
            }
        )
    }

    private var subtitle: String? {
        if !permitted { return "Unavailable in this build." }
        if temporaryCache { return "Disabled in temporary cache mode. Requires persistent storage." }
        return nil
    }

    private var hint: String {
        if !permitted { return "Unavailable in this build" }
        if temporaryCache { return "Disabled in temporary cache mode; requires persistent storage" }
        return "Requires confirmation before caching selected listening in \(name)"
    }

    var body: some View {
        // Keep the switch off and disabled whenever the source is unavailable or temporary cache mode is active.
        Toggle(isOn: toggleBinding) {
            Text(name)
            if let subtitle {
                Text(subtitle)
            }
        }
        .disabled(!canToggle)
        .accessibilityHint(hint)
    }
}

private struct SavedSourceGroup: View {
    let source: String
    let versions: [ReplayEntry]
    let replay: ReplayControl
    @State private var isExpanded = true

    var body: some View {
        let songs = Dictionary(grouping: versions, by: \.trackID)
        let tracks = songs.values.compactMap { $0.first }.sorted { lhs, rhs in
            let order = lhs.title.localizedStandardCompare(rhs.title)
            return order == .orderedSame ? lhs.trackID < rhs.trackID : order == .orderedAscending
        }
        DisclosureGroup(isExpanded: $isExpanded) {
            ForEach(tracks, id: \.trackID) { track in
                DisclosureGroup {
                    ForEach(songs[track.trackID, default: []]) { entry in
                        EntryRow(entry: entry, musicEQKey: replay.musicEQKey, playing: entry.id == replay.currentID && replay.status == "Cached",
                                 pin: { replay.pin(entry.id) }, remove: { replay.remove(entry.id) })
                    }
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(track.title.isEmpty ? "Unknown Song" : track.title)
                        if !track.artist.isEmpty {
                            Text(track.artist)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .accessibilityElement(children: .combine)
                }
            }
        } label: {
            LabeledContent(ReplaySource.name(for: source), value: songs.count == 1 ? "1 song" : "\(songs.count) songs")
        }
    }
}

private struct EntryRow: View {
    let entry: ReplayEntry
    let musicEQKey: String?
    let playing: Bool
    let pin: () -> Void
    let remove: () -> Void

    private var title: String { modelName(entry.model) }
    private var isServiceEntry: Bool { ReplayEntry.serviceSources.contains(entry.source) }

    var body: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    if playing {
                        Image(systemName: "speaker.wave.2.fill")
                            .foregroundStyle(Palette.accent)
                            .accessibilityHidden(true)
                    }
                    Text(title)
                }
                Text(details)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .combine)
            .accessibilityValue(playing ? "Playing" : "")
            Spacer(minLength: 8)
            Button(action: pin) {
                Image(systemName: entry.pinned ? "pin.fill" : "pin")
                    .foregroundStyle(entry.pinned ? AnyShapeStyle(Palette.accent) : AnyShapeStyle(.secondary))
            }
            .buttonStyle(.borderless)
            .help(entry.pinned ? "Unpin Version" : "Pin Version")
            .accessibilityLabel(entry.pinned ? "Unpin \(title) version" : "Pin \(title) version")
            .accessibilityAddTraits(entry.pinned ? .isSelected : [])
            Button(action: remove) {
                Image(systemName: "trash").foregroundStyle(.secondary)
            }
            .buttonStyle(.borderless)
            .help("Remove Saved Version")
            .accessibilityLabel("Remove saved \(title) version")
        }
        .contextMenu {
            Button(entry.pinned ? "Unpin Version" : "Pin Version", action: pin)
            Button("Remove Saved Version", role: .destructive, action: remove)
        }
    }

    private var details: String {
        var parts = [ReplaySettings.bytes(entry.bytes)]
        if entry.model == SeparationModel.roformer.rawValue { parts.append(entry.quality) }
        if entry.source == NowPlaying.music {
            if entry.musicEQKey == "off" {
                parts.append("EQ off")
            } else if let name = NowPlaying.musicEQName(entry.musicEQKey) {
                parts.append("EQ · " + name)
            } else {
                parts.append("EQ unknown · unavailable")
            }
            if entry.musicEQKey != nil, musicEQKey != nil, !entry.matchesMusicEQ(musicEQKey) {
                parts.append("Different EQ")
            }
        }
        if isServiceEntry, let created = entry.createdAt {
            let expiry = created.addingTimeInterval(ReplayEntry.serviceLifetime)
            parts.append("Expires \(expiry.formatted(date: .abbreviated, time: .shortened))")
        }
        return parts.joined(separator: " · ")
    }
}

// MARK: - Panel indicator

struct ReplayBadge: View {
    let replay: ReplayControl
    @State private var showingDetails = false

    var body: some View {
        Button {
            showingDetails.toggle()
        } label: {
            Label(status, systemImage: symbol)
                .font(.caption2.weight(.medium))
                .foregroundStyle(status == "Cached" ? AnyShapeStyle(Palette.accent) : AnyShapeStyle(.secondary))
                .padding(.horizontal, 6)
                .padding(.vertical, 4)
                .background(.quaternary.opacity(0.5), in: .capsule)
                .contentShape(.capsule)
        }
        .buttonStyle(.plain)
        .fixedSize()
        .help(explanation)
        .accessibilityLabel("Smart Cache")
        .accessibilityValue(status)
        .accessibilityHint(explanation)
        .popover(isPresented: $showingDetails, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 6) {
                Text(status).font(.headline)
                Text(explanation)
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(12)
            .frame(width: 248, alignment: .leading)
        }
    }

    private var status: String {
        switch replay.status {
        case "Cached": "Cached"
        case "Caching": "Caching"
        default: "Live"
        }
    }

    private var symbol: String {
        switch status {
        case "Cached": "bolt.fill"
        case "Caching": "record.circle"
        default: "waveform"
        }
    }

    private var explanation: String {
        switch status {
        case "Cached":
            "Prism is playing previously saved stems for this version."
        case "Caching":
            "Prism is separating live audio and saving stems for this version after a complete listen."
        default:
            if replay.protectingTransitions {
                "Prism uses live processing while Crossfade or AutoMix is enabled in Music."
            } else if replay.currentTrackExcluded {
                "Prism is separating live audio because this song is excluded from Smart Cache."
            } else if replay.rebuildQueued {
                "Prism is separating live audio. A replacement is queued for the next eligible complete listen."
            } else if replay.hasTrack && !replay.message.isEmpty {
                "Prism uses live processing. \(replay.message)"
            } else {
                "Prism is separating live audio without saving this listen."
            }
        }
    }
}

private struct ReplayWaitEstimates: View {
    var body: some View {
        TimelineView(.periodic(from: .now, by: 30)) { _ in
            let condition = LiveBufferCondition.current()
            VStack(alignment: .leading, spacing: 6) {
                Text("Estimated pause when returning to Live").fontWeight(.medium)
                ForEach(LatencyMode.allCases) { mode in
                    row(.roformer, preset: mode.title, plan: mode.plan, condition: condition)
                }
                row(.instHQ3, plan: SeparationModel.hq3Plan, condition: condition)
                Text("Estimates use recent processing times when available and assume no saved audio is left to play. Buffered audio can shorten the pause. Heavy load can extend it.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func row(_ model: SeparationModel, preset: String? = nil, plan: StreamingPlan,
                     condition: LiveBufferCondition) -> some View {
        let rate = StreamingSeparator.sampleRate
        let key = LiveBufferProfiles.key(model: model.rawValue, context: plan.context, step: plan.step,
                                         lookahead: plan.lookahead, crossfade: plan.crossfade)
        let seconds = LiveBufferPolicy.estimatedReplayWait(
            step: Double(plan.step) / rate,
            overlap: Double(plan.lookahead + plan.crossfade) / rate,
            maximumStep: Double(plan.maximumStep) / rate,
            condition: condition, history: LiveBufferProfiles.shared.estimate(key: key, condition: condition))
        let title = preset.map { "\(model.shortTitle) · \($0)" } ?? model.shortTitle
        return LabeledContent(title) {
            Text("\(seconds, format: .number.precision(.fractionLength(1))) s").monospacedDigit()
        }
    }
}

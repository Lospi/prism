import SwiftUI

/// Settings → Cache: Instant Replay's switches, storage limits and the list of cached songs.
/// Shown only when the build offers Instant Replay at all (`ReplayControl.available`).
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
                overview
                if !replay.message.isEmpty {
                    Section {
                        Label(replay.message, systemImage: "info.circle")
                            .font(.callout)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                #if PRISM_REPLAY
                ReplayLocalSection(control: replay)
                #endif
                services
                playback
                storage
                modelStorage
                songs
            }
            .formStyle(.grouped)
            .frame(minWidth: 520, idealWidth: 560, minHeight: 480, idealHeight: 640)
            .confirmationDialog("Turn off Instant Replay?", isPresented: $confirmingDisable) {
                Button("Disable and Keep Cache") { replay.disable(delete: false) }
                Button("Disable and Delete Cache…", role: .destructive) { confirmingDelete = true }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Keeping the cache stops Prism reading and writing it, so you can turn Instant Replay back on later. Deleting removes the cached audio, fingerprints and song details.")
            }
            .alert("Delete the whole cache?", isPresented: $confirmingDelete) {
                Button("Delete Cache", role: .destructive) { replay.disable(delete: true) }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("This removes every cached song, pinned ones included. It can't be undone.")
            }
            .alert(clearing?.title ?? "", isPresented: Binding(get: { clearing != nil }, set: { if !$0 { clearing = nil } }),
                   presenting: clearing) { target in
                Button("Clear", role: .destructive) {
                    if case .model(let model) = target { replay.clear(model: model.rawValue) }
                    else { replay.clear(source: target.source) }
                }
                Button("Cancel", role: .cancel) {}
            } message: { _ in
                Text("Pinned songs are removed too. Prism may cache songs again on a later listen.")
            }
            .alert(confirmingSource.map { "Enable Instant Replay for \($0.name)?" } ?? "",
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

    // MARK: - Sections

    private var overview: some View {
        Section {
            Toggle(isOn: Binding(get: { replay.enabled }, set: { on in
                if on { replay.enabled = true } else { confirmingDisable = true }
            })) {
                Text("Instant Replay")
                Text("When you play a song again, Prism can reuse previously saved stems instead of separating it again.")
            }
            .tint(Palette.accent)
            VStack(alignment: .leading, spacing: 6) {
                Text("Stems are saved encrypted on this Mac only, with no offline playback, export or sync. Prism prepares local files in full before adding them to the list.")
                #if PRISM_LOCAL_ENCLAVE
                if !isTemporaryCache {
                    if servicesAvailable {
                        Text("This beta uses the Secure Enclave on this Mac. The login Keychain holds a hardware-protected reference.")
                    } else {
                        Text("This local beta uses the Secure Enclave on this Mac. The login Keychain holds a hardware-protected reference. Choose the same file after relaunch to reuse its stems.")
                    }
                }
                if servicesAvailable {
                    Text("Prism checks the recording and position before every replay and returns to live separation whenever it isn’t sure. Any delay from earlier live processing can remain until a pause or skip.")
                }
                #else
                Text("Prism checks the recording and position before every replay and returns to live separation whenever it isn’t sure. Any delay from earlier live processing can remain until a pause or skip.")
                #endif
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        } header: {
            HStack(spacing: 6) {
                Text("Instant Replay")
                Text("Beta")
                    .font(.caption2.weight(.semibold))
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(Palette.accent.opacity(0.18), in: .capsule)
                    .foregroundStyle(Palette.accent)
            }
            .accessibilityElement(children: .combine)
        }
    }

    private var services: some View {
        Section {
            ServiceToggle(name: ReplaySource.music.name, isOn: $replay.music,
                          permitted: ReplayControl.musicAllowed, temporaryCache: isTemporaryCache) {
                confirmingSource = .music
            }
            ServiceToggle(name: ReplaySource.spotify.name, isOn: $replay.spotify,
                          permitted: ReplayControl.spotifyAllowed, temporaryCache: isTemporaryCache) {
                confirmingSource = .spotify
            }
        } header: {
            Text("Sources")
        } footer: {
            Text(servicesFooter)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .disabled(!replay.enabled)
    }

    private var playback: some View {
        Section("Playback") {
            Toggle(isOn: $replay.continuous) {
                Text("Continuous Playback")
                Text("Keeps the same delay for cached and uncached songs, instead of catching up on cached ones.")
            }
            Toggle(isOn: $replay.batteryUpgrades) {
                Text("Upgrade Quality on Battery")
                Text("Allow automatic quality upgrades while unplugged. Low Power Mode always pauses background processing.")
            }
            Picker("Release Model After", selection: $replay.idleMinutes) {
                ForEach(Self.options([5, 10, 15, 30, 60], including: replay.idleMinutes), id: \.self) { minutes in
                    Text(minutes == 0 ? "Never" : "\(minutes) min idle").tag(minutes)
                }
            }
            .help("Frees the separation model's memory after this long without an uncached song.")
        }
        .disabled(!replay.enabled)
    }

    private var storage: some View {
        Section("Storage") {
            LabeledContent("Used") {
                Text("\(Self.bytes(usedBytes)) of \(replay.capacityGB) GB · \(songCount)")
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
            Picker("Longest Song to Cache", selection: $replay.maxMinutes) {
                ForEach(Self.options([10, 20, 30, 60, 0], including: replay.maxMinutes), id: \.self) { minutes in
                    Text(minutes == 0 ? "Unlimited" : "\(minutes) min").tag(minutes)
                }
            }
            LabeledContent("Hit Rate", value: replay.hitRate.formatted(.percent.precision(.fractionLength(0))))
            LabeledContent("Processing Saved", value: Self.duration(replay.secondsSaved))
                .help("Estimated separation time Prism skipped by replaying cached songs.")
        }
        .disabled(!replay.enabled)
    }

    private var supported: [SeparationModel] { [.roformer, .instHQ3] }

    private var modelStorage: some View {
        Section {
            ForEach(supported) { model in
                let versions = replay.entries.filter { $0.model == model.rawValue }
                HStack {
                    VStack(alignment: .leading) {
                        Text(model.shortTitle)
                        Text(countLabel(replay.songCount(for: model.rawValue)))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Text(Self.bytes(versions.reduce(0) { $0 + $1.bytes }))
                        .monospacedDigit()
                    Menu {
                        Button("Show Versions") { query = ""; filter = model.rawValue }
                        Divider()
                        Button("Clear Model Cache…", role: .destructive) { clearing = .model(model) }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                    .disabled(versions.isEmpty)
                    .accessibilityLabel("Manage \(model.shortTitle) cache")
                }
            }
        } header: {
            Text("Storage by Model")
        } footer: {
            Text("Each model saves its own version. Switching models keeps existing versions. All models share the storage limit.")
        }
    }

    private var songs: some View {
        Section {
            if replay.entries.isEmpty {
                Text(replay.enabled ? "Cached songs from prepared local files and enabled sources appear here." : "Turn on Instant Replay to start caching songs.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                Picker("Model", selection: $filter) {
                    Text("All Models").tag("")
                    ForEach(supported) { Text($0.shortTitle).tag($0.rawValue) }
                }
                TextField("Search", text: $query, prompt: Text("Search title or artist"))
                    .textFieldStyle(.roundedBorder)
                    .accessibilityLabel("Search cached songs")
                if filtered.isEmpty {
                    Text("No cached songs match the current filters.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                ForEach(filtered, id: \.id) { entry in
                    HStack {
                        EntryRow(entry: entry, playing: entry.id == replay.currentID,
                                 pin: { replay.pin(entry.id) }, remove: { replay.remove(entry.id) })
                        Menu {
                            Button("Pin All Versions") { replay.pinAll(entry.id) }
                        } label: {
                            Image(systemName: "ellipsis.circle")
                        }
                        .menuStyle(.borderlessButton)
                        .fixedSize()
                        .accessibilityLabel("Manage \(entry.title)")
                    }
                }
            }
        } header: {
            HStack {
                Text("Cached Songs")
                Spacer()
                Menu("Clear") {
                    Button("Clear Local Files…") { clearing = .source(.local) }
                    Button("Clear \(ReplaySource.music.name)…") { clearing = .source(.music) }
                    Button("Clear \(ReplaySource.spotify.name)…") { clearing = .source(.spotify) }
                    Divider()
                    Button("Clear All…", role: .destructive) { clearing = .all }
                }
                .menuStyle(.button)
                .fixedSize()
                // Keep Clear All available for exclusions and unreadable catalogs.
            }
        }
    }

    // MARK: - Derived values

    private var isTemporaryCache: Bool { replay.store !== ReplayStore.shared }
    private var servicesAvailable: Bool { ReplayControl.musicAllowed || ReplayControl.spotifyAllowed }

    private var servicesFooter: String {
        if servicesAvailable {
            "Each service requires separate opt-in and keeps its own cache. Enable a service only if you have permission. Provider terms may restrict retention. Prism can upgrade quality for the same model only while you listen, never offline. Encrypted stems expire after 7 days, including pins. No offline playback or export. Browsers, other apps and All Mac Audio always use live separation."
        } else {
            "Each service keeps its own cache. Browsers, other apps and All Mac Audio always use live separation."
        }
    }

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
        "\(source.name)’s terms may restrict retaining audio or derived stems. Only enable \(source.name) if you have permission to do so. Instant Replay caches \(source.name) only during selected listening, with no offline playback or export. Encrypted stems expire after 7 days, including pins. Automatic quality upgrades run only during authorized listening, never offline."
    }

    private var filtered: [ReplayEntry] {
        let needle = query.trimmingCharacters(in: .whitespaces)
        return replay.entries.filter {
            (filter.isEmpty || $0.model == filter) &&
            (needle.isEmpty || $0.title.localizedStandardContains(needle) || $0.artist.localizedStandardContains(needle))
        }
    }

    private var usedBytes: Int64 { replay.entries.reduce(0) { $0 + $1.bytes } }

    private var usage: Double {
        let capacity = Double(replay.capacityGB) * 1_000_000_000
        return capacity > 0 ? min(1, Double(usedBytes) / capacity) : 0
    }

    private func countLabel(_ count: Int) -> String { count == 1 ? "1 song" : "\(count) songs" }

    private var songCount: String {
        let versions = replay.entries.count
        return "\(countLabel(replay.songCount())) · \(versions) \(versions == 1 ? "version" : "versions")"
    }

    /// The standard choices, plus the stored value if it isn't one of them, so the picker never shows blank.
    private static func options(_ standard: [Int], including current: Int) -> [Int] {
        standard.contains(current) ? standard : (standard + [current]).sorted { ($0 == 0 ? .max : $0) < ($1 == 0 ? .max : $1) }
    }

    static func bytes(_ count: Int64) -> String { count.formatted(.byteCount(style: .file)) }

    private static func duration(_ seconds: Double) -> String {
        guard seconds >= 60 else { return "\(Int(seconds.rounded())) s" }
        return Duration.seconds(seconds).formatted(.units(allowed: [.hours, .minutes], width: .abbreviated))
    }
}

// MARK: - Sources

/// The two services Instant Replay supports, keyed by the bundle identifiers `ReplayEntry.source` uses.
enum ReplaySource: String {
    case music = "com.apple.Music"
    case spotify = "com.spotify.client"
    case local = "local"

    var name: String {
        switch self {
        case .music: "Apple Music"
        case .spotify: "Spotify"
        case .local: "Local file"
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

private struct EntryRow: View {
    let entry: ReplayEntry
    let playing: Bool
    let pin: () -> Void
    let remove: () -> Void

    private var isServiceEntry: Bool {
        entry.source == ReplaySource.music.rawValue || entry.source == ReplaySource.spotify.rawValue
    }

    var body: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    if playing {
                        Image(systemName: "speaker.wave.2.fill")
                            .foregroundStyle(Palette.accent)
                            .imageScale(.small)
                            .accessibilityHidden(true)
                    }
                    Text(entry.title.isEmpty ? "Unknown Song" : entry.title)
                        .lineLimit(1)
                }
                Text(entry.artist.isEmpty ? ReplaySource.name(for: entry.source) : "\(entry.artist) · \(ReplaySource.name(for: entry.source))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Text("\(modelName(entry.model)) · \(ReplaySettings.bytes(entry.bytes))" + (entry.model == SeparationModel.roformer.rawValue ? " · \(entry.quality)" : ""))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
            .accessibilityElement(children: .combine)
            .accessibilityValue(playing ? "Playing" : "")
            Spacer(minLength: 8)
            Button(action: pin) {
                Image(systemName: entry.pinned ? "pin.fill" : "pin")
                    .foregroundStyle(entry.pinned ? AnyShapeStyle(Palette.accent) : AnyShapeStyle(.secondary))
            }
            .buttonStyle(.borderless)
            .help(entry.pinned ? "Unpin song" : (isServiceEntry ? "Pin: protect from space eviction until 7-day expiry" : "Pin: keep this song when space runs out"))
            .accessibilityLabel(entry.pinned ? "Unpin \(entry.title)" : "Pin \(entry.title)")
            .accessibilityAddTraits(entry.pinned ? .isSelected : [])
            Button(action: remove) {
                Image(systemName: "trash").foregroundStyle(.secondary)
            }
            .buttonStyle(.borderless)
            .help("Remove from Cache")
            .accessibilityLabel("Remove \(entry.title) from Cache")
        }
        .contextMenu {
            Button(entry.pinned ? "Unpin Song" : "Pin Song", action: pin)
            Button("Remove from Cache", role: .destructive, action: remove)
        }
    }
}

// MARK: - Panel indicator

/// A compact Instant Replay state for the mixer footer: Live, Syncing, Cached, Caching or Upgrading.
struct ReplayBadge: View {
    let replay: ReplayControl

    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: symbol)
                .imageScale(.small)
                .contentTransition(.symbolEffect(.replace))
            Text(replay.status)
        }
        .font(.caption2.weight(.medium))
        .foregroundStyle(replay.status == "Cached" ? AnyShapeStyle(Palette.accent) : AnyShapeStyle(.secondary))
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(.quaternary.opacity(0.5), in: .capsule)
        .fixedSize()
        .help(replay.message.isEmpty ? "Instant Replay: \(replay.status)" : replay.message)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Instant Replay")
        .accessibilityValue(replay.message.isEmpty ? replay.status : "\(replay.status). \(replay.message)")
        .animation(.default, value: replay.status)
    }

    private var symbol: String {
        switch replay.status {
        case "Cached": "bolt.fill"
        case "Caching": "record.circle"
        case "Upgrading": "arrow.up.circle"
        case "Syncing": "arrow.triangle.2.circlepath"
        default: "waveform"
        }
    }
}

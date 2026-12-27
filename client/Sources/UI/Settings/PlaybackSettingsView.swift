import AppKit
import SwiftUI

/// Settings ▸ Playback.
struct PlaybackSettingsView: View {
    @Environment(AppState.self) private var appState
    @State private var showSourceEditor = false
    @State private var showScreenshotPicker = false
    @State private var confirmForgetSources = false

    private static let countdowns = [0, 5, 10, 15, 20, 30]
    private static let seekSteps: [Double] = [5, 10, 15, 30]
    private static let skipAmounts: [Double] = [30, 60, 85, 90, 120]
    private static let qualities = [0, 2160, 1440, 1080, 720, 480, 360]

    var body: some View {
        @Bindable var preferences = appState.preferences

        Form {
            Section {
                Toggle("Play the next episode automatically", isOn: $preferences.continuousPlayback)
                Picker("Up Next countdown", selection: $preferences.nextEpisodeCountdown) {
                    ForEach(Self.countdowns, id: \.self) { seconds in
                        Text(seconds == 0 ? "Off (at the end)" : "\(seconds) seconds").tag(seconds)
                    }
                }
                .disabled(!preferences.continuousPlayback)
            } header: {
                Text("Continuous Playback")
            } footer: {
                Text("The countdown starts at the end credits when the file marks them, otherwise near the end of the episode.")
                    .foregroundStyle(.secondary)
            }

            Section("Resume") {
                Picker("When an episode has a saved position", selection: $preferences.resumeBehavior) {
                    ForEach(ResumeBehavior.allCases) { behavior in
                        Text(behavior.label).tag(behavior)
                    }
                }
                Toggle("Remember source, audio, subtitles and speed for each title", isOn: $preferences.rememberPlaybackPerTitle)
                Button("Forget Remembered Sources…") { confirmForgetSources = true }
                    .help("Every title plays from the source order in Settings again")
                Toggle("Learn which sources work for each title and try them first", isOn: $preferences.learnSourceRanking)
                    .help("Sources that played well for a title move up; ones that kept failing move down. A source you picked for a title still comes first.")
            }

            Section("Controls") {
                Picker("Seek step (← →)", selection: $preferences.seekStepSeconds) {
                    ForEach(Self.seekSteps, id: \.self) { step in
                        Text("\(Int(step)) seconds").tag(step)
                    }
                }
                Picker("Skip button (S)", selection: $preferences.manualSkipSeconds) {
                    ForEach(Self.skipAmounts, id: \.self) { amount in
                        Text("\(Int(amount)) seconds").tag(amount)
                    }
                }
                .help("Used when a file has no intro/credits chapters")
                Toggle("Show thumbnail previews on the timeline", isOn: $preferences.showScrubPreviews)
                    .help("Hovering over the timeline fetches small frames of the video over a second connection. While the video has little buffered, only where the pointer rests")
            }

            Section {
                LanguageOrderRows(languages: $preferences.preferredAudioLanguages, offersOriginal: true)
            } header: {
                Text("Audio")
            } footer: {
                Text("The first one available plays, and it comes before the quality. A source that doesn't name its language counts as original. A show's own choice (remembered per title) wins.")
                    .foregroundStyle(.secondary)
            }

            Section {
                Picker("Maximum quality", selection: $preferences.playbackMaxQuality) {
                    ForEach(Self.qualities, id: \.self) { quality in
                        Text(quality == 0 ? "Best available" : "\(quality)p").tag(quality)
                    }
                }
                LabeledContent("Source priority") {
                    HStack(spacing: 8) {
                        Text(sourceSummary(preferences))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        Button("Edit…") { showSourceEditor = true }
                    }
                }
                Toggle("Use more connections when a source is slow", isOn: $preferences.usesMoreConnections)
                    .help("Some servers limit how fast each connection is. When that is too slow for the video, CloudStream opens a few more. Servers that refuse are left at one")
                Picker("When a source keeps buffering", selection: $preferences.stallAction) {
                    ForEach(StallAction.allCases) { action in
                        Text(action.label).tag(action)
                    }
                }
            } header: {
                Text("Sources")
            } footer: {
                Text("Preferred sources play first; avoided sources are only tried when everything else fails. Downloads use the same order. A source keeps buffering when playback waits 30 seconds within two minutes, or 25 seconds at once, while the stream downloads slower than it plays. When other sources have been faster on this connection, another source plays, sooner if it proves faster while this one stands still. When the connection itself is too slow for the stream, a lower quality of it plays instead.")
                    .foregroundStyle(.secondary)
            }

            Section("Screenshots") {
                LabeledContent("Save to") {
                    HStack(spacing: 8) {
                        Text(preferences.screenshotDirectory.path)
                            .font(.callout.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Button("Choose…") { showScreenshotPicker = true }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .sheet(isPresented: $showSourceEditor) {
            SourcePriorityEditor(preferences: appState.preferences, installedProviders: appState.installedProviderKeys,
                                 extensionNames: extensionNames())
                .closesOnLock()
        }
        .confirmationDialog("Forget the source remembered for each title?", isPresented: $confirmForgetSources) {
            Button("Forget Sources", role: .destructive) { forgetRememberedSources() }
        } message: {
            Text("Titles play from the source order in Settings again. Their audio, subtitles and speed stay remembered.")
        }
        .fileImporter(isPresented: $showScreenshotPicker, allowedContentTypes: [.folder]) { result in
            if case .success(let url) = result {
                appState.preferences.screenshotDirectory = url
            }
        }
        .onLock {
            confirmForgetSources = false
            showScreenshotPicker = false
        }
    }

    private func forgetRememberedSources() {
        do { try LibraryStore.shared.forgetRememberedSources() }
        catch { appState.presentError("Couldn't forget the remembered sources: \(error.localizedDescription)") }
    }

    /// Extension name by provider ID or name, for the editor's rows.
    private func extensionNames() -> [String: String] {
        var names: [String: String] = [:]
        for plugin in appState.providers {
            for key in (plugin.providerIds ?? []) + plugin.providers where names[key] == nil { names[key] = plugin.name }
        }
        return names
    }

    private func sourceSummary(_ preferences: UserPreferences) -> String {
        let preferred = preferences.sourcePriority.count
        let avoided = preferences.avoidedSources.count
        if preferred == 0 && avoided == 0 { return "Default order" }
        return [preferred > 0 ? "\(preferred) preferred" : nil, avoided > 0 ? "\(avoided) avoided" : nil]
            .compactMap { $0 }
            .joined(separator: ", ")
    }
}

/// Drag-to-reorder source priority (Android `SourcePriorityDialog` parity).
struct SourcePriorityEditor: View {
    let preferences: UserPreferences
    /// nil while the extension list is incomplete.
    var installedProviders: Set<String>? = nil
    /// Extension name by provider ID or name.
    var extensionNames: [String: String] = [:]
    @Environment(\.dismiss) private var dismiss

    enum Bucket: String, CaseIterable, Identifiable {
        case preferred = "Preferred"
        case neutral = "Default"
        case avoided = "Avoided"
        var id: String { rawValue }
    }

    struct Row: Identifiable, Hashable {
        let key: String
        let name: String
        var detail: String? = nil
        var id: String { key }
    }

    @State private var preferred: [Row] = []
    @State private var neutral: [Row] = []
    @State private var avoided: [Row] = []
    @State private var selection: Set<String> = []
    @State private var cleanupCandidates: [SourceCleanup.Candidate] = []
    @State private var showCleanup = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Source Priority")
                .font(.title3.weight(.semibold))
            Text("Drag to reorder preferred sources. Sources appear here after they've been used once. To remove one, use its menu or press Delete; removing takes effect at once.")
                .font(.callout)
                .foregroundStyle(.secondary)

            List(selection: $selection) {
                section(.preferred, rows: $preferred, empty: "Move sources here to try them first.")
                section(.neutral, rows: $neutral, empty: "No other sources seen yet.")
                section(.avoided, rows: $avoided, empty: "Sources here are used only as a last resort.")
            }
            .listStyle(.inset(alternatesRowBackgrounds: true))
            .frame(minHeight: 320)
            .onDeleteCommand { remove(selection) }

            HStack {
                Button("Reset", role: .destructive) {
                    neutral = (preferred + neutral + avoided).sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
                    preferred = []
                    avoided = []
                }
                Button("Clean Up…") {
                    cleanupCandidates = SourceCleanup.candidates(
                        sources: preferences.knownSources,
                        ranked: Set((preferred + avoided).map(\.key)),
                        installedProviders: installedProviders,
                        now: Date())
                    showCleanup = true
                }
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Save") {
                    preferences.sourcePriority = preferred.map(\.key)
                    preferences.avoidedSources = avoided.map(\.key)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 460, height: 520)
        .onAppear(perform: load)
        .sheet(isPresented: $showCleanup) {
            SourceCleanupSheet(candidates: cleanupCandidates) { keys in remove(keys) }
                .closesOnLock()
        }
    }

    @ViewBuilder
    private func section(_ bucket: Bucket, rows: Binding<[Row]>, empty: String) -> some View {
        Section(bucket.rawValue) {
            if rows.wrappedValue.isEmpty {
                Text(empty)
                    .font(.callout)
                    .foregroundStyle(.tertiary)
            }
            ForEach(rows.wrappedValue) { row in
                HStack {
                    if bucket == .preferred, let index = rows.wrappedValue.firstIndex(of: row) {
                        Text("\(index + 1).")
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                            .frame(width: 24, alignment: .trailing)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(row.name)
                        if let detail = row.detail {
                            Text(detail)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    Menu {
                        ForEach(Bucket.allCases.filter { $0 != bucket }) { target in
                            Button("Move to \(target.rawValue)") { move(row, from: bucket, to: target) }
                        }
                        Divider()
                        Button("Remove", role: .destructive) { remove([row.key]) }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .accessibilityLabel("Move \(row.name)")
                }
            }
            .onMove { from, to in
                guard bucket == .preferred else { return }
                rows.wrappedValue.move(fromOffsets: from, toOffset: to)
            }
        }
    }

    private func move(_ row: Row, from: Bucket, to: Bucket) {
        switch from {
        case .preferred: preferred.removeAll { $0 == row }
        case .neutral: neutral.removeAll { $0 == row }
        case .avoided: avoided.removeAll { $0 == row }
        }
        switch to {
        case .preferred: preferred.append(row)
        case .neutral: neutral.append(row)
        case .avoided: avoided.append(row)
        }
    }

    private func remove(_ keys: Set<String>) {
        guard !keys.isEmpty else { return }
        preferred.removeAll { keys.contains($0.key) }
        neutral.removeAll { keys.contains($0.key) }
        avoided.removeAll { keys.contains($0.key) }
        selection.subtract(keys)
        // Applies at once, with their Preferred and Avoided entries; Cancel
        // keeps it.
        preferences.removeSources(keys)
    }

    private func load() {
        var sources: [String: KnownSource] = [:]
        for source in preferences.knownSources where sources[source.key] == nil {
            sources[source.key] = source
        }
        let used = Set(preferences.sourcePriority + preferences.avoidedSources)
        func row(_ key: String) -> Row {
            guard let source = sources[key] else { return Row(key: key, name: key) }
            return Row(key: key, name: source.displayName,
                       detail: Self.detail(for: source, ranked: used.contains(key), installed: installedProviders, names: extensionNames))
        }
        preferred = preferences.sourcePriority.map(row)
        avoided = preferences.avoidedSources.map(row)
        neutral = sources.keys.filter { !used.contains($0) }.map(row)
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    /// "From <extensions> · last used <date>"; a ranked source no installed
    /// extension offers says so.
    static func detail(for source: KnownSource, ranked: Bool, installed: Set<String>?, names: [String: String]) -> String {
        let date = source.lastSeen.formatted(date: .abbreviated, time: .omitted)
        if ranked, let installed, !source.providerIDs.isEmpty, !source.providerIDs.contains(where: installed.contains) {
            return "Not offered by any installed extension · last used \(date)"
        }
        var extensions: [String] = []
        for id in source.providerIDs {
            if let name = names[id], !extensions.contains(name) { extensions.append(name) }
        }
        guard !extensions.isEmpty else { return "Last used \(date)" }
        let shown = extensions.count > 2
            ? extensions.prefix(2).joined(separator: ", ") + " and \(extensions.count - 2) more"
            : extensions.joined(separator: ", ")
        return "From \(shown) · last used \(date)"
    }
}

/// Clean Up…: lists what goes. Default sources start ticked; Preferred and
/// Avoided ones start unticked, so a ranking is never dropped unseen.
struct SourceCleanupSheet: View {
    let candidates: [SourceCleanup.Candidate]
    let onRemove: (Set<String>) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var chosen: Set<String> = []

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Clean Up Sources")
                .font(.title3.weight(.semibold))
            if candidates.isEmpty {
                Text("Nothing to clean up. Every source was used in the last 90 days, and none comes only from uninstalled extensions.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Spacer()
            } else {
                Text("These sources come only from uninstalled extensions, or weren't used in the last 90 days. Preferred and avoided sources are removed only if you tick them.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                List(candidates) { candidate in
                    Toggle(isOn: Binding(
                        get: { chosen.contains(candidate.key) },
                        set: { isOn in
                            chosen.remove(candidate.key)
                            if isOn { chosen.insert(candidate.key) }
                        }
                    )) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(candidate.name)
                            Text(Self.reason(candidate))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .toggleStyle(.checkbox)
                }
                .frame(minHeight: 200)
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Remove") {
                    onRemove(chosen)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(chosen.isEmpty)
            }
        }
        .padding(20)
        .frame(width: 420, height: 420)
        .onAppear { chosen = SourceCleanup.defaultSelection(candidates) }
    }

    static func reason(_ candidate: SourceCleanup.Candidate) -> String {
        let reason = candidate.reason == .uninstalled ? "Only from uninstalled extensions" : "Not used in 90 days"
        return candidate.ranked ? "\(reason) · preferred or avoided" : reason
    }
}

/// Settings ▸ Subtitles.
struct SubtitleSettingsView: View {
    @Environment(AppState.self) private var appState
    private static let fonts: [String] = ["sans-serif"] + NSFontManager.shared.availableFontFamilies

    var body: some View {
        @Bindable var preferences = appState.preferences

        Form {
            Section {
                Toggle("Turn on subtitles automatically", isOn: $preferences.autoSelectSubtitles)
                LanguageOrderRows(languages: $preferences.preferredSubtitleLanguages)
            } header: {
                Text("Languages")
            } footer: {
                Text("The first language available is selected. Downloads save subtitles in the first language. A show's own choice (remembered per title) wins.")
                    .foregroundStyle(.secondary)
            }

            if SubtitleFinder.shared.isAvailable {
                OpenSubtitlesSettingsSection(preferences: preferences)
            }

            Section("Appearance") {
                LabeledContent("Font Size") {
                    HStack {
                        Slider(value: styleBinding(\.subtitleFontSize, default: SubtitleStyle.defaultFontSize), in: 28...90)
                            .frame(width: 200)
                        Text("\(Int(preferences.subtitleFontSize ?? SubtitleStyle.defaultFontSize)) pt")
                            .font(.body.monospacedDigit())
                            .frame(width: 56, alignment: .trailing)
                    }
                }
                LabeledContent("Outline Width") {
                    HStack {
                        Slider(value: styleBinding(\.subtitleOutlineWidth, default: SubtitleStyle.defaultOutlineWidth), in: 0...6)
                            .frame(width: 200)
                        Text(String(format: "%.1f pt", preferences.subtitleOutlineWidth ?? SubtitleStyle.defaultOutlineWidth))
                            .font(.body.monospacedDigit())
                            .frame(width: 56, alignment: .trailing)
                    }
                }
                LabeledContent("Shadow") {
                    HStack {
                        Slider(value: Binding(
                            get: { preferences.subtitleShadowOffset },
                            set: { preferences.subtitleShadowOffset = $0; appState.player.applySubtitleStyle() },
                        ), in: 0...4)
                        .frame(width: 200)
                        Text(String(format: "%.1f", preferences.subtitleShadowOffset))
                            .font(.body.monospacedDigit())
                            .frame(width: 56, alignment: .trailing)
                    }
                }
                LabeledContent("Vertical Position") {
                    HStack {
                        Slider(value: Binding(
                            get: { Double(preferences.subtitlePosition) },
                            set: { preferences.subtitlePosition = Int($0.rounded()); appState.player.applySubtitleStyle() },
                        ), in: 50...100)
                        .frame(width: 200)
                        Text("\(preferences.subtitlePosition)%")
                            .font(.body.monospacedDigit())
                            .frame(width: 56, alignment: .trailing)
                    }
                }
                Picker("Font", selection: Binding(
                    get: { preferences.subtitleFont ?? "sans-serif" },
                    set: { preferences.subtitleFont = $0 == "sans-serif" ? nil : $0; appState.player.applySubtitleStyle() },
                )) {
                    ForEach(Self.fonts, id: \.self) { family in
                        Text(family == "sans-serif" ? "System Default" : family).tag(family)
                    }
                }
                Toggle("Bold", isOn: Binding(
                    get: { preferences.subtitleBold },
                    set: { preferences.subtitleBold = $0; appState.player.applySubtitleStyle() },
                ))
                Picker("Text Color", selection: Binding(
                    get: { preferences.subtitleTextColor ?? SubtitleColor.white },
                    set: { preferences.subtitleTextColor = $0; appState.player.applySubtitleStyle() },
                )) {
                    ForEach(SubtitleColor.presets, id: \.color) { preset in
                        Text(preset.name).tag(preset.color)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .onChange(of: appState.preferences.preferredSubtitleLanguages) { _, languages in
            // Downloads keep reading the single legacy key.
            if let first = languages.first { appState.preferences.subtitleLanguage = first }
        }
    }

    private func styleBinding(_ keyPath: ReferenceWritableKeyPath<UserPreferences, Double?>, default fallback: Double) -> Binding<Double> {
        Binding(
            get: { appState.preferences[keyPath: keyPath] ?? fallback },
            set: {
                appState.preferences[keyPath: keyPath] = $0
                appState.player.applySubtitleStyle()
            },
        )
    }

    struct LanguageOption { let code: String; let name: String }

    static let languageOptions: [LanguageOption] = {
        let locale = Locale.current
        return Locale.LanguageCode.isoLanguageCodes
            .compactMap { code -> LanguageOption? in
                guard let alpha2 = code.identifier(.alpha2),
                      let name = locale.localizedString(forLanguageCode: alpha2) else { return nil }
                return LanguageOption(code: alpha2, name: name)
            }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }()

    static func languageName(_ code: String) -> String {
        Locale.current.localizedString(forLanguageCode: code) ?? code
    }
}

/// Languages in the user's order: move one up, remove it, add another.
private struct LanguageOrderRows: View {
    @Binding var languages: [String]
    /// "Original language" is one of them.
    var offersOriginal = false
    @State private var added = ""

    var body: some View {
        ForEach(Array(languages.enumerated()), id: \.offset) { index, code in
            HStack {
                Text("\(index + 1).").monospacedDigit().foregroundStyle(.secondary)
                Text(name(code))
                if code != SourcePreferences.originalAudio {
                    Text(code).font(.caption.monospaced()).foregroundStyle(.tertiary)
                }
                Spacer()
                Button {
                    guard index > 0 else { return }
                    languages.swapAt(index, index - 1)
                } label: { Image(systemName: "arrow.up") }
                    .buttonStyle(.borderless)
                    .disabled(index == 0)
                    .accessibilityLabel("Move \(name(code)) up")
                Button(role: .destructive) {
                    languages.remove(at: index)
                } label: { Image(systemName: "minus.circle") }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Remove \(name(code))")
            }
        }
        HStack {
            Picker("Add language", selection: $added) {
                Text("Choose…").tag("")
                if offersOriginal, !languages.contains(SourcePreferences.originalAudio) {
                    Text(name(SourcePreferences.originalAudio)).tag(SourcePreferences.originalAudio)
                }
                ForEach(SubtitleSettingsView.languageOptions, id: \.code) { option in
                    Text(option.name).tag(option.code)
                }
            }
            Button("Add") {
                guard !added.isEmpty, !languages.contains(added) else { return }
                languages.append(added)
                added = ""
            }
            .disabled(added.isEmpty)
        }
    }

    private func name(_ code: String) -> String {
        code == SourcePreferences.originalAudio ? "Original language" : SubtitleSettingsView.languageName(code)
    }
}

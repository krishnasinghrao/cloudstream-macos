import AppKit
import SwiftUI

/// Opens "Find Subtitles…" as a sheet on the window it was asked for from: a
/// menu item has no view of its own to present one.
@MainActor
enum FindSubtitlesWindow {
    private static var sheet: NSWindow?

    static func present(for player: PlayerViewModel) {
        guard let session = player.session, let parent = PlayerWindowController.shared.sheetParent else { return }
        player.isInteractingWithHUD = true
        present(FindSubtitlesModel(target: SubtitleTarget(session)) { [weak player] file, target in
            player.map { SubtitleFinder.attach(file, to: $0, for: target) } ?? false
        }, on: parent) { [weak player] in player?.isInteractingWithHUD = false }
    }

    static func present(for record: DownloadRecord) {
        guard let parent = NSApp.keyWindow ?? NSApp.mainWindow else { return }
        present(FindSubtitlesModel(target: SubtitleTarget(record)), on: parent)
    }

    private static func present(_ model: FindSubtitlesModel, on parent: NSWindow, onEnd: @escaping @MainActor () -> Void = {}) {
        dismiss()
        guard parent.attachedSheet == nil, !AppLock.shared.isLocked else { return onEnd() }
        let window = NSWindow(contentViewController: NSHostingController(rootView: FindSubtitlesView(model: model, onClose: { dismiss() })))
        window.styleMask = [.titled]
        window.title = "Find Subtitles"
        // Quitting, logging out and an update's restart don't wait for it.
        window.preventsApplicationTerminationWhenModal = false
        sheet = window
        parent.beginSheet(window) { _ in
            model.stop()
            onEnd()
        }
    }

    /// Also called when the player closes: a window with a sheet can't.
    static func dismiss() {
        guard let window = sheet else { return }
        sheet = nil
        window.sheetParent?.endSheet(window)
    }
}

/// One search window: what is searched for, what was found, what was taken.
@MainActor
@Observable
final class FindSubtitlesModel {
    enum State: Equatable {
        case searching
        case found
        case failed(String)
    }

    let target: SubtitleTarget
    var title: String
    var season: String
    var episode: String
    /// Every language instead of the user's own.
    var allLanguages = false
    private(set) var state: State = .searching
    private(set) var results: [FoundSubtitle] = []
    /// The one being fetched.
    private(set) var fetching: Int?
    private(set) var taken: Set<Int> = []
    /// Why the last fetch failed.
    private(set) var problem: String?

    private let finder: SubtitleFinder
    private let languages: [String]
    /// Puts the file into the player; nil for the Downloads list, where it only goes beside the video.
    private let attach: ((URL, SubtitleTarget) -> Bool)?
    @ObservationIgnored private var search: Task<Void, Never>?
    @ObservationIgnored private var fetch: Task<Void, Never>?

    init(target: SubtitleTarget, finder: SubtitleFinder = .shared, languages: [String] = UserPreferences.shared.preferredSubtitleLanguages,
         attach: ((URL, SubtitleTarget) -> Bool)? = nil) {
        self.target = target
        self.finder = finder
        self.languages = languages
        self.attach = attach
        title = target.query.title
        season = target.query.season.map(String.init) ?? (target.query.isSeries ? "1" : "")
        episode = target.query.episode.map(String.init) ?? ""
    }

    /// The IDs belong to the title as it was; a name the user typed is searched as a name.
    var query: SubtitleQuery {
        var query = target.query
        let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if name != target.query.title {
            query.title = name
            query.imdbID = nil
            query.tmdbID = nil
            query.year = nil
        }
        if query.isSeries {
            query.season = Int(season.trimmingCharacters(in: .whitespaces))
            query.episode = Int(episode.trimmingCharacters(in: .whitespaces))
        }
        return query
    }

    var canSearch: Bool { !query.title.isEmpty && (!query.isSeries || query.episode != nil) }
    var isSaving: Bool { attach == nil }

    func startSearch() {
        guard canSearch else { return }
        search?.cancel()
        state = .searching
        problem = nil
        let (query, languages) = (query, allLanguages ? [] : languages)
        search = Task {
            do {
                let result = try await finder.search(query, languages: languages, source: target.source)
                guard !Task.isCancelled else { return }
                results = result.found
                state = .found
            } catch {
                guard !Task.isCancelled else { return }
                results = []
                state = .failed(error.localizedDescription)
            }
        }
    }

    func take(_ subtitle: FoundSubtitle) {
        guard fetching == nil else { return }
        fetching = subtitle.fileID
        problem = nil
        fetch = Task {
            defer { fetching = nil }
            do {
                let file = try await finder.fetch(subtitle, for: target)
                if let attach, !attach(file, target) {
                    problem = "Another video is playing now. The subtitles are saved for \(target.label)."
                    return
                }
                taken.insert(subtitle.fileID)
            } catch is CancellationError {
            } catch {
                problem = error.localizedDescription
            }
        }
    }

    /// A search ends with its window. A file already asked for still arrives:
    /// it has used up a download.
    func stop() { search?.cancel() }
}

struct FindSubtitlesView: View {
    @State var model: FindSubtitlesModel
    let onClose: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Find Subtitles").font(.title3.weight(.semibold))
                Text(model.target.label).font(.callout).foregroundStyle(.secondary).lineLimit(1)
            }
            searchBar
            results.frame(maxWidth: .infinity, maxHeight: .infinity)
            if let problem = model.problem {
                Label(problem, systemImage: "exclamationmark.triangle.fill")
                    .font(.callout)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            footer
        }
        .padding(20)
        .frame(width: 600, height: 480)
        .onAppear { model.startSearch() }
        // The lock covers the window behind this one, not a sheet on it.
        .onChange(of: AppLock.shared.isLocked) { _, locked in if locked { onClose() } }
    }

    private var searchBar: some View {
        HStack(spacing: 8) {
            TextField("Title", text: $model.title)
                .onSubmit { model.startSearch() }
            if model.target.query.isSeries {
                TextField("Season", text: $model.season).frame(width: 56)
                    .onSubmit { model.startSearch() }
                    .help("Season")
                    .accessibilityLabel("Season")
                TextField("Episode", text: $model.episode).frame(width: 56)
                    .onSubmit { model.startSearch() }
                    .help("Episode")
                    .accessibilityLabel("Episode")
            }
            Picker("Languages", selection: $model.allLanguages) {
                Text("My Languages").tag(false)
                Text("All Languages").tag(true)
            }
            .labelsHidden()
            .fixedSize()
            .help("Your languages are set under Settings ▸ Subtitles")
            .onChange(of: model.allLanguages) { model.startSearch() }
            Button("Search") { model.startSearch() }
                .disabled(!model.canSearch)
        }
        .textFieldStyle(.roundedBorder)
    }

    @ViewBuilder
    private var results: some View {
        switch model.state {
        case .searching:
            ProgressView("Searching…").controlSize(.small)
        case let .failed(message):
            ContentUnavailableView {
                Label("No Answer", systemImage: "wifi.exclamationmark")
            } description: {
                Text(message)
            } actions: {
                Button("Try Again") { model.startSearch() }
            }
        case .found where model.results.isEmpty:
            ContentUnavailableView("No Subtitles Found", systemImage: "captions.bubble",
                                   description: Text(model.allLanguages ? "Try another spelling of the title." : "Try another spelling of the title, or all languages."))
        case .found:
            List(model.results) { subtitle in
                row(subtitle)
            }
            .listStyle(.inset(alternatesRowBackgrounds: true))
        }
    }

    private func row(_ subtitle: FoundSubtitle) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(subtitle.release).lineLimit(1).truncationMode(.middle).help(subtitle.release)
                Text(Self.details(subtitle)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 8)
            if model.fetching == subtitle.fileID {
                ProgressView().controlSize(.small)
            } else if model.taken.contains(subtitle.fileID) {
                Label(model.isSaving ? "Saved" : "In Use", systemImage: "checkmark").foregroundStyle(.secondary)
            } else {
                Button(model.isSaving ? "Save" : "Use") { model.take(subtitle) }
                    .disabled(model.fetching != nil)
                    .help(model.isSaving ? "Save these subtitles beside the video" : "Turn on these subtitles")
                    .accessibilityLabel("\(model.isSaving ? "Save" : "Use") \(subtitle.release), \(Self.details(subtitle))")
            }
        }
        .padding(.vertical, 2)
    }

    static func details(_ subtitle: FoundSubtitle) -> String {
        var parts = [SubtitleLanguage.name(subtitle.language)]
        if subtitle.isMachineMade { parts.append("Translated by a machine") }
        if subtitle.isForeignPartsOnly { parts.append("Foreign lines only") }
        if subtitle.isHearingImpaired { parts.append("For the hard of hearing") }
        if subtitle.isTrusted { parts.append("Trusted") }
        parts.append(subtitle.downloads == 1 ? "1 download" : "\(subtitle.downloads.formatted()) downloads")
        return parts.joined(separator: " · ")
    }

    private var footer: some View {
        HStack(spacing: 8) {
            OpenSubtitlesCredit()
            if let left = SubtitleFinder.shared.allowance, left.resetsAt.map({ $0 > Date() }) ?? true {
                Text("·").foregroundStyle(.tertiary)
                Text(left.remaining == 1 ? "1 download left today" : "\(left.remaining) downloads left today")
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button("Done") { onClose() }
                .keyboardShortcut(.cancelAction)
        }
        .font(.callout)
    }
}

/// The credit OpenSubtitles asks for wherever its subtitles are searched or picked.
struct OpenSubtitlesCredit: View {
    var body: some View {
        HStack(spacing: 4) {
            Text("Subtitles provided by").foregroundStyle(.secondary)
            Link("OpenSubtitles.com", destination: OpenSubtitlesClient.website)
        }
    }
}

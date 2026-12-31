import AppKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Request and menu items

/// The Change Poster sheet over a window, for one title (ADR-0025).
struct PosterEditorRequest: Identifiable {
    let id = UUID()
    let details: DetailsDto
}

/// "Change Poster…" and, once one is chosen, "Use Default Poster": in every
/// right-click menu that shows a title's poster.
struct ChangePosterMenuItems: View {
    let details: DetailsDto
    @Environment(WindowSession.self) private var windowSession
    @Environment(AppState.self) private var appState

    var body: some View {
        let store = LibraryStore.shared
        let locked = AppLock.shared.isLocked
        Button("Change Poster…") { windowSession.posterEditor = PosterEditorRequest(details: details) }
            .disabled(locked)
        if store.customPoster(for: details) != nil {
            Button("Use Default Poster") {
                do { try store.resetCustomPoster(for: details) }
                catch { appState.presentError("Couldn’t put back the poster of \(details.name): \(error.localizedDescription)") }
            }
            .disabled(locked)
        }
    }
}

extension View {
    /// The Change Poster sheet for one window.
    func posterEditing(_ windowSession: WindowSession) -> some View {
        modifier(PosterEditing(windowSession: windowSession))
    }
}

private struct PosterEditing: ViewModifier {
    @Bindable var windowSession: WindowSession

    func body(content: Content) -> some View {
        content
            .sheet(item: $windowSession.posterEditor) { request in
                // Applied outside the window's own environment modifier.
                ChangePosterSheet(details: request.details)
                    .environment(windowSession)
            }
    }
}

// MARK: - Picked image

/// An image picked as the new poster, read and ready to keep.
struct PosterCandidate: Equatable {
    let data: Data
    /// Pixel size, orientation applied.
    let size: CGSize
    /// Where it came from, when that was a web address.
    let sourceURL: String?

    var isPosterShaped: Bool {
        CustomPosterPolicy.isPosterShaped(width: Int(size.width), height: Int(size.height))
    }

    init?(data: Data, sourceURL: String?) {
        guard let size = BoundedImageDecoder.pixelSize(of: data) else { return nil }
        self.data = data
        self.size = size
        self.sourceURL = sourceURL
    }
}

// MARK: - Sheet

struct ChangePosterSheet: View {
    let details: DetailsDto
    @Environment(\.dismiss) private var dismiss
    @Environment(AppState.self) private var appState

    enum Source: String, CaseIterable, Identifiable {
        case tmdb = "TMDB"
        case sources = "Sources"
        case gallery = "Gallery"
        var id: String { rawValue }
    }

    @State private var source: Source = .tmdb
    @State private var tmdbOptions: [TMDbPosterOption] = []
    @State private var tmdbState: LoadState = .idle
    /// Raised by Try Again; each value asks TMDb once.
    @State private var tmdbAttempt = 0
    @State private var language: LanguageFilter = .all
    @State private var link = ""
    @State private var candidate: PosterCandidate?
    @State private var crop = PosterCrop()
    @State private var loadingChoice = false
    @State private var saving = false
    @State private var failure: String?
    @State private var dropTargeted = false
    /// The profile the sheet was opened in; the poster never lands in another one.
    @State private var owner: LibraryStore.ProfileOperationContext?

    enum LoadState: Equatable {
        case idle, loading, loaded
        /// `canRetry`: a later try may succeed (no answer, or TMDb busy).
        case unavailable(String, canRetry: Bool = false)
    }

    enum LanguageFilter: Hashable {
        case all
        case language(String?)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            if let candidate {
                PosterReview(candidate: candidate, crop: $crop)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Picker("Source", selection: $source) {
                    ForEach(Source.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                Group {
                    switch source {
                    case .tmdb: tmdbGrid
                    case .sources: sourcesGrid
                    case .gallery: galleryGrid
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                otherWays
            }
            if let failure {
                Text(failure)
                    .font(.callout)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            footer
        }
        .padding(20)
        .frame(width: 720, height: 640)
        .overlay {
            if loadingChoice || saving {
                ProgressView().controlSize(.large)
            }
        }
        .overlay {
            if dropTargeted {
                RoundedRectangle(cornerRadius: 12).stroke(Color.accentColor, lineWidth: 3).padding(4)
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            guard candidate == nil, !loadingChoice, let url = urls.first else { return false }
            return acceptDrop(url)
        } isTargeted: { dropTargeted = $0 }
        .task(id: tmdbAttempt) { await loadTMDb() }
        .onAppear { owner = try? LibraryStore.shared.captureProfileOperation() }
        .closesOnLock()
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("Change Poster").font(.title2.weight(.semibold))
            Text(candidate == nil ? "Choose a poster for \(details.name)." :
                    (candidate?.isPosterShaped == true ? "This is how \(details.name) will look."
                     : "Drag the image and use the slider to choose the part to keep."))
                .foregroundStyle(.secondary)
        }
    }

    private var footer: some View {
        HStack {
            if candidate != nil {
                Button("Back") {
                    candidate = nil
                    failure = nil
                }
                .disabled(saving)
            }
            Spacer()
            Button("Cancel", role: .cancel) { dismiss() }
                .keyboardShortcut(.cancelAction)
            Button("Use Poster") { Task { await save() } }
                .keyboardShortcut(.defaultAction)
                .disabled(candidate == nil || saving || AppLock.shared.isLocked)
        }
    }

    // MARK: Ways to pick

    private var otherWays: some View {
        HStack(spacing: 10) {
            Button("Choose File…", action: chooseFile)
            Button("Paste", action: paste)
            TextField("Or paste an image link", text: $link)
                .textFieldStyle(.roundedBorder)
                .onSubmit(useLink)
            Button("Use Link", action: useLink)
                .disabled(CustomPosterPolicy.webImageURL(link) == nil)
        }
        .disabled(loadingChoice)
    }

    private let columns = [GridItem(.adaptive(minimum: 116, maximum: 150), spacing: 14)]

    private func posterGrid<Item: Identifiable>(_ items: [Item], url: @escaping (Item) -> String,
                                                headers: [String: String]? = nil,
                                                choose: @escaping (Item) -> Void) -> some View {
        ScrollView {
            LazyVGrid(columns: columns, spacing: 14) {
                ForEach(items) { item in
                    Button { choose(item) } label: {
                        PosterImage(url: url(item), headers: headers)
                            .aspectRatio(CustomPosterPolicy.ratio, contentMode: .fit)
                            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Use this poster")
                }
            }
            .padding(2)
        }
    }

    @ViewBuilder
    private var tmdbGrid: some View {
        switch tmdbState {
        case .idle, .loading:
            ProgressView("Looking on TMDB…").frame(maxWidth: .infinity, maxHeight: .infinity)
        case let .unavailable(message, canRetry):
            ContentUnavailableView {
                Label("No TMDB Posters", systemImage: "photo.on.rectangle")
            } description: {
                Text(message)
            } actions: {
                if canRetry {
                    Button("Try Again") {
                        tmdbState = .idle
                        tmdbAttempt += 1
                    }
                }
            }
        case .loaded:
            VStack(alignment: .leading, spacing: 8) {
                let languages = TMDbPosterOption.languages(in: tmdbOptions)
                if languages.count > 1 {
                    Picker("Language", selection: $language) {
                        Text("All Languages (\(tmdbOptions.count))").tag(LanguageFilter.all)
                        ForEach(languages, id: \.self) { code in
                            Text("\(Self.languageName(code)) (\(tmdbOptions.filter { $0.language == code }.count))")
                                .tag(LanguageFilter.language(code))
                        }
                    }
                    .fixedSize()
                }
                posterGrid(filteredTMDb, url: { $0.previewURL }) { option in
                    choose(remote: [option.originalURL, "https://image.tmdb.org/t/p/w780" + option.path], headers: nil,
                           source: option.originalURL)
                }
            }
        }
    }

    private var filteredTMDb: [TMDbPosterOption] {
        switch language {
        case .all: tmdbOptions
        case .language(let code): tmdbOptions.filter { $0.language == code }
        }
    }

    static func languageName(_ code: String?) -> String {
        guard let code else { return "No Text" }
        return Locale.current.localizedString(forLanguageCode: code) ?? code.uppercased()
    }

    private struct Artwork: Identifiable {
        let url: String
        var id: String { url }
    }

    @ViewBuilder
    private var sourcesGrid: some View {
        let artwork = LibraryStore.shared.sourceArtwork(for: details).map(Artwork.init)
        if artwork.isEmpty {
            ContentUnavailableView("No Other Artwork", systemImage: "photo",
                                   description: Text("The sources of this title have no posters of their own."))
        } else {
            posterGrid(artwork, url: { $0.url }, headers: details.posterHeaders) { item in
                let headers = details.posterHeaders ?? [:]
                // An address that needs the provider's headers can't be fetched
                // again elsewhere, so a backup carries a copy instead.
                choose(remote: GalleryPolicy.posterCandidates(item.url), headers: details.posterHeaders,
                       source: headers.isEmpty ? item.url : nil)
            }
        }
    }

    @ViewBuilder
    private var galleryGrid: some View {
        let store = LibraryStore.shared
        let stills = store.readForDisplay(or: [], { try store.galleryStills(in: .all) })
        if stills.isEmpty {
            ContentUnavailableView("No Stills Yet", systemImage: "photo.on.rectangle.angled",
                                   description: Text("Stills you save in the Gallery can be used as posters."))
        } else {
            // This title's stills first.
            let ordered = stills.filter { $0.providerURL == details.url } + stills.filter { $0.providerURL != details.url }
            ScrollView {
                LazyVGrid(columns: columns, spacing: 14) {
                    ForEach(ordered) { still in
                        Button { chooseStill(still.id) } label: {
                            StillImage(stillID: still.id, thumbnail: true)
                                .aspectRatio(CustomPosterPolicy.ratio, contentMode: .fit)
                                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help(still.title)
                    }
                }
                .padding(2)
            }
        }
    }

    // MARK: Loading choices

    private func loadTMDb() async {
        guard tmdbState == .idle else { return }
        tmdbState = .loading
        let client = TMDbMetadataClient.live
        guard client.isEnabled else {
            tmdbState = .unavailable("This build of CloudStream can’t reach TMDB. Use another source, a file or a link.")
            return
        }
        guard let query = LibraryStore.shared.posterQuery(for: details) else {
            tmdbState = .unavailable("TMDB lists only films and TV shows.")
            return
        }
        do {
            let options = try await client.posters(query)
            tmdbOptions = options
            tmdbState = options.isEmpty
                ? .unavailable("TMDB has no posters it can match to this title for certain.") : .loaded
        } catch is CancellationError {
            // The next appearance or Try Again asks again.
            tmdbState = .idle
        } catch {
            tmdbState = Self.tmdbFailureState(error)
        }
    }

    /// What the TMDb tab says when the posters couldn't be listed.
    static func tmdbFailureState(_ error: Error) -> LoadState {
        switch error as? TMDbLookupError {
        case .unreachable?:
            .unavailable("TMDB didn’t answer. Some internet providers block TMDB; another network or a VPN usually helps. "
                         + "You can also use another source, a file or a link.", canRetry: true)
        case .rateLimited?:
            .unavailable("TMDB is busy. Try again in a minute.", canRetry: true)
        case .unauthorized?:
            .unavailable("TMDB refused this build’s key. Use another source, a file or a link.")
        default:
            .unavailable("TMDB couldn’t be reached. Check your connection and try again later.", canRetry: true)
        }
    }

    private func choose(remote candidates: [String], headers: [String: String]?, source: String?) {
        load {
            let data = try await GalleryTransferService.fetchPoster(candidates, headers: headers)
            return PosterCandidate(data: data, sourceURL: source)
        }
    }

    private func chooseStill(_ id: String) {
        let url = LibraryStore.shared.stillImageURL(id: id)
        load {
            let data = try await Task.detached(priority: .userInitiated) { try Data(contentsOf: url) }.value
            return PosterCandidate(data: data, sourceURL: nil)
        }
    }

    private func chooseFile() {
        let panel = NSOpenPanel()
        panel.title = "Choose a Poster"
        panel.prompt = "Choose"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.image]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        loadFile(url)
    }

    private func loadFile(_ url: URL) {
        load {
            let data = try await Task.detached(priority: .userInitiated) { () throws -> Data in
                let size = (try url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                guard size <= BoundedHTTPResource.imageBytes else { throw LibraryStore.CustomPosterError.imageUnreadable }
                return try Data(contentsOf: url)
            }.value
            return PosterCandidate(data: data, sourceURL: nil)
        }
    }

    /// An image on the clipboard, or a link to one.
    private func paste() {
        let pasteboard = NSPasteboard.general
        if let fileURL = (pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL])?.first {
            loadFile(fileURL)
        } else if let data = pasteboard.data(forType: .png) ?? pasteboard.data(forType: .tiff) {
            load {
                let png = await Task.detached(priority: .userInitiated) { Self.pngData(from: data) }.value
                return png.flatMap { PosterCandidate(data: $0, sourceURL: nil) }
            }
        } else if let text = pasteboard.string(forType: .string), CustomPosterPolicy.webImageURL(text) != nil {
            link = text.trimmingCharacters(in: .whitespacesAndNewlines)
            useLink()
        } else {
            failure = "The clipboard has no image or image link."
        }
    }

    private func useLink() {
        guard let url = CustomPosterPolicy.webImageURL(link) else { return }
        choose(remote: [url.absoluteString], headers: nil, source: url.absoluteString)
    }

    /// An image file from the Finder, or an image dragged from a browser.
    private func acceptDrop(_ url: URL) -> Bool {
        if url.isFileURL {
            loadFile(url)
            return true
        }
        guard let web = CustomPosterPolicy.webImageURL(url.absoluteString) else { return false }
        choose(remote: [web.absoluteString], headers: nil, source: web.absoluteString)
        return true
    }

    nonisolated private static func pngData(from data: Data) -> Data? {
        guard let rep = NSBitmapImageRep(data: data) else { return nil }
        return rep.representation(using: .png, properties: [:])
    }

    private func load(_ read: @escaping @MainActor () async throws -> PosterCandidate?) {
        guard !loadingChoice else { return }
        loadingChoice = true
        failure = nil
        Task {
            defer { loadingChoice = false }
            do {
                guard let picked = try await read() else {
                    failure = "That image couldn’t be read."
                    return
                }
                crop = PosterCrop()
                candidate = picked
            } catch is CancellationError {
                return
            } catch {
                failure = "That image couldn’t be loaded. Check the link or your connection and try again."
            }
        }
    }

    // MARK: Saving

    private func save() async {
        guard let candidate, !saving, !AppLock.shared.isLocked else { return }
        let store = LibraryStore.shared
        guard let owner, store.owns(owner) else {
            failure = "The library isn’t available right now."
            return
        }
        saving = true
        defer { saving = false }
        let rect = candidate.isPosterShaped ? nil : crop.rect(imageWidth: candidate.size.width, imageHeight: candidate.size.height)
        do {
            try await store.setCustomPoster(candidate.data, crop: rect, sourceURL: candidate.sourceURL, for: details, owner: owner)
            appState.presentNotice("New poster for \(details.name)")
            dismiss()
        } catch is CancellationError {
            dismiss()
        } catch {
            failure = "Couldn’t keep the poster: \(error.localizedDescription)"
        }
    }
}

// MARK: - Review and crop

/// The picked image in the 2:3 frame cards use. A poster-shaped image is
/// shown whole; any other is cropped by dragging and zooming.
private struct PosterReview: View {
    let candidate: PosterCandidate
    @Binding var crop: PosterCrop
    @State private var image: NSImage?
    @State private var dragStart: PosterCrop?

    var body: some View {
        HStack(alignment: .center, spacing: 24) {
            GeometryReader { proxy in
                let frame = Self.frameSize(in: proxy.size)
                ZStack {
                    Color.cardSurface
                    if let image {
                        if candidate.isPosterShaped {
                            Image(nsImage: image).resizable().aspectRatio(contentMode: .fill)
                        } else {
                            cropped(image, frame: frame)
                        }
                    } else {
                        ProgressView()
                    }
                }
                .frame(width: frame.width, height: frame.height)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .shadow(color: .black.opacity(0.3), radius: 12, y: 6)
                .gesture(drag(frame: frame))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            if !candidate.isPosterShaped {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Zoom").font(.headline)
                    Slider(value: Binding(get: { crop.zoom }, set: { zoom in
                        crop = PosterCrop(center: crop.center, zoom: zoom)
                            .clamped(imageWidth: candidate.size.width, imageHeight: candidate.size.height)
                    }), in: 1...PosterCrop.maxZoom)
                    .frame(width: 180)
                    Button("Reset") { crop = PosterCrop() }
                    Text("\(Int(candidate.size.width)) × \(Int(candidate.size.height)) image")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .task(id: candidate.data) {
            let data = candidate.data
            image = await Task.detached(priority: .userInitiated) {
                BoundedImageDecoder.decode(data, maxDimension: 1600)?.image
            }.value
        }
    }

    private static func frameSize(in size: CGSize) -> CGSize {
        let height = max(100, min(size.height, size.width / CustomPosterPolicy.ratio))
        return CGSize(width: height * CustomPosterPolicy.ratio, height: height)
    }

    /// The whole image scaled and moved so the crop fills the frame.
    private func cropped(_ image: NSImage, frame: CGSize) -> some View {
        let rect = crop.rect(imageWidth: candidate.size.width, imageHeight: candidate.size.height)
        let scaledWidth = frame.width / rect.width
        let scaledHeight = frame.height / rect.height
        return Image(nsImage: image)
            .resizable()
            .frame(width: scaledWidth, height: scaledHeight)
            .offset(x: (0.5 - rect.midX) * scaledWidth, y: (0.5 - rect.midY) * scaledHeight)
            .frame(width: frame.width, height: frame.height)
    }

    private func drag(frame: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 1)
            .onChanged { value in
                guard !candidate.isPosterShaped else { return }
                let start = dragStart ?? crop
                if dragStart == nil { dragStart = start }
                crop = start.dragged(by: value.translation, previewSize: frame,
                                     imageWidth: candidate.size.width, imageHeight: candidate.size.height)
            }
            .onEnded { _ in dragStart = nil }
    }
}

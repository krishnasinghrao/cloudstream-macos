import AppKit
import SwiftUI

/// A still shown large (ADR-0024): over its window, or on the whole screen
/// in its own window with no title bar (`presented`). The arrow keys step
/// through the stills in the order the gallery showed them, ⌘+ ⌘- ⌘0, a
/// pinch or a double-click zoom, and the details sit in a panel beside it.
struct StillViewer: View {
    /// True in the full-screen presentation window.
    var presented = false
    @Environment(WindowSession.self) private var windowSession
    @Environment(AppState.self) private var appState
    @AppStorage("galleryViewerShowsInfo") private var showsInfo = true
    /// On the full screen the panel stays hidden unless asked for with I.
    @State private var showsInfoPresented = false
    @State private var chromeVisible = true
    @State private var activity = 0
    @State private var pointerOnChrome = false
    @State private var confirmDelete: GalleryStillSummary?
    @State private var zoom = StillZoom()
    @State private var loaded: LoadedStill?
    @FocusState private var stageFocused: Bool

    private struct LoadedStill {
        let id: String
        let image: NSImage
    }

    /// The bar's own height, under any title bar the window shows.
    static let barHeight: CGFloat = 56

    var body: some View {
        let _ = LibraryStore.shared.galleryVersion
        let store = LibraryStore.shared
        let openID = windowSession.openStill?.id
        let still = openID.flatMap { id in store.readForDisplay(or: nil, { try store.galleryStill(id: id) }) }
        GeometryReader { proxy in
            // In a window, whatever the title bar takes stays clear: AppKit
            // keeps clicks there for itself.
            let topInset = presented ? 0 : proxy.safeAreaInsets.top
            ZStack {
                Color.black
                if let still {
                    HStack(spacing: 0) {
                        stage(still, topInset: topInset)
                        if panelVisible {
                            StillInfoPanel(still: still, boardID: windowSession.stillBoardID, topInset: topInset,
                                           canMakeBoards: !presented,
                                           onPlay: { play(still) }, onDelete: { confirmDelete = still }, onClose: close)
                                .frame(width: 320)
                                .transition(.move(edge: .trailing))
                        }
                    }
                    .animation(.easeInOut(duration: 0.2), value: panelVisible)
                    .task(id: still.id) { await prepare(still) }
                }
            }
        }
        .ignoresSafeArea()
        .environment(\.colorScheme, .dark)
        .onExitCommand(perform: escape)
        .onAppear { stageFocused = true }
        .onChange(of: openID == nil) { _, closed in
            // Closed from elsewhere (another screen, a lock): the full
            // screen goes too.
            if closed, presented { StillPresentationController.shared.dismiss() }
        }
        .onChange(of: openID != nil && still == nil) { _, gone in if gone { close() } }
        .onChange(of: ProfileStore.shared.activeID) { close() }
        .onLock {
            confirmDelete = nil
            close()
        }
        .confirmationDialog(confirmDelete.map { "Delete this still from \($0.title)?" } ?? "",
                            isPresented: Binding(get: { confirmDelete != nil }, set: { if !$0 { confirmDelete = nil } })) {
            Button("Delete Still", role: .destructive) {
                if let still = confirmDelete { delete(still) }
            }
        } message: {
            Text("The image is removed from the gallery and every board.")
        }
    }

    private var panelVisible: Bool {
        presented ? showsInfoPresented : showsInfo
    }

    /// The bar fades only on the full screen, where the still has the screen.
    private var chromeShown: Bool { !presented || chromeVisible }

    // MARK: - Stage

    private func stage(_ still: GalleryStillSummary, topInset: CGFloat) -> some View {
        let position = windowSession.stillSequence.firstIndex(of: still.id)
        let count = windowSession.stillSequence.count
        let image = loaded?.id == still.id ? loaded?.image : nil
        return ZStack(alignment: .top) {
            ZoomableStillView(stillID: still.id, image: image ?? cachedImage(still), pixelSize: pixelSize(still, image),
                              zoom: zoom, onClick: { stageFocused = true }, onActivity: noteActivity)
                .accessibilityLabel(still.caption)
                // In a window the still sits below the bar; on the full
                // screen it takes everything and the bar fades over it.
                .padding(presented
                         ? EdgeInsets()
                         : EdgeInsets(top: topInset + Self.barHeight, leading: 20, bottom: 36, trailing: 20))

            topBar(still, topInset: topInset)
                .opacity(chromeShown ? 1 : 0)
                .allowsHitTesting(chromeShown)

            if let position, count > 1 {
                Text("\(position + 1) of \(count)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(.ultraThinMaterial, in: Capsule())
                    .padding(.bottom, 10)
                    .frame(maxHeight: .infinity, alignment: .bottom)
                    .opacity(chromeShown ? 1 : 0)
                    .allowsHitTesting(false)
            }

            HStack {
                stepButton("chevron.left", label: "Previous Still", enabled: neighbour(of: still.id, by: -1) != nil) {
                    step(by: -1)
                }
                Spacer()
                stepButton("chevron.right", label: "Next Still", enabled: neighbour(of: still.id, by: 1) != nil) {
                    step(by: 1)
                }
            }
            .padding(.horizontal, 14)
            .frame(maxHeight: .infinity)
            .opacity(chromeShown ? 1 : 0)
            .allowsHitTesting(chromeShown)
        }
        .contentShape(Rectangle())
        .focusable()
        .focusEffectDisabled()
        .focused($stageFocused)
        .defaultFocus($stageFocused, true)
        .onKeyPress(.leftArrow) { step(by: -1); return .handled }
        .onKeyPress(.rightArrow) { step(by: 1); return .handled }
        .onKeyPress(.escape) { escape(); return .handled }
        .onKeyPress(characters: CharacterSet(charactersIn: "fFiI")) { press in
            guard press.modifiers.isEmpty || press.modifiers == .shift else { return .ignored }
            if press.characters.lowercased() == "f" { toggleFullScreen() } else { toggleInfo() }
            return .handled
        }
        .onContinuousHover { phase in
            if case .active = phase { noteActivity() }
        }
        .task(id: activity) {
            guard presented else { return }
            try? await Task.sleep(for: .seconds(2.5))
            guard !Task.isCancelled, !pointerOnChrome else { return }
            withAnimation(.easeInOut(duration: 0.4)) { chromeVisible = false }
        }
    }

    private func noteActivity() {
        if !chromeVisible { withAnimation(.easeOut(duration: 0.15)) { chromeVisible = true } }
        activity &+= 1
    }

    private func topBar(_ still: GalleryStillSummary, topInset: CGFloat) -> some View {
        HStack(alignment: .center, spacing: 12) {
            Button("Back", systemImage: "chevron.backward", action: close)
                .help("Back to the Gallery")
            VStack(alignment: .leading, spacing: 2) {
                Text(still.caption).font(.headline).lineLimit(1)
                Text(momentLine(still)).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
            }
            .layoutPriority(-1)
            Spacer(minLength: 16)
            zoomControls
            if still.canPlayFromHere {
                Button("Play from Here", systemImage: "play.fill") { play(still) }
                    .buttonStyle(ViewerButtonStyle(kind: .prominent))
            }
            Button("Details", systemImage: "info.circle", action: toggleInfo)
                .labelStyle(.iconOnly)
                .buttonStyle(ViewerButtonStyle(kind: .icon, selected: panelVisible))
                .help(panelVisible ? "Hide Details (I)" : "Show Details (I)")
            Button(presented ? "Exit Full Screen" : "Full Screen",
                   systemImage: presented ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                   action: toggleFullScreen)
                .labelStyle(.iconOnly)
                .buttonStyle(ViewerButtonStyle(kind: .icon))
                .help(presented ? "Exit Full Screen (F or Esc)" : "Full Screen (F)")
        }
        .buttonStyle(ViewerButtonStyle())
        .padding(.horizontal, 20)
        .frame(height: Self.barHeight)
        .padding(.top, topInset)
        .frame(maxWidth: .infinity)
        .background {
            if presented {
                LinearGradient(colors: [.black.opacity(0.8), .black.opacity(0)], startPoint: .top, endPoint: .bottom)
                    .padding(.bottom, -32)
            }
        }
        .onHover { pointerOnChrome = $0 }
    }

    /// Zoom out, the zoom (Fit, or the share of actual pixels) and zoom in.
    private var zoomControls: some View {
        HStack(spacing: 2) {
            Button("Zoom Out", systemImage: "minus.magnifyingglass") { zoom.zoomOut() }
                .labelStyle(.iconOnly)
                .buttonStyle(ViewerButtonStyle(kind: .segment))
                .keyboardShortcut("-", modifiers: .command)
                .disabled(!zoom.canZoomOut)
                .help("Zoom Out (⌘-)")
            Button { zoom.toggleFit() } label: {
                Text(zoom.label).monospacedDigit().frame(minWidth: 40)
            }
            .buttonStyle(ViewerButtonStyle(kind: .segment))
            .keyboardShortcut("0", modifiers: .command)
            .help(zoom.isFitted ? "Actual Size (⌘0)" : "Fit to Screen (⌘0)")
            .accessibilityLabel(zoom.isFitted ? "Zoom to Actual Size" : "Zoom to Fit")
            Button("Zoom In", systemImage: "plus.magnifyingglass") { zoom.zoomIn() }
                .labelStyle(.iconOnly)
                .buttonStyle(ViewerButtonStyle(kind: .segment))
                .keyboardShortcut("=", modifiers: .command)
                .disabled(!zoom.canZoomIn)
                .help("Zoom In (⌘+)")
        }
        .padding(2)
        .background(ViewerButtonStyle.fill, in: ViewerButtonStyle.shape)
        .overlay(ViewerButtonStyle.shape.strokeBorder(ViewerButtonStyle.stroke, lineWidth: 1))
        .background {
            // ⌘+ is ⌘⇧= on most keyboards; this takes it too.
            Button("Zoom In") { zoom.zoomIn() }
                .keyboardShortcut("+", modifiers: .command)
                .opacity(0)
                .frame(width: 0, height: 0)
                .accessibilityHidden(true)
        }
        .fixedSize()
    }

    private func stepButton(_ symbol: String, label: String, enabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.title3.weight(.semibold))
                .frame(width: 40, height: 40)
        }
        .buttonStyle(ViewerButtonStyle(kind: .step))
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0)
        .accessibilityLabel(label)
        .onHover { pointerOnChrome = $0 }
    }

    /// "The Lighthouse · 1:02:15": the episode's name, then the moment.
    private func momentLine(_ still: GalleryStillSummary) -> String {
        var parts: [String] = []
        if let name = still.episodeName, !name.isEmpty { parts.append(name) }
        parts.append(still.momentLabel)
        return parts.joined(separator: " · ")
    }

    // MARK: - Images

    /// Whatever is already decoded, so stepping shows a picture at once.
    private func cachedImage(_ still: GalleryStillSummary) -> NSImage? {
        let store = LibraryStore.shared
        return StillImageCache.shared.cached(at: store.stillImageURL(id: still.id))
            ?? StillImageCache.shared.cached(at: store.stillThumbnailURL(id: still.id))
    }

    /// The still's size in pixels; the image's when the size is unknown.
    private func pixelSize(_ still: GalleryStillSummary, _ image: NSImage?) -> CGSize {
        if still.pixelWidth > 0, still.pixelHeight > 0 { return CGSize(width: still.pixelWidth, height: still.pixelHeight) }
        let fallback = image ?? cachedImage(still)
        return fallback.map { CGSize(width: max(1, $0.size.width), height: max(1, $0.size.height)) } ?? CGSize(width: 16, height: 9)
    }

    /// The full frame at its own size for zooming, then the frames either
    /// side so stepping is instant, then the credits.
    private func prepare(_ still: GalleryStillSummary) async {
        let store = LibraryStore.shared
        let full = max(still.pixelWidth, still.pixelHeight, StillImageCache.fullDimension)
        if let image = await StillImageCache.shared.image(at: store.stillImageURL(id: still.id), fallback: nil, maxDimension: full),
           !Task.isCancelled {
            loaded = LoadedStill(id: still.id, image: image)
        }
        for neighbour in [neighbour(of: still.id, by: 1), neighbour(of: still.id, by: -1)].compactMap({ $0 }) {
            if Task.isCancelled { return }
            _ = await StillImageCache.shared.image(at: store.stillImageURL(id: neighbour), fallback: nil,
                                                   maxDimension: StillImageCache.fullDimension)
        }
        if Task.isCancelled { return }
        await store.lookUpGalleryCredits(stillID: still.id)
    }

    // MARK: - Actions

    private func neighbour(of id: String, by offset: Int) -> String? {
        let sequence = windowSession.stillSequence
        guard let index = sequence.firstIndex(of: id) else { return nil }
        let target = index + offset
        return sequence.indices.contains(target) ? sequence[target] : nil
    }

    private func step(by offset: Int) {
        guard let current = windowSession.openStill?.id else { return }
        var offset = offset
        let store = LibraryStore.shared
        // Skips stills deleted since the gallery drew them.
        while let id = neighbour(of: current, by: offset) {
            if let next = store.readForDisplay(or: nil, { try store.galleryStill(id: id) }) {
                windowSession.openStill = next
                return
            }
            offset += offset > 0 ? 1 : -1
        }
    }

    private func toggleInfo() {
        withAnimation(.easeInOut(duration: 0.2)) {
            if presented { showsInfoPresented.toggle() } else { showsInfo.toggle() }
        }
    }

    /// F: the still alone on the whole screen, or back into the window.
    private func toggleFullScreen() {
        if presented {
            StillPresentationController.shared.dismiss()
        } else {
            StillPresentationController.shared.present(session: windowSession, appState: appState)
        }
    }

    /// Esc leaves the full screen first, then the viewer.
    private func escape() {
        if presented { StillPresentationController.shared.dismiss() } else { close() }
    }

    private func play(_ still: GalleryStillSummary) {
        if presented { PlayerWindowController.shared.requestFullScreenOnPresent() }
        close()
        LibraryStore.shared.playGalleryStill(still, appState: appState)
    }

    private func delete(_ still: GalleryStillSummary) {
        let store = LibraryStore.shared
        let next = neighbour(of: still.id, by: 1) ?? neighbour(of: still.id, by: -1)
        guard store.perform({ try store.deleteGalleryStill(id: still.id) }) else { return }
        windowSession.stillSequence.removeAll { $0 == still.id }
        windowSession.selectedStills.remove(still.id)
        if let next, let summary = store.readForDisplay(or: nil, { try store.galleryStill(id: next) }) {
            windowSession.openStill = summary
        } else {
            close()
        }
    }

    private func close() {
        StillPresentationController.shared.dismiss()
        windowSession.openStill = nil
    }
}

// MARK: - Details panel

/// A still's details in labelled sections beside the still view.
struct StillInfoPanel: View {
    let still: GalleryStillSummary
    /// The board the still was opened from, for Use as Board Cover.
    let boardID: String?
    /// What the window's title bar takes at the top.
    var topInset: CGFloat = 0
    /// New Board… opens a sheet on the main window, which the full screen
    /// covers.
    var canMakeBoards = true
    let onPlay: () -> Void
    let onDelete: () -> Void
    let onClose: () -> Void
    @Environment(WindowSession.self) private var windowSession

    var body: some View {
        let store = LibraryStore.shared
        let boards = store.readForDisplay(or: [], { try store.galleryBoardTree() })
        let member = store.readForDisplay(or: [], { try store.galleryBoardIDs(containingStill: still.id) })
        let board = boardID.flatMap { id in boards.first { $0.id == id } }
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                section("Film") {
                    HStack(alignment: .top, spacing: 10) {
                        if let poster = still.posterURL {
                            PosterImage(url: poster, placeholderIcon: "film")
                                .frame(width: 44, height: 66)
                                .clipShape(RoundedRectangle(cornerRadius: 4))
                        }
                        VStack(alignment: .leading, spacing: 2) {
                            Text(still.year.map { "\(still.title) (\($0))" } ?? still.title)
                                .font(.headline)
                                .textSelection(.enabled)
                            if let episode = still.episodeLabel {
                                Text(episode).foregroundStyle(.secondary)
                            }
                            if let name = still.episodeName, !name.isEmpty {
                                Text(name).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                if still.artwork == nil {
                    section("Moment") {
                        HStack {
                            Text(still.timestamp).font(.body.monospacedDigit())
                            Spacer()
                            if still.canPlayFromHere {
                                Button("Play from Here", systemImage: "play.fill", action: onPlay)
                                    .buttonStyle(ViewerButtonStyle(kind: .compact))
                            }
                        }
                    }
                }
                if still.creditsLine != nil {
                    section("Credits") {
                        VStack(alignment: .leading, spacing: 4) {
                            if !still.director.isEmpty { row("Director", still.director) }
                            if !still.cinematographer.isEmpty { row("Cinematographer", still.cinematographer) }
                        }
                    }
                }
                if still.pixelWidth > 0, still.pixelHeight > 0 {
                    section("Frame") {
                        VStack(alignment: .leading, spacing: 4) {
                            row("Size", "\(still.pixelWidth) × \(still.pixelHeight)")
                            if let ratio = still.ratioLabel {
                                row("Ratio", still.ratioName.map { "\(ratio) (\($0))" } ?? ratio)
                            }
                            if still.barsTrimmed { row("Bars", "Trimmed") }
                        }
                    }
                }
                if !still.palette.isEmpty {
                    section("Colours") { StillPalette(colours: still.palette) }
                }
                section("Tags") { StillTagEditor(still: still) }
                section("Boards") {
                    VStack(alignment: .leading, spacing: 8) {
                        let onBoards = boards.filter { member.contains($0.id) }
                        if onBoards.isEmpty {
                            Text("Not on a board yet.").foregroundStyle(.secondary)
                        } else {
                            DetailsControlFlow(spacing: 6, rowSpacing: 6) {
                                ForEach(onBoards) { board in
                                    boardChip(board, in: boards)
                                }
                            }
                        }
                        AddToBoardMenu(stillID: still.id, onNewBoard: newBoardAction)
                            .menuStyle(.button)
                            .buttonStyle(ViewerButtonStyle(kind: .compact))
                            .fixedSize()
                    }
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        // Its first heading lines up with the viewer's bar.
        .safeAreaPadding(.top, topInset + 4)
        .safeAreaInset(edge: .bottom) {
            HStack {
                Text("Saved \(still.capturedAt.formatted(date: .abbreviated, time: .shortened))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Menu {
                    if let board {
                        if board.pinnedCoverID == still.id {
                            Button("Use Newest Stills as Cover for \(board.name)") { setCover(nil, on: board.id) }
                        } else {
                            Button("Use as Cover for \(board.name)") { setCover(still.id, on: board.id) }
                        }
                        Divider()
                    }
                    Button("Delete Still…", role: .destructive, action: onDelete)
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .accessibilityLabel("More")
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(.bar)
        }
        .background(.regularMaterial)
    }

    /// New Board… with this still on it, where the sheet can show.
    private var newBoardAction: (() -> Void)? {
        guard canMakeBoards else { return nil }
        let session = windowSession
        let stillID = still.id
        return { session.boardEditor = BoardEditorRequest(mode: .create(parentID: nil, adding: stillID)) }
    }

    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title.uppercased())
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            content()
        }
    }

    private func row(_ label: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(label).foregroundStyle(.secondary)
            Spacer(minLength: 8)
            Text(value).multilineTextAlignment(.trailing).textSelection(.enabled)
        }
    }

    /// A board the still is on; opens it. "Lighting › Night" for a sub-board.
    private func boardChip(_ board: GalleryBoardSummary, in boards: [GalleryBoardSummary]) -> some View {
        Button {
            onClose()
            windowSession.navigateTo(.board(board.id))
        } label: {
            Text(Self.path(of: board, in: boards))
                .lineLimit(1)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(.quaternary, in: Capsule())
        }
        .buttonStyle(.plain)
        .help("Open \(board.name)")
        .contextMenu {
            Button("Remove from \(board.name)") {
                LibraryStore.shared.perform {
                    try LibraryStore.shared.setGalleryMembership(stillID: still.id, boardID: board.id, isMember: false)
                }
            }
        }
    }

    static func path(of board: GalleryBoardSummary, in boards: [GalleryBoardSummary]) -> String {
        var names = [board.name]
        var parent = board.parentID
        var seen: Set<String> = [board.id]
        while let id = parent, !seen.contains(id), let next = boards.first(where: { $0.id == id }) {
            names.insert(next.name, at: 0)
            seen.insert(id)
            parent = next.parentID
        }
        return names.joined(separator: " › ")
    }

    private func setCover(_ stillID: String?, on boardID: String) {
        LibraryStore.shared.perform { try LibraryStore.shared.setGalleryBoardCover(boardID: boardID, stillID: stillID) }
    }
}

// MARK: - Buttons

/// The still view's buttons: small rounded rectangles on the dark stage,
/// as the player's controls and the app's lists use, with the same hover
/// and press feedback as the title page's buttons. Play from Here is the
/// white one, as Play is on a title's page.
struct ViewerButtonStyle: ButtonStyle {
    enum Kind {
        /// Text, or text with an icon.
        case standard
        /// The one main action.
        case prominent
        /// An icon alone, square.
        case icon
        /// Inside a group that draws the background (zoom).
        case segment
        /// Smaller, in the details panel.
        case compact
        /// The large arrows either side of the still.
        case step
    }

    var kind: Kind = .standard
    /// Shown as on, like the details button while the panel shows.
    var selected = false

    static let cornerRadius: CGFloat = 7
    static let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
    static let fill = Color.white.opacity(0.1)
    static let stroke = Color.white.opacity(0.16)

    func makeBody(configuration: Configuration) -> some View {
        ViewerButton(configuration: configuration, kind: kind, selected: selected)
    }

    private struct ViewerButton: View {
        let configuration: ButtonStyleConfiguration
        let kind: Kind
        let selected: Bool
        @State private var hovering = false
        @Environment(\.isEnabled) private var isEnabled

        private var height: CGFloat {
            switch kind {
            case .standard, .prominent, .icon: 30
            case .segment: 26
            case .compact: 26
            case .step: 40
            }
        }

        private var fillColor: Color {
            switch kind {
            case .prominent: .white.opacity(hovering ? 0.86 : 1)
            case .segment: .white.opacity(hovering || selected ? 0.14 : 0)
            case .step: .black.opacity(hovering ? 0.6 : 0.45)
            default: .white.opacity(hovering || selected ? 0.2 : 0.1)
            }
        }

        var body: some View {
            let shape = RoundedRectangle(cornerRadius: kind == .step ? 10 : (kind == .segment ? 5 : ViewerButtonStyle.cornerRadius),
                                         style: .continuous)
            configuration.label
                .font(kind == .compact ? .callout.weight(.medium) : .body.weight(kind == .prominent ? .semibold : .medium))
                .foregroundStyle(kind == .prominent ? Color.black : Color.white)
                .padding(.horizontal, kind == .icon || kind == .step ? 0 : (kind == .segment ? 6 : 12))
                .frame(minWidth: kind == .icon || kind == .segment ? height : nil)
                .frame(width: kind == .step ? height : nil, height: height)
                .background(fillColor, in: shape)
                .overlay {
                    if kind != .prominent, kind != .segment {
                        shape.strokeBorder(ViewerButtonStyle.stroke, lineWidth: 1)
                    }
                }
                .contentShape(shape)
                .opacity(isEnabled ? (configuration.isPressed ? 0.7 : 1) : 0.4)
                .animation(.easeOut(duration: 0.12), value: hovering)
                .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
                .onHover { hovering = $0 }
        }
    }
}

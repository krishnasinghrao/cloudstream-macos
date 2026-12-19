import AppKit
import SwiftUI

/// A still shown large over its window (ADR-0024): dark, filling the window
/// or the screen, with the arrow keys stepping through the stills in the
/// order the gallery showed them. The details sit in a panel beside it.
struct StillViewer: View {
    @Environment(WindowSession.self) private var windowSession
    @Environment(AppState.self) private var appState
    @AppStorage("galleryViewerShowsInfo") private var showsInfo = true
    /// In full screen the panel stays hidden unless asked for with I.
    @State private var showsInfoInFullScreen = false
    @State private var chromeVisible = true
    @State private var hoverTick = 0
    @State private var pointerOnChrome = false
    @State private var confirmDelete: GalleryStillSummary?
    @FocusState private var stageFocused: Bool

    var body: some View {
        let _ = LibraryStore.shared.version
        let store = LibraryStore.shared
        let openID = windowSession.openStill?.id
        let still = openID.flatMap { id in store.readForDisplay(or: nil, { try store.galleryStill(id: id) }) }
        ZStack {
            Color.black.ignoresSafeArea()
            if let still {
                HStack(spacing: 0) {
                    stage(still)
                    if panelVisible {
                        StillInfoPanel(still: still, boardID: windowSession.stillBoardID, onPlay: { play(still) },
                                       onDelete: { confirmDelete = still }, onClose: close)
                            .frame(width: 320)
                            .transition(.move(edge: .trailing))
                    }
                }
                .animation(.easeInOut(duration: 0.2), value: panelVisible)
                .task(id: still.id) { await prepare(around: still.id) }
            }
        }
        // The viewer draws its own bar where the hidden toolbar was; kept
        // inside the safe area it left an empty band across the top in
        // full screen.
        .ignoresSafeArea()
        .environment(\.colorScheme, .dark)
        .onExitCommand(perform: close)
        .onAppear { stageFocused = true }
        .onChange(of: openID != nil && still == nil) { _, gone in if gone { close() } }
        .onChange(of: ProfileStore.shared.activeID) { close() }
        .onChange(of: AppLock.shared.isLocked) { _, locked in if locked { close() } }
        .onChange(of: windowSession.isFullScreen) {
            chromeVisible = true
            hoverTick &+= 1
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
        windowSession.isFullScreen ? showsInfoInFullScreen : showsInfo
    }

    /// Height of the top bar: in a window, about the title bar's, so its
    /// controls line up with the traffic lights.
    private var barHeight: CGFloat { windowSession.isFullScreen ? 56 : 40 }
    /// In a window the traffic lights sit at the bar's left end.
    private var barLeading: CGFloat { windowSession.isFullScreen ? 16 : 84 }
    /// The bar fades only in full screen, where the still has the screen.
    private var chromeShown: Bool { !windowSession.isFullScreen || chromeVisible }

    // MARK: - Stage

    private func stage(_ still: GalleryStillSummary) -> some View {
        let position = windowSession.stillSequence.firstIndex(of: still.id)
        let count = windowSession.stillSequence.count
        return ZStack {
            StillImage(stillID: still.id, thumbnail: false)
                .aspectRatio(CGFloat(still.aspectRatio ?? 16 / 9), contentMode: .fit)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                // In a window the still sits below the bar; in full screen it
                // takes the whole screen and the bar fades over it.
                .padding(windowSession.isFullScreen
                         ? EdgeInsets()
                         : EdgeInsets(top: barHeight + 12, leading: 24, bottom: 40, trailing: 24))
                .accessibilityLabel(still.caption)
                .onTapGesture(count: 2, perform: toggleFullScreen)
                .onTapGesture { stageFocused = true }

            VStack(spacing: 0) {
                topBar(still)
                Spacer(minLength: 0)
                if let position, count > 1 {
                    Text("\(position + 1) of \(count)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(.ultraThinMaterial, in: Capsule())
                        .padding(.bottom, 14)
                }
            }
            .opacity(chromeShown ? 1 : 0)
            .allowsHitTesting(chromeShown)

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
        .onKeyPress(.escape) { close(); return .handled }
        .onKeyPress(characters: CharacterSet(charactersIn: "fFiI")) { press in
            guard press.modifiers.isEmpty || press.modifiers == .shift else { return .ignored }
            if press.characters.lowercased() == "f" { toggleFullScreen() } else { toggleInfo() }
            return .handled
        }
        .onContinuousHover { phase in
            if case .active = phase {
                if !chromeVisible { withAnimation(.easeOut(duration: 0.15)) { chromeVisible = true } }
                hoverTick &+= 1
            }
        }
        .task(id: hoverTick) {
            guard windowSession.isFullScreen else { return }
            try? await Task.sleep(for: .seconds(2.5))
            guard !Task.isCancelled, !pointerOnChrome else { return }
            withAnimation(.easeInOut(duration: 0.4)) { chromeVisible = false }
        }
    }

    private func topBar(_ still: GalleryStillSummary) -> some View {
        HStack(alignment: .center, spacing: 10) {
            Button("Back", systemImage: "chevron.backward", action: close)
                .help("Back to the Gallery (Esc)")
            VStack(alignment: .leading, spacing: 1) {
                Text(still.caption).font(.headline).lineLimit(1)
                Text(momentLine(still)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            .layoutPriority(-1)
            Spacer(minLength: 12)
            if still.canPlayFromHere {
                Button("Play from Here", systemImage: "play.fill") { play(still) }
            }
            Button("Details", systemImage: "info.circle", action: toggleInfo)
                .labelStyle(.iconOnly)
                .help(panelVisible ? "Hide Details (I)" : "Show Details (I)")
            Button(windowSession.isFullScreen ? "Exit Full Screen" : "Full Screen",
                   systemImage: windowSession.isFullScreen ? "arrow.down.right.and.arrow.up.left"
                       : "arrow.up.left.and.arrow.down.right",
                   action: toggleFullScreen)
                .labelStyle(.iconOnly)
                .help(windowSession.isFullScreen ? "Exit Full Screen (F)" : "Full Screen (F)")
        }
        .buttonStyle(.bordered)
        .controlSize(.regular)
        .padding(.leading, barLeading)
        .padding(.trailing, 16)
        .frame(height: barHeight)
        .frame(maxWidth: .infinity)
        .background {
            if windowSession.isFullScreen {
                LinearGradient(colors: [.black.opacity(0.75), .clear], startPoint: .top, endPoint: .bottom)
                    .padding(.bottom, -24)
            }
        }
        .onHover { pointerOnChrome = $0 }
    }

    private func stepButton(_ symbol: String, label: String, enabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.title2.weight(.semibold))
                .frame(width: 44, height: 44)
                .background(.ultraThinMaterial, in: Circle())
        }
        .buttonStyle(.plain)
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
            if windowSession.isFullScreen { showsInfoInFullScreen.toggle() } else { showsInfo.toggle() }
        }
    }

    private func toggleFullScreen() {
        guard let window = WindowSessionRegistry.shared.window(for: windowSession) ?? NSApp.keyWindow else { return }
        // Leaving full screen by hand gives it back to the window.
        windowSession.stillViewerOwnsFullScreen = !window.styleMask.contains(.fullScreen)
        window.toggleFullScreen(nil)
    }

    private func play(_ still: GalleryStillSummary) {
        if windowSession.isFullScreen { PlayerWindowController.shared.requestFullScreenOnPresent() }
        // The window stays as it is underneath the player.
        windowSession.stillViewerOwnsFullScreen = false
        close()
        LibraryStore.shared.playGalleryStill(still, appState: appState)
    }

    private func delete(_ still: GalleryStillSummary) {
        let store = LibraryStore.shared
        let next = neighbour(of: still.id, by: 1) ?? neighbour(of: still.id, by: -1)
        guard store.perform({ try store.deleteGalleryStill(id: still.id) }) else { return }
        windowSession.stillSequence.removeAll { $0 == still.id }
        if let next, let summary = store.readForDisplay(or: nil, { try store.galleryStill(id: next) }) {
            windowSession.openStill = summary
        } else {
            close()
        }
    }

    private func close() {
        if windowSession.stillViewerOwnsFullScreen, windowSession.isFullScreen,
           let window = WindowSessionRegistry.shared.window(for: windowSession) {
            window.toggleFullScreen(nil)
        }
        windowSession.stillViewerOwnsFullScreen = false
        windowSession.openStill = nil
    }

    /// Credits for the still on screen, and the frames either side decoded
    /// ahead so stepping is instant.
    private func prepare(around id: String) async {
        let store = LibraryStore.shared
        for neighbour in [neighbour(of: id, by: 1), neighbour(of: id, by: -1)].compactMap({ $0 }) {
            _ = await StillImageCache.shared.image(at: store.stillImageURL(id: neighbour), fallback: nil,
                                                   maxDimension: StillImageCache.fullDimension)
            if Task.isCancelled { return }
        }
        await store.lookUpGalleryCredits(stillID: id)
    }
}

// MARK: - Details panel

/// A still's details in labelled sections beside the still view.
struct StillInfoPanel: View {
    let still: GalleryStillSummary
    /// The board the still was opened from, for Use as Board Cover.
    let boardID: String?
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
                if !still.isPoster {
                    section("Moment") {
                        HStack {
                            Text(still.timestamp).font(.body.monospacedDigit())
                            Spacer()
                            if still.canPlayFromHere {
                                Button("Play from Here", systemImage: "play.fill", action: onPlay)
                                    .controlSize(.small)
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
                        AddToBoardMenu(stillID: still.id) {
                            windowSession.boardEditor = BoardEditorRequest(mode: .create(parentID: nil, adding: still.id))
                        }
                        .fixedSize()
                    }
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        // Lines up with the viewer's bar; in a window, clear of the title bar.
        .safeAreaPadding(.top, windowSession.isFullScreen ? 8 : 20)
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

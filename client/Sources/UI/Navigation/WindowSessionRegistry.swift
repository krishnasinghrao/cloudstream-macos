import AppKit
import SwiftUI

/// Weak routing targets for application entry points that have no SwiftUI
/// focused scene (menu-bar actions and App Intents). Views use their environment
/// session directly; this registry never owns a window or its navigation.
@MainActor
final class WindowSessionRegistry {
    static let shared = WindowSessionRegistry()
    private final class Entry {
        weak var session: WindowSession?
        weak var window: NSWindow?
        var tokens: [NSObjectProtocol] = []
        init(_ session: WindowSession) { self.session = session }
    }
    private var entries: [UUID: Entry] = [:]
    private(set) var activeID: UUID?
    private var activationOrder: [UUID] = []
    private let pending = WindowSession(waitForEngine: { try await AppState.shared.waitForUsableEngine() })

    var routedSession: WindowSession {
        if let activeID, let session = entries[activeID]?.session { return session }
        return activationOrder.reversed().compactMap { entries[$0]?.session }.first ?? pending
    }

    var activeDetailKeys: Set<DetailCoordinate> {
        Set(entries.values.compactMap(\.session).flatMap(\.detailPath) + pending.detailPath)
    }

    func register(_ session: WindowSession, window: NSWindow? = nil) {
        guard entries[session.id] == nil else { return }
        if entries.isEmpty && (pending.selection != .home || !pending.detailPath.isEmpty
            || !pending.searchQuery.isEmpty || pending.pendingRepoAdd != nil || pending.showShortcuts
            || pending.pageEditor != nil) {
            session.selection = pending.selection
            session.detailPath = pending.detailPath
            session.libraryFilter = pending.libraryFilter
            session.pendingRepoAdd = pending.pendingRepoAdd
            session.showShortcuts = pending.showShortcuts
            session.pageEditor = pending.pageEditor
            if !pending.searchQuery.isEmpty {
                session.searchQuery = pending.searchQuery
                session.commitSearch()
            }
            pending.navigateTo(.home)
            pending.clearSearch()
            pending.pendingRepoAdd = nil
            pending.closePresentations()
        }
        let entry = Entry(session)
        entry.window = window
        entries[session.id] = entry
        activationOrder.insert(session.id, at: 0)
        if activeID == nil || window?.isKeyWindow == true { activate(session.id) }
        if let window {
            let id = session.id
            entry.tokens.append(NotificationCenter.default.addObserver(forName: NSWindow.didBecomeKeyNotification,
                object: window, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.activate(id) }
                })
            entry.tokens.append(NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification,
                object: window, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.unregister(id) }
                })
        }
    }

    /// The window a session belongs to, for actions on the window itself
    /// (the still view's full screen).
    func window(for session: WindowSession) -> NSWindow? {
        entries[session.id]?.window
    }

    /// A window is open, if only in the Dock.
    var hasWindow: Bool {
        entries.values.contains { $0.session != nil && $0.window != nil }
    }

    /// Brings back the window that takes the app's commands when it can't be
    /// seen; one that is on screen keeps its place.
    func revealWindow() {
        guard let window = window(for: routedSession), window.isMiniaturized || !window.isVisible else { return }
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
    }

    func activate(_ id: UUID) {
        guard entries[id]?.session != nil else { return }
        activeID = id
        activationOrder.removeAll { $0 == id }
        activationOrder.append(id)
    }

    func unregister(_ id: UUID) {
        guard let entry = entries.removeValue(forKey: id) else { return }
        entry.tokens.forEach(NotificationCenter.default.removeObserver)
        entry.session?.cancelSearch()
        activationOrder.removeAll { $0 == id }
        if activeID == id { activeID = nil }
    }

    /// The engine is gone: every running search ends and offers Retry.
    func cancelAllSearches() {
        pending.cancelSearch(interrupted: true)
        entries.values.compactMap(\.session).forEach { $0.cancelSearch(interrupted: true) }
    }

    /// Saves every window's unsaved edits: before the app quits, locks or
    /// opens another profile, whose library must not receive them.
    func commitEdits() {
        entries.values.compactMap(\.session).forEach { $0.commitEdits?() }
    }

    func closePresentations() {
        for session in entries.values.compactMap(\.session) + [pending] { session.closePresentations() }
    }

    func invalidateProfileNavigation() {
        closePresentations()
        RecentSearchResults.shared.removeAll()
        for session in entries.values.compactMap(\.session) + [pending] {
            session.detailPath.removeAll()
            session.clearSearch()
            session.libraryFilter = ""
            session.openStill = nil
            session.clearStillSelection()
            switch session.selection {
            case .page, .board: session.selection = .home
            default: break
            }
        }
    }
}

extension FocusedValues {
    @Entry var windowSession: WindowSession?
    /// The frontmost title page's commands, so the menu bar offers what its
    /// toolbar does (View ▸ Reload Page, Title ▸ Play / Add to Favorites).
    @Entry var titlePage: TitlePageCommands?
}

struct TitlePageCommands {
    let name: String
    let isFavorite: Bool
    // Called from menu commands, which run on the main actor.
    let reload: (() -> Void)?
    let play: () -> Void
    let toggleFavorite: () -> Void
}

/// Tracks the actual owning window rather than looking up NSApp.keyWindow.
struct WindowSessionAnchor: NSViewRepresentable {
    let session: WindowSession
    final class AnchorView: NSView {
        var session: WindowSession?
        private var fullScreenTokens: [NSObjectProtocol] = []
        private var layoutObservation: NSKeyValueObservation?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            fullScreenTokens.forEach(NotificationCenter.default.removeObserver)
            fullScreenTokens = []
            layoutObservation = nil
            // Leaving the window (window == nil) only drops the observers.
            guard let session, let window else { return }
            WindowSessionRegistry.shared.register(session, window: window)
            session.isFullScreen = window.styleMask.contains(.fullScreen)
            // "Will" rather than "did", so screens restyle during the transition.
            for (name, value) in [(NSWindow.willEnterFullScreenNotification, true),
                                  (NSWindow.willExitFullScreenNotification, false)] {
                fullScreenTokens.append(NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak session] _ in
                    MainActor.assumeIsolated { session?.isFullScreen = value }
                })
            }
            // The tab bar comes and goes with tabs, View ▸ Show Tab Bar and
            // windows merged or moved out. AppKit announces none of these, but
            // each one resizes the area below the title bar.
            // Looked at right away, so that a window that opens with a tab bar
            // makes room for it in its first frame, and once more when the
            // change is through.
            let look: @MainActor @Sendable () -> Void = { [weak self] in self?.updateTabBar() }
            layoutObservation = window.observe(\.contentLayoutRect, options: .initial) { _, _ in
                if Thread.isMainThread { MainActor.assumeIsolated { look() } }
                DispatchQueue.main.async { look() }
            }
        }

        private func updateTabBar() {
            let visible = window?.tabGroup?.isTabBarVisible ?? false
            guard let session, session.showsTabBar != visible else { return }
            session.showsTabBar = visible
        }
    }
    func makeNSView(context: Context) -> AnchorView {
        let view = AnchorView(); view.session = session; return view
    }
    func updateNSView(_ view: AnchorView, context: Context) {}
    static func dismantleNSView(_ view: AnchorView, coordinator: ()) {
        if let session = view.session { WindowSessionRegistry.shared.unregister(session.id) }
    }
}

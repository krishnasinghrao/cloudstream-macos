import AppKit
import SwiftUI

/// The still view on the whole screen (ADR-0024): its own borderless window
/// over the window's screen, with the menu bar and Dock hidden. The main
/// window's own full screen kept a hidden title bar across the top that
/// took the clicks meant for the viewer's bar; this window has none.
@MainActor
final class StillPresentationController: NSObject, NSWindowDelegate {
    static let shared = StillPresentationController()

    private var window: NSWindow?
    private weak var session: WindowSession?
    private var savedOptions: NSApplication.PresentationOptions?
    private var screenObserver: NSObjectProtocol?

    func present(session: WindowSession, appState: AppState) {
        if let window {
            if self.session === session {
                window.makeKeyAndOrderFront(nil)
                return
            }
            // Another main window's still takes the screen over (review
            // 2026-12, L-4): bringing the first one forward showed the
            // wrong still.
            dismiss()
        }
        let owner = WindowSessionRegistry.shared.window(for: session)
        guard let screen = owner?.screen ?? NSScreen.main else { return }
        let window = PresentationWindow(contentRect: screen.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.setFrame(screen.frame, display: false)
        window.backgroundColor = .black
        window.isOpaque = true
        window.hasShadow = false
        window.isReleasedWhenClosed = false
        window.acceptsMouseMovedEvents = true
        window.animationBehavior = .none
        // Shows on a full-screen space too, when the main window is in one.
        window.collectionBehavior = [.fullScreenAuxiliary, .moveToActiveSpace]
        window.delegate = self
        let root = StillViewer(presented: true)
            .environment(session)
            .environment(appState)
        let hosting = NSHostingView(rootView: root)
        hosting.sizingOptions = []
        hosting.frame = NSRect(origin: .zero, size: screen.frame.size)
        hosting.autoresizingMask = [.width, .height]
        let container = NSView(frame: NSRect(origin: .zero, size: screen.frame.size))
        container.addSubview(hosting)
        window.contentView = container

        self.window = window
        self.session = session
        session.stillPresented = true
        hideSystemBars()
        // A display unplugged, rearranged or resized while the still fills
        // it (review 2026-12, L-4): follow the screen the window is on.
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.fitToScreen() }
        }
        window.alphaValue = 0
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(hosting)
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.2
            window.animator().alphaValue = 1
        }
    }

    /// Keeps the window over its whole screen after the displays change;
    /// with no display left, the full screen ends.
    private func fitToScreen() {
        guard let window else { return }
        guard let screen = window.screen ?? NSScreen.main, !NSScreen.screens.isEmpty else {
            dismiss()
            return
        }
        if window.frame != screen.frame { window.setFrame(screen.frame, display: true) }
    }

    func dismiss() {
        guard let window else { return }
        self.window = nil
        if let screenObserver {
            NotificationCenter.default.removeObserver(screenObserver)
            self.screenObserver = nil
        }
        session?.stillPresented = false
        let owner = session.flatMap { WindowSessionRegistry.shared.window(for: $0) }
        session = nil
        restoreSystemBars()
        window.delegate = nil
        window.orderOut(nil)
        // Drops the hosted viewer and the image it holds.
        window.contentView = nil
        owner?.makeKeyAndOrderFront(nil)
    }

    /// The menu bar and Dock stay hidden while this app is in front; macOS
    /// shows them again by itself when another app comes forward.
    private func hideSystemBars() {
        let current = NSApp.presentationOptions
        // In a full-screen space they are already out of the way, and these
        // options can't be combined with full screen.
        guard !current.contains(.fullScreen) else { return }
        savedOptions = current
        NSApp.presentationOptions = [.hideDock, .hideMenuBar]
    }

    private func restoreSystemBars() {
        guard let savedOptions else { return }
        self.savedOptions = nil
        NSApp.presentationOptions = savedOptions
    }

    func windowWillClose(_ notification: Notification) {
        dismiss()
    }
}

/// A borderless window can't take the keyboard unless it says so.
private final class PresentationWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

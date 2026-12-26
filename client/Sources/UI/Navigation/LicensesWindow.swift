import AppKit

/// Help ▸ Open Source Licenses: the licences and copyright lines of everything
/// the app contains, as they ask for. `scripts/tests/test_licenses.py` fails
/// when a library is missing from the file.
@MainActor
enum LicensesWindow {
    private static var panel: NSPanel?

    static func show() {
        let panel = panel ?? make()
        self.panel = panel
        panel.makeKeyAndOrderFront(nil)
    }

    static func text(in bundle: Bundle = .main) -> String? {
        bundle.url(forResource: "Licenses", withExtension: "txt").flatMap { try? String(contentsOf: $0, encoding: .utf8) }
    }

    /// A panel, so that a click on the Dock icon still brings the main window.
    static func make() -> NSPanel {
        let size = NSSize(width: 640, height: 620)
        let panel = NSPanel(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled, .closable, .resizable],
                            backing: .buffered, defer: false)
        panel.title = "Open Source Licenses"
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.contentMinSize = NSSize(width: 420, height: 300)
        let scroll = NSTextView.scrollableTextView()
        scroll.frame = NSRect(origin: .zero, size: size)
        if let view = scroll.documentView as? NSTextView {
            view.isEditable = false
            view.isRichText = false
            view.usesFindBar = true
            view.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
            view.textColor = .labelColor
            view.textContainerInset = NSSize(width: 12, height: 12)
            view.string = text() ?? "The license file is missing from this copy of CloudStream."
        }
        panel.contentView = scroll
        panel.center()
        return panel
    }
}

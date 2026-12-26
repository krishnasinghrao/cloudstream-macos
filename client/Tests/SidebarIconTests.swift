import AppKit
import SwiftUI
import XCTest
@testable import CloudStream

/// The sidebar's icons stay visible whatever the system does with the list.
/// An icon that is mixed with what is behind it disappears as soon as the list
/// is drawn by itself first (reproduced on macOS 27).
@MainActor
final class SidebarIconTests: XCTestCase {
    func testTheIconsAreNotMixedWithTheBackground() async throws {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 800), styleMask: [.titled, .resizable],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = NSHostingController(rootView: NavigationSplitView(columnVisibility: .constant(.all)) {
            SidebarView().sidebarColumn()
        } detail: {
            Text("Page")
        }
        .environment(WindowSession())
        .frame(minWidth: 980, minHeight: 700))
        window.orderFront(nil)
        defer { window.close() }

        // The collections, Home, Search, Gallery and Extensions; the user's
        // pages come on top of these.
        var icons: [CALayer] = []
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while icons.count < 12, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
            icons = table(in: window.contentView).map(iconLayers) ?? []
        }
        XCTAssertGreaterThanOrEqual(icons.count, 12, "every row has an icon")
        for icon in icons {
            XCTAssertNil(icon.compositingFilter, "an icon is mixed with what is behind it")
            XCTAssertTrue(icon.filters?.isEmpty ?? true, "an icon is mixed with what is behind it: \(icon.filters ?? [])")
        }
    }

    func testTheIconsKeepTheSystemsColours() {
        let color = SidebarLabelStyle.iconColor
        XCTAssertEqual(color(true, false, false), .accentColor)
        XCTAssertEqual(color(true, true, true), .white, "readable on a selection in the accent colour")
        XCTAssertNotEqual(color(false, false, false), .accentColor, "an inactive window's icons are grey")
        XCTAssertEqual(color(false, false, true), color(false, true, true))
    }

    private func table(in view: NSView?) -> NSTableView? {
        if let table = view as? NSTableView { return table }
        for child in view?.subviews ?? [] { if let found = table(in: child) { return found } }
        return nil
    }

    /// What is drawn in the icon's place at the start of each row.
    private func iconLayers(of table: NSTableView) -> [CALayer] {
        (0..<table.numberOfRows).compactMap { index in
            guard let row = table.rowView(atRow: index, makeIfNecessary: false)?.layer else { return nil }
            func leaves(_ layer: CALayer) -> [CALayer] {
                guard let children = layer.sublayers, !children.isEmpty else { return [layer] }
                return children.flatMap(leaves)
            }
            return leaves(row).first { leaf in
                let frame = leaf.convert(leaf.bounds, to: row)
                return leaf.contents != nil && frame.width > 6 && frame.width < 34 && frame.height > 6 && frame.maxX < 50
            }
        }
    }
}

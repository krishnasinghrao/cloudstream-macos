import AppKit
import CryptoKit
import SwiftUI
import XCTest
@testable import CloudStream

/// What the main window shows while the app starts: the sidebar keeps its
/// width and the hero comes in once, with its picture.
@MainActor
final class LaunchLayoutTests: XCTestCase {
    @Observable
    final class Passes { var count = 0 }

    /// The shell's split view, laid out again with every pass, as the window
    /// was with every step of the starting engine.
    private struct Shell: View {
        let passes: Passes

        var body: some View {
            NavigationSplitView(columnVisibility: .constant(.all)) {
                SidebarView().sidebarColumn()
            } detail: {
                Text("Pass \(passes.count)")
            }
            .navigationSplitViewStyle(.balanced)
            .environment(WindowSession())
        }
    }

    /// Every width range the sidebar was ever given, however briefly.
    @MainActor
    private final class Limits {
        private(set) var seen = Set<String>()
        private let item: NSSplitViewItem
        init(_ item: NSSplitViewItem) { self.item = item; note() }
        func note() { seen.insert("\(Int(item.minimumThickness))–\(Int(item.maximumThickness))") }
    }

    private func sidebarItem(in window: NSWindow) -> NSSplitViewItem? {
        func search(_ view: NSView) -> NSSplitViewItem? {
            if let split = view as? NSSplitView, let controller = split.delegate as? NSSplitViewController { return controller.splitViewItems.first }
            for child in view.subviews { if let found = search(child) { return found } }
            return nil
        }
        return window.contentView.flatMap(search)
    }

    private func show(_ view: some View) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 700), styleMask: [.titled, .resizable],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = NSHostingController(rootView: view.frame(minWidth: 980, minHeight: 600))
        window.orderFront(nil)
        return window
    }

    func testTheSidebarKeepsItsWidthWhileTheWindowIsLaidOutAgain() async throws {
        let passes = Passes()
        let window = show(Shell(passes: passes))
        defer { window.close() }
        try await until { sidebarItem(in: window).map { !$0.canCollapse && $0.viewController.view.frame.width > 0 } ?? false }
        let item = try XCTUnwrap(sidebarItem(in: window))
        try await Task.sleep(for: .milliseconds(200))

        let limits = Limits(item)
        let watching = [item.observe(\.minimumThickness) { _, _ in MainActor.assumeIsolated { limits.note() } },
                        item.observe(\.maximumThickness) { _, _ in MainActor.assumeIsolated { limits.note() } }]
        defer { watching.forEach { $0.invalidate() } }
        var widths = Set<Int>()
        for _ in 0..<8 {
            passes.count += 1
            for _ in 0..<4 {
                try await Task.sleep(for: .milliseconds(16))
                widths.insert(Int(item.viewController.view.frame.width))
            }
        }
        XCTAssertEqual(limits.seen, ["230–300"], "nothing else ever sets the sidebar's limits")
        XCTAssertEqual(widths.count, 1, "the sidebar doesn't move: \(widths.sorted())")
        XCTAssertGreaterThanOrEqual(widths.first ?? 0, 230)
        XCTAssertFalse(item.canCollapse, "it can't be dragged shut")
    }

    func testTheMainWindowUsesTheFixedSidebar() async throws {
        let preferences = UserPreferences.shared
        let onboarded = preferences.onboardingComplete
        preferences.onboardingComplete = true
        defer { preferences.onboardingComplete = onboarded }
        let window = show(RootView().environment(AppState.shared))
        defer { window.close() }
        try await until { sidebarItem(in: window).map { !$0.canCollapse } ?? false }
        let item = try XCTUnwrap(sidebarItem(in: window))
        XCTAssertEqual(item.minimumThickness, SidebarLayout.minWidth)
        XCTAssertEqual(item.maximumThickness, SidebarLayout.maxWidth)
    }

    // MARK: The hero's first picture

    private func title(_ url: String?) -> RecommendationTitle {
        var title = RecommendationTitle(id: "launch-hero", name: "Launch", mediaType: "Movie")
        title.backdropURL = url
        return title
    }

    private func makeCache(session: URLSession? = nil) throws -> (cache: ImageCache, folder: URL) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("launch-hero-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        return (ImageCache(directory: folder, session: session), folder)
    }

    func testTheHeroWaitsForItsPicture() async throws {
        let url = "https://launch.invalid/wide.png"
        let (cache, folder) = try makeCache()
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 320, pixelsHigh: 180, bitsPerSample: 8, samplesPerPixel: 4,
                                                    hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
            .write(to: folder.appendingPathComponent(SHA256.hash(data: Data(url.utf8)).hexString + ".img"))
        XCTAssertEqual(HomeHeroSlot.missing(for: title(url), in: cache).map(\.url), [url])
        await HomeHeroSlot.prepare(title(url), cache: cache, patience: .seconds(20))
        XCTAssertNotNil(cache.synchronousMemoryImage(for: url), "the hero's first frame has its picture")
        XCTAssertTrue(HomeHeroSlot.missing(for: title(url), in: cache).isEmpty, "coming back to Home needs no waiting")
    }

    func testTheHeroShowsWithoutAPictureThatDoesNotCome() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [SilentURLProtocol.self]
        let (cache, _) = try makeCache(session: URLSession(configuration: configuration))
        let started = ContinuousClock.now
        await HomeHeroSlot.prepare(title("https://launch.invalid/slow.png"), cache: cache, patience: .milliseconds(150))
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(5), "a server that never answers holds nothing up")
        await HomeHeroSlot.prepare(title(nil), cache: cache, patience: .seconds(60))
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(10), "no picture, nothing to wait for")
    }

    private func until(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while !condition() {
            guard ContinuousClock.now < deadline else { XCTFail("The window didn't get there"); throw URLError(.timedOut) }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}

/// Accepts every request and never answers.
private final class SilentURLProtocol: URLProtocol, @unchecked Sendable {
    override static func canInit(with request: URLRequest) -> Bool { true }
    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {}
    override func stopLoading() {}
}

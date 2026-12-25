import AppKit
import CryptoKit
import SwiftUI

/// Throwaway: says what the window, the sidebar and Home do during launch.
@MainActor
final class LaunchProbe: NSObject {
    static let shared = LaunchProbe()
    static let environment = ProcessInfo.processInfo.environment
    static let on = environment["CS_PROBE_TRACE"] != nil
    private static let start = ContinuousClock.now
    private var last: [String: String] = [:]
    private var link: CADisplayLink?
    private var tick = ContinuousClock.now
    private var ids: [ObjectIdentifier: Int] = [:]

    static func now() -> String {
        let c = (ContinuousClock.now - start).components
        return String(format: "%8.1f", Double(c.seconds) * 1000 + Double(c.attoseconds) / 1e15)
    }
    static func log(_ text: String) {
        guard on else { return }
        print("T \(now()) \(text)")
        fflush(stdout)
    }
    /// A body evaluation.
    static func hit(_ name: String) { log("body \(name)") }

    static func launched() {
        if let count = environment["CS_PROBE_SEED"].flatMap(Int.init) { seed(count); exit(0) }
        guard on else { return }
        log("reduceMotion \(NSWorkspace.shared.accessibilityDisplayShouldReduceMotion) reduceTransparency \(NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency)")
        log("epoch \(Date().timeIntervalSince1970)")
        shared.swizzle()
        shared.link = NSScreen.main?.displayLink(target: shared, selector: #selector(step))
        shared.link?.add(to: .main, forMode: .common)
        if environment["CS_PROBE_TABBAR"] == "1" {
            Task {
                try? await Task.sleep(for: .seconds(4))
                NSApp.windows.first { $0.isVisible && $0.frame.width > 300 }?.toggleTabBar(nil)
                log("toggled the tab bar")
            }
        }
    }

    private func note(_ key: String, _ value: String) {
        guard last[key] != value else { return }
        last[key] = value
        Self.log("\(key) = \(value)")
    }
    private func number(_ object: AnyObject) -> Int {
        let id = ObjectIdentifier(object)
        if let n = ids[id] { return n }
        ids[id] = ids.count
        return ids.count - 1
    }
    private func r(_ f: CGRect) -> String { String(format: "%.0f,%.0f %.0fx%.0f", f.minX, f.minY, f.width, f.height) }

    @objc private func step() {
        let gap = ContinuousClock.now - tick
        if gap > .milliseconds(60) { Self.log("STALL \(gap)") }
        note("library.version", "\(LibraryStore.shared.version)")
        note("engine", "\(AppState.shared.daemonState) usable=\(AppState.shared.isEngineBootstrapped)")
        for window in NSApp.windows where window.isVisible && window.frame.width > 300 {
            let w = "w\(number(window))"
            note("\(w).frame", r(window.frame) + " layout=" + r(window.contentLayoutRect) + " screen=" + r(window.screen?.frame ?? .zero))
            note("\(w).style", "title='\(window.title)' vis=\(window.titleVisibility.rawValue) transparent=\(window.titlebarAppearsTransparent) toolbar=\(window.toolbar?.isVisible ?? false) key=\(window.isKeyWindow) alpha=\(window.alphaValue) sheets=\(window.sheets.count)")
            var items: [String] = []
            for item in window.toolbar?.items ?? [] {
                var place = "-"
                if let view = item.view { place = r(view.convert(view.bounds, to: nil)) }
                items.append(String(item.itemIdentifier.rawValue.suffix(28)) + ":" + place)
            }
            note("\(w).items", items.joined(separator: " | "))
            if let content = window.contentView { walk(content, w, 0) }
        }
        tick = ContinuousClock.now
    }

    private func walk(_ view: NSView, _ w: String, _ depth: Int) {
        guard !view.isHidden else { return }
        if let split = view as? NSSplitView {
            let items = (split.delegate as? NSSplitViewController)?.splitViewItems ?? []
            var parts: [String] = split.subviews.map { r($0.frame) }
            for item in items { parts.append("min=\(Int(item.minimumThickness)) max=\(Int(item.maximumThickness)) collapsible=\(item.canCollapse) collapsed=\(item.isCollapsed)") }
            note("\(w).split\(number(split))", parts.joined(separator: " | "))
        }
        if let table = view as? NSTableView {
            let clip = table.enclosingScrollView?.contentView
            let where_ = table.convert(table.bounds, to: nil)
            let clipped = clip.map { r($0.bounds) } ?? "-", inset = Int(table.enclosingScrollView?.contentInsets.top ?? -1)
            note("\(w).table\(number(table))", "rows=\(table.numberOfRows) \(r(where_)) clip=\(clipped) inset=\(inset)")
            var rows: [(Int, String)] = []
            table.enumerateAvailableRowViews { row, index in
                let f = row.layer?.presentation()?.frame ?? row.frame
                let opacity = String(format: "%.2f", row.layer?.presentation()?.opacity ?? 1)
                let place = "\(index)#\(self.number(row)):\(Int(f.minY))+\(Int(f.height))"
                rows.append((index, place + "a\(opacity)s\(row.isSelected ? 1 : 0)e\(row.isEmphasized ? 1 : 0)'\(self.texts(row))'"))
            }
            rows.sort { $0.0 < $1.0 }
            note("\(w).rows\(number(table))", rows.map { $0.1 }.joined(separator: " "))
        } else if let scroll = view as? NSScrollView, scroll.frame.width > 500 {
            let f = scroll.convert(scroll.bounds, to: nil)
            if f.height > 330 {
                note("\(w).scroll\(number(scroll))", "\(r(f)) doc=\(r(scroll.documentView?.frame ?? .zero)) origin=\(Int(scroll.contentView.bounds.minY)) inset=\(Int(scroll.contentInsets.top)) safe=\(Int(scroll.safeAreaInsets.top)) scroller=\(scroll.verticalScroller?.isHidden == false)")
            }
        }
        for child in view.subviews { walk(child, w, depth + 1) }
    }
    private func texts(_ view: NSView) -> String {
        var out = (view as? NSTextField)?.stringValue ?? ""
        for child in view.subviews { out += texts(child) }
        return out
    }

    // MARK: table reloads

    private func swizzle() {
        func replace(_ cls: AnyClass, _ name: String, _ make: (IMP) -> Any) {
            guard let method = class_getInstanceMethod(cls, NSSelectorFromString(name)) else { return Self.log("no \(name)") }
            method_setImplementation(method, imp_implementationWithBlock(make(method_getImplementation(method))))
        }
        func tag(_ view: AnyObject, _ what: String) { MainActor.assumeIsolated { Self.log("table\(self.number(view)) \(what)") } }
        typealias Plain = @convention(c) (AnyObject, Selector) -> Void
        replace(NSTableView.self, "reloadData") { old in
            let block: @convention(block) (AnyObject) -> Void = { me in tag(me, "reloadData"); unsafeBitCast(old, to: Plain.self)(me, NSSelectorFromString("reloadData")) }
            return block
        }
        typealias Rows = @convention(c) (AnyObject, Selector, NSIndexSet, NSIndexSet) -> Void
        replace(NSTableView.self, "reloadDataForRowIndexes:columnIndexes:") { old in
            let block: @convention(block) (AnyObject, NSIndexSet, NSIndexSet) -> Void = { me, a, b in
                tag(me, "reloadRows \(a.count)"); unsafeBitCast(old, to: Rows.self)(me, NSSelectorFromString("reloadDataForRowIndexes:columnIndexes:"), a, b) }
            return block
        }
        typealias Item = @convention(c) (AnyObject, Selector, AnyObject?, Bool) -> Void
        replace(NSOutlineView.self, "reloadItem:reloadChildren:") { old in
            let block: @convention(block) (AnyObject, AnyObject?, Bool) -> Void = { me, a, b in
                tag(me, "reloadItem children=\(b)"); unsafeBitCast(old, to: Item.self)(me, NSSelectorFromString("reloadItem:reloadChildren:"), a, b) }
            return block
        }
        typealias Edit = @convention(c) (AnyObject, Selector, NSIndexSet, AnyObject?, UInt) -> Void
        for name in ["insertItemsAtIndexes:inParent:withAnimation:", "removeItemsAtIndexes:inParent:withAnimation:"] {
            replace(NSOutlineView.self, name) { old in
                let block: @convention(block) (AnyObject, NSIndexSet, AnyObject?, UInt) -> Void = { me, a, b, c in
                    tag(me, "\(name.prefix(11)) \(a.count) anim=\(c)"); unsafeBitCast(old, to: Edit.self)(me, NSSelectorFromString(name), a, b, c) }
                return block
            }
        }
    }

    // MARK: a made up library

    static func seed(_ count: Int) {
        let store = LibraryStore.shared
        let first = ["Quiet", "Red", "Copper", "Glass", "Winter", "Paper", "Cold", "Night", "Small", "Tin", "Slow", "Blue", "Lost", "Long", "Silver", "Hollow", "Bright", "Broken", "Last", "Wild"]
        let second = ["Orbit", "Horizon", "Moon", "Tide", "Signal", "Lanterns", "Ledger", "Ferry", "Giants", "Sky", "Light", "Harvest", "Season", "Way", "Harbour", "Crown", "River", "Station", "Garden", "Engine"]
        let genres = [["Science Fiction", "Drama"], ["Crime", "Thriller"], ["Romance", "Comedy"], ["Adventure", "Family"], ["Horror", "Mystery"]]
        do {
            let page = try store.pages().first?.id ?? store.createPage(named: "Friday Night"), page2 = try store.pages().dropFirst().first?.id ?? store.createPage(named: "With Dad")
            for i in (environment["CS_PROBE_FROM"].flatMap(Int.init) ?? 0)..<count {
                let date = Date().addingTimeInterval(-Double((i * 37) % 600 + 1) * 86_400)
                store.mutationClock = { date }
                let details = make(i, name: "\(first[i % 20]) \(second[(i / 20 + i) % 20])" + (i >= 400 ? " \(i / 400 + 1)" : ""), genres: genres[i % 5])
                let status: WatchType = [.completed, .planToWatch, .planToWatch, .watching, .planToWatch, .completed, .onHold, .planToWatch, .dropped, .planToWatch][i % 10]
                try store.upsertLibraryEntry(details: details, watchType: status)
                if i % 9 == 0 { try store.toggleFavorite(details: details) }
                if i % 10 == 0 || i % 10 == 5 { try store.setUserRating(details: details, rating: 5) }
                if i % 11 == 0 { try store.setPageMembership(pageID: i % 2 == 0 ? page : page2, details: details, isMember: true) }
                if i < 60, i % 10 == 3 { try store.recordProgress(details: details, episode: nil, progressSeconds: 2000, totalDurationSeconds: 6000) }
            }
            if environment["CS_PROBE_FROM"] == nil { for i in 0..<min(count, 400) { art(i) } }
            for i in 1000..<1040 where environment["CS_PROBE_FROM"] == nil { art(i) }
            print("SEEDED \(try store.counts())")
        } catch { print("SEED FAILED \(error)") }
    }
    static func make(_ i: Int, name: String, genres: [String]) -> DetailsDto {
        DetailsDto(provider: "Preview", providerId: "preview", url: "https://preview.invalid/\(i)", name: name, type: i % 3 == 0 ? "TvSeries" : "Movie",
                   posterUrl: "https://preview.invalid/\(i)-poster.png", backgroundPosterUrl: "https://preview.invalid/\(i)-wide.png", logoUrl: nil,
                   plot: "A \(genres[0].lowercased()) story about people who keep a promise that nobody else remembers, number \(i).", year: 1990 + i % 35, durationMinutes: 90 + i % 40,
                   score: 60 + i % 35, tags: genres, actors: [], contentRating: nil, comingSoon: false, episodes: [], movieData: "m")
    }
    private static func art(_ i: Int) {
        let folder = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("CloudStreamMac/images", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for (kind, w, h) in [("poster", 600, 900), ("wide", 1920, 1080)] {
            guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: w, pixelsHigh: h, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { continue }
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
            let hue = CGFloat((i * 37) % 100) / 100, rect = NSRect(x: 0, y: 0, width: w, height: h)
            NSGradient(starting: NSColor(hue: hue, saturation: 0.75, brightness: 0.25, alpha: 1), ending: NSColor(hue: (hue + 0.12).truncatingRemainder(dividingBy: 1), saturation: 0.55, brightness: 0.95, alpha: 1))!.draw(in: rect, angle: -90)
            NSColor(white: 1, alpha: 0.85).setFill()
            NSBezierPath(ovalIn: NSRect(x: w * 2 / 3, y: h / 2, width: w / 6, height: w / 6)).fill()
            ("\(i)" as NSString).draw(at: NSPoint(x: 30, y: 30), withAttributes: [.font: NSFont.boldSystemFont(ofSize: 120), .foregroundColor: NSColor.white])
            NSGraphicsContext.restoreGraphicsState()
            let url = "https://preview.invalid/\(i)-\(kind).png"
            let name = SHA256.hash(data: Data(url.utf8)).map { String(format: "%02x", $0) }.joined()
            try? bitmap.representation(using: .jpeg, properties: [.compressionFactor: 0.8])?.write(to: folder.appendingPathComponent("\(name).img"))
        }
    }

    // MARK: a made up homepage

    static let faked = environment["CS_PROBE_FAKE"] == "1"
    nonisolated static func providers() async throws -> [ProviderInfoDto] {
        try await Task.sleep(for: .milliseconds(80))
        return [ProviderInfoDto(name: "Preview", providerId: "preview", plugin: nil, mainUrl: "https://preview.invalid", language: "en", tvTypes: ["Movie"], hasMainPage: true, hasQuickSearch: false, vpnStatus: "None")]
    }
    nonisolated static func home() -> AsyncThrowingStream<HomeStreamEventDto, Error> {
        AsyncThrowingStream { continuation in
            Task {
                let lists = (0..<4).map { shelf in
                    HomePageListDto(name: ["Trending", "New", "Series", "Classics"][shelf], isHorizontal: false, items: (0..<10).map { n in
                        let i = 1000 + shelf * 10 + n
                        return SearchResultDto(name: "Home \(i)", url: "https://preview.invalid/\(i)", provider: "Preview", providerId: "preview", type: "Movie", posterUrl: "https://preview.invalid/\(i)-poster.png", quality: nil, score: 70, language: nil, episodes: nil, year: 2020, isMovie: true)
                    })
                }
                for (index, list) in lists.enumerated() {
                    try? await Task.sleep(for: .milliseconds(400))
                    continuation.yield(HomeStreamEventDto(type: "shelf", index: index, lists: [list]))
                }
                try? await Task.sleep(for: .milliseconds(200))
                continuation.yield(HomeStreamEventDto(type: "done", home: HomePageDto(provider: "Preview", providerId: "preview", page: 1, hasNext: false, lists: lists)))
                continuation.finish()
            }
        }
    }
}

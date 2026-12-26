import AppKit
import SwiftUI

func say(_ s: String) { print(s); fflush(stdout) }

struct SidebarLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        Label { configuration.title } icon: { Icon(icon: configuration.icon) }
    }

    private struct Icon: View {
        let icon: Configuration.Icon
        @Environment(\.appearsActive) private var appearsActive
        @Environment(\.backgroundProminence) private var backgroundProminence
        @Environment(\.colorScheme) private var colorScheme

        var body: some View {
            icon.foregroundStyle(SidebarLabelStyle.iconColor(
                appearsActive: appearsActive, onSelectionColor: backgroundProminence == .increased, isDark: colorScheme == .dark))
        }
    }

    /// As the system colours them: the accent, white on a selection in the
    /// accent, and grey while the window is inactive. The grey is a fixed one,
    /// because the label colours are mixed with the background too.
    static func iconColor(appearsActive: Bool, onSelectionColor: Bool, isDark: Bool) -> Color {
        guard appearsActive else { return Color(white: isDark ? 0.42 : 0.72) }
        return onSelectionColor ? .white : .accentColor
    }
}


struct Row: View {
    let n: Int
    var body: some View {
        let s = "square.fill"
        switch n {
        case 2: Label { Text("tint") } icon: { Image(systemName: s).foregroundStyle(.tint) }
        case 3: Label { Text("accentColor") } icon: { Image(systemName: s).foregroundStyle(Color.accentColor) }
        case 4: Label("monochrome", systemImage: s).symbolRenderingMode(.monochrome)
        case 5: Label { Text("palette") } icon: { Image(systemName: s).symbolRenderingMode(.palette).foregroundStyle(Color.accentColor, Color.accentColor) }
        case 6: Label("the fix 2", systemImage: "heart").labelStyle(SidebarLabelStyle())
        case 7: Label("the fix", systemImage: s).labelStyle(SidebarLabelStyle())
        case 8: Label("hierarchical", systemImage: s).symbolRenderingMode(.hierarchical)
        case 9: Label { Text("compositingGroup") } icon: { Image(systemName: s).compositingGroup() }
        case 10: Label { Text("tint group") } icon: { Image(systemName: s).foregroundStyle(.tint).compositingGroup() }
        case 11: Label { Text("nsaccent") } icon: { Image(systemName: s).foregroundStyle(Color(nsColor: .controlAccentColor)) }
        default: Label("plain \(n)", systemImage: s)
        }
    }
}

@MainActor @Observable final class Model {
    static let shared = Model()
    var selection: Int? = 0
    var sheet = false
    var disabled = false
    var hideBar = false
    var overlay = false
    var badge = 1
    var many = false
    var lock = false
}

enum SidebarLayout { static let minWidth: CGFloat = 230; static let idealWidth: CGFloat = 240; static let maxWidth: CGFloat = 300 }
struct SidebarPin: NSViewRepresentable {
    func makeNSView(context: Context) -> PinView { PinView() }

    func updateNSView(_ view: PinView, context: Context) {
        view.pin()
    }

    final class PinView: NSView {
        private weak var pinned: NSSplitViewItem?
        private var observations: [NSKeyValueObservation] = []

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            pin()
            // The split item may not be attached yet on first layout.
            DispatchQueue.main.async { [weak self] in self?.pin() }
        }

        func pin() {
            var ancestor = superview
            while let view = ancestor, !(view is NSSplitView) { ancestor = view.superview }
            guard let splitView = ancestor as? NSSplitView,
                  let controller = splitView.delegate as? NSSplitViewController,
                  let item = controller.splitViewItems.first(where: { isDescendant(of: $0.viewController.view) })
            else { return }
            enforce(on: item)
            guard pinned !== item else { return }
            pinned = item
            // SwiftUI rewrites these on its own updates, so re-assert each time.
            let reassert: @Sendable () -> Void = { [weak self] in
                DispatchQueue.main.async {
                    guard let self, let item = self.pinned else { return }
                    self.enforce(on: item)
                }
            }
            observations = [
                item.observe(\.canCollapse) { _, _ in reassert() },
                item.observe(\.isCollapsed) { _, _ in reassert() },
            ]
        }

        private func enforce(on item: NSSplitViewItem) {
            if item.canCollapse { item.canCollapse = false }
            if item.canCollapseFromWindowResize { item.canCollapseFromWindowResize = false }
            if item.isCollapsed { item.isCollapsed = false }
        }
    }
}

struct Side: View {
    @Bindable var m = Model.shared
    var body: some View {
        VStack(spacing: 0) {
            List(selection: $m.selection) {
                Section { ForEach(0..<2, id: \.self) { Row(n: $0).badge(m.badge).tag($0) } }
                Section("Library") { ForEach(2..<12, id: \.self) { Row(n: $0).badge(m.badge).tag($0) } }
                Section { ForEach(12..<(m.many ? 40 : 13), id: \.self) { Row(n: $0).tag($0) } }
            }.listStyle(.sidebar)
            Text("Me")
        }
    }
}

struct Root: View {
    @Bindable var m = Model.shared
    var body: some View {
        NavigationSplitView(columnVisibility: .constant(.all)) {
            Side().toolbar(removing: .sidebarToggle).background(SidebarPin().frame(width: 0, height: 0)).navigationSplitViewColumnWidth(min: 230, ideal: 240, max: 300)
        } detail: {
            NavigationStack {
                ScrollView { LinearGradient(colors: [.red, .orange, .purple], startPoint: .top, endPoint: .bottom).frame(height: 2500) }
                    .navigationTitle("Page").searchable(text: .constant(""))
            }
        }
        .navigationSplitViewStyle(.balanced)
        .disabled(m.disabled)
        .overlay { if m.overlay { Color.black.transition(.opacity) } }
        .overlay { if m.lock { Rectangle().fill(.ultraThickMaterial).ignoresSafeArea().transition(.opacity) } }
        .toolbar(m.hideBar ? .hidden : .automatic, for: .windowToolbar)
        .animation(.easeInOut(duration: 0.18), value: m.overlay)
        .sheet(isPresented: $m.sheet) { Text("Sheet").frame(width: 300, height: 200) }
        .frame(minWidth: 980, minHeight: 600)
    }
}

@MainActor enum Probe {
    static var main: NSWindow { NSApp.windows.first { $0.identifier?.rawValue.contains("main") == true || $0.contentViewController != nil && $0.frame.width >= 980 }! }

    static func outline(_ v: NSView) -> NSTableView? {
        if let t = v as? NSTableView { return t }
        for c in v.subviews { if let t = outline(c) { return t } }
        return nil
    }
    static func run(_ tool: String, _ args: [String]) {
        let p = Process(); p.executableURL = URL(fileURLWithPath: tool); p.arguments = args
        do { try p.run() } catch { say("cannot run \(tool)") ; return }
        p.waitUntilExit()
    }
    static func wait(_ s: Double) async { try? await Task.sleep(for: .seconds(s)) }

    /// One character a row: blue pixels in its first 45 points. '#' whole, '+' weak, '.' none.
    static func read(_ file: String, windowOnly: Bool) -> String {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: file)), let rep = NSBitmapImageRep(data: data),
              let table = outline(main.contentView!), let screen = NSScreen.screens.first else { return "no picture" }
        let w = main.frame
        let scale = windowOnly ? CGFloat(rep.pixelsWide) / w.width : CGFloat(rep.pixelsWide) / screen.frame.width
        var out = ""
        for row in 0..<table.numberOfRows {
            guard table.rowView(atRow: row, makeIfNecessary: false) != nil else { continue }
            guard table.visibleRect.contains(table.rect(ofRow: row).insetBy(dx: 0, dy: 8)) || !table.rect(ofRow: row).isEmpty && table.visibleRect.intersects(table.rect(ofRow: row)) else { continue }
            let r = table.convert(table.rect(ofRow: row), to: nil)
            let x0 = r.minX + (windowOnly ? 0 : w.minX), yTop = windowOnly ? w.height - r.maxY : screen.frame.height - (w.minY + r.maxY)
            var most = 0.0
            for y in stride(from: yTop + 6, to: yTop + r.height - 6, by: 1) {
                for x in stride(from: x0 + 12, to: x0 + 45, by: 1) {
                    if let c = rep.colorAt(x: Int(x * scale), y: Int(y * scale))?.usingColorSpace(.sRGB) { most = max(most, Double(c.blueComponent - c.redComponent)) }
                }
            }
            out += most > 0.5 ? "#" : most > 0.12 ? "+" : "."
        }
        return out
    }
    static var shots = 0
    static func look(_ name: String, picture: Bool = false) async {
        shots += 1
        let a = "/tmp/shots/\(shots)-w.png", b = "/tmp/shots/\(shots)-s.png"
        run("/usr/sbin/screencapture", ["-x", "-o", "-l\(main.windowNumber)", a])
        run("/usr/sbin/screencapture", ["-x", b])
        let line = "window \(read(a, windowOnly: true))  screen \(read(b, windowOnly: false))"
        say("\(shots) \(name.padding(toLength: 34, withPad: " ", startingAt: 0)) \(line) key=\(main.isKeyWindow) active=\(NSApp.isActive)")
        if picture { say("PICTURE \(shots)") }
    }

    static func dump(_ l: CALayer, _ depth: Int) {
        var s = String(repeating: "  ", count: depth) + String(describing: type(of: l)) + " \(Int(l.frame.width))x\(Int(l.frame.height)) op=\(l.opacity)"
        if let d = l.delegate { s += " d=\(type(of: d))" }
        if let f = l.compositingFilter { s += " comp=\(f)" }
        if let f = l.filters, !f.isEmpty { s += " filters=\(f)" }
        if let f = l.backgroundFilters, !f.isEmpty { s += " bg=\(f)" }
        if let c = l.backgroundColor { s += " back=\(c.components ?? [])" }
        if let c = l.contents { s += " contents=\(type(of: c))" }
        if l.isHidden { s += " HIDDEN" }
        if l.mask != nil { s += " mask" }
        for k in ["contentsMultiplyColor", "allowsGroupBlending", "createsCompositingGroup", "groupName", "captureOnly", "disablesOccludedBackdropBlurs", "contentsSwizzle"] where l.responds(to: NSSelectorFromString(k)) {
            if let v = l.value(forKey: k) as? Bool, v { s += " \(k)" }
        }
        if let k = l.animationKeys(), !k.isEmpty { s += " anim=\(k)" }
        say(s)
        l.sublayers?.forEach { dump($0, depth + 1) }
    }
    static func dumpRow(_ row: Int) {
        guard let t = outline(main.contentView!), let r = t.rowView(atRow: row, makeIfNecessary: false), let l = r.layer else { say("no row \(row)"); return }
        say("LAYERS row \(row)"); dump(l, 0)
    }

    static func flags(_ l: CALayer) -> String {
        var s = String(describing: type(of: l)); if let d = l.delegate { s += "/" + String(String(describing: type(of: d)).prefix(48)) }
        s += " \(Int(l.bounds.width))x\(Int(l.bounds.height))"
        if l.opacity != 1 { s += " op=\(l.opacity)" }
        if l.mask != nil { s += " MASK" }
        if l.cornerRadius != 0 { s += " r=\(l.cornerRadius)" }
        if l.masksToBounds { s += " clip" }
        if l.shouldRasterize { s += " raster" }
        if let f = l.compositingFilter { s += " comp=\(f)" }
        if let f = l.filters, !f.isEmpty { s += " filters=\(f)" }
        for k in ["createsCompositingGroup", "allowsGroupBlending"] where (l.value(forKey: k) as? Bool) == true { s += " " + k }
        if let k = l.animationKeys(), !k.isEmpty { s += " anim=\(k)" }
        return s
    }
    static func chain() -> [CALayer] {
        var a: [CALayer] = []; var l = outline(main.contentView!)?.layer
        while let x = l { a.append(x); l = x.superlayer }
        return a
    }
    static func sayChain(_ n: String) { say("CHAIN \(n)"); for l in chain() { say("  " + flags(l)) } }
    static func front() async { run("/usr/bin/osascript", ["-e", "tell application \"System Events\" to set frontmost of process \"Mini\" to true"]); main.makeKeyAndOrderFront(nil); await wait(0.8) }

    static func go() async {
        try? FileManager.default.createDirectory(atPath: "/tmp/shots", withIntermediateDirectories: true)
        let m = Model.shared
        await wait(2)
        NSApp.activate(); main.makeKeyAndOrderFront(nil); main.setFrame(NSRect(x: 20, y: 60, width: 990, height: 640), display: true)
        await wait(1)
        await front()
        await look("start")
        var normal = chain().map(flags)
        /// Says what the layers above the list have that they hadn't.
        func after(_ n: String) async {
            await look(n)
            let now = chain().map(flags)
            for line in now where !normal.contains(line) { say("     new  " + line) }
        }
        let list = outline(main.contentView!)!
        var up: NSView? = list; while let v = up, !(v is NSSplitView) { up = v.superview }
        let split = up as! NSSplitView, controller = split.delegate as! NSSplitViewController, item = controller.splitViewItems[0]
        say("item canCollapse=\(item.canCollapse) min=\(item.minimumThickness) max=\(item.maximumThickness)")
        let small = NSRect(x: 20, y: 60, width: 990, height: 640)
        // The sidebar starts to close and the pin opens it again.
        for (n, act) in [("animator collapse", { item.canCollapse = true; item.animator().isCollapsed = true }),
                         ("toggleSidebar", { item.canCollapse = true; controller.toggleSidebar(nil) }),
                         ("plain collapse", { item.canCollapse = true; item.isCollapsed = true }),
                         ("divider to 0", { item.canCollapse = true; split.setPosition(0, ofDividerAt: 0) }),
                         ("animated divider", { item.canCollapse = true; split.animator().setPosition(0, ofDividerAt: 0) })] as [(String, () -> Void)] {
            act(); await wait(0.1); await after(n + ", 0.1 s"); await wait(1); await after(n + ", later")
        }
        for t in [0.05, 0.12, 0.2, 0.3] {
            item.canCollapse = true; controller.toggleSidebar(nil); await wait(t); item.canCollapse = true; controller.toggleSidebar(nil); await wait(1.2); await after("toggled twice \(t)")
        }
        m.lock = true; m.disabled = true; m.hideBar = true; await wait(1); m.lock = false; m.disabled = false; m.hideBar = false; await wait(1); await after("locked and opened")
        for _ in 0..<5 { m.lock.toggle(); m.hideBar.toggle(); await wait(0.08) }; m.lock = false; m.hideBar = false; await wait(1); await after("quick lock")
        for _ in 0..<6 { m.overlay.toggle(); m.hideBar.toggle(); await wait(0.07) }; m.overlay = false; m.hideBar = false; await wait(1); await after("quick still")
        main.minSize = NSSize(width: 300, height: 300); main.contentMinSize = main.minSize
        main.setFrame(NSRect(x: 20, y: 60, width: 420, height: 500), display: true, animate: true); await wait(1); await after("small window"); main.setFrame(small, display: true, animate: true); await wait(1); await after("wide again")
        main.toggleFullScreen(nil); await wait(3); await after("full screen"); m.overlay = true; m.hideBar = true; await wait(0.5); m.overlay = false; m.hideBar = false; await wait(1); await after("still in full screen")
        main.toggleFullScreen(nil); await wait(0.4); controller.toggleSidebar(nil); await wait(3); await front(); normal = normal.map { $0 }; await after("left full screen")
        main.orderOut(nil); await wait(1); m.badge += 1; await front(); await after("closed and shown")
        list.window?.makeFirstResponder(list); await wait(0.3); await after("list focused")
        for v in [true, false] { run("/usr/bin/defaults", ["write", "com.apple.universalaccess", "reduceTransparency", "-bool", v ? "true" : "false"]); await wait(1.5); await after("reduce transparency \(v)") }
        sayChain("end")
        exit(0)
    }
}

final class Delegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ n: Notification) { Task { @MainActor in await Probe.go() } }
}

@main struct Mini: App {
    @NSApplicationDelegateAdaptor(Delegate.self) var d
    var body: some Scene { WindowGroup(id: "main") { Root() }.windowResizability(.contentMinSize).windowToolbarStyle(.unified(showsTitle: true)) }
}

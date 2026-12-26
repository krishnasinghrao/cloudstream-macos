import AppKit
import SwiftUI

func say(_ s: String) { print(s); fflush(stdout) }

struct Row: View {
    let n: Int
    var body: some View {
        let s = "square.fill"
        switch n {
        case 2: Label { Text("tint") } icon: { Image(systemName: s).foregroundStyle(.tint) }
        case 3: Label { Text("accentColor") } icon: { Image(systemName: s).foregroundStyle(Color.accentColor) }
        case 4: Label("monochrome", systemImage: s).symbolRenderingMode(.monochrome)
        case 5: Label { Text("palette") } icon: { Image(systemName: s).symbolRenderingMode(.palette).foregroundStyle(Color.accentColor, Color.accentColor) }
        case 6: Label("itemTint fixed", systemImage: s).listItemTint(.fixed(Color.accentColor))
        case 7: Label("itemTint preferred", systemImage: s).listItemTint(.preferred(Color.accentColor))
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
            Side().toolbar(removing: .sidebarToggle).navigationSplitViewColumnWidth(min: 230, ideal: 240, max: 300)
        } detail: {
            NavigationStack {
                ScrollView { LinearGradient(colors: [.red, .orange, .purple], startPoint: .top, endPoint: .bottom).frame(height: 2500) }
                    .navigationTitle("Page").searchable(text: .constant(""))
            }
        }
        .navigationSplitViewStyle(.balanced)
        .disabled(m.disabled)
        .overlay { if m.overlay { Color.black.transition(.opacity) } }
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
        await look("start", picture: true)
        dumpRow(1); sayChain("start")
        // Each layer above the list made a group of its own, one at a time.
        for (i, l) in chain().enumerated() {
            CATransaction.begin(); CATransaction.setDisableActions(true); l.opacity = 0.99; CATransaction.commit(); await wait(0.3)
            let who = String(flags(l).prefix(60))
            await look("group \(i) " + who, picture: i == 3)
            l.opacity = 1; await wait(0.1)
        }
        await look("groups undone")
        let list = outline(main.contentView!)!
        main.setFrame(NSRect(x: 20, y: 60, width: 990, height: 600), display: true)
        m.many = true; await wait(1); await look("long list"); sayChain("long list")
        list.enclosingScrollView!.contentView.scroll(to: NSPoint(x: 0, y: 100)); list.enclosingScrollView!.reflectScrolledClipView(list.enclosingScrollView!.contentView); await wait(1)
        await look("scrolled", picture: true); sayChain("scrolled")
        m.many = false; await wait(1); await look("short again")
        let other = NSWindow(contentRect: NSRect(x: 600, y: 300, width: 300, height: 200), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        other.isReleasedWhenClosed = false
        other.makeKeyAndOrderFront(nil); await wait(1); await look("other window key"); other.orderOut(nil); await front(); await look("back from other window")
        run("/usr/bin/open", ["-a", "Mission Control"]); await wait(1.5); await look("Mission Control"); sayChain("Mission Control")
        run("/usr/bin/open", ["-a", "Mission Control"]); await wait(1.5); await front(); await look("back from Mission Control")
        for i in 0..<4 { run("/usr/bin/open", ["-a", "Mission Control"]); await wait(0.15 + Double(i) * 0.1); m.badge += 1; run("/usr/bin/open", ["-a", "Mission Control"]); await wait(1) }
        await front(); await look("back from quick Mission Control")
        m.sheet = true; await wait(1); m.sheet = false; await wait(1); await look("after sheet")
        m.disabled = true; m.overlay = true; m.hideBar = true; await wait(1); m.disabled = false; m.overlay = false; m.hideBar = false; await wait(1); await look("after overlay")
        for i in 0..<13 { m.selection = i; await wait(0.03) }; m.selection = 0; await wait(0.5); await look("after quick selection")
        main.miniaturize(nil); await wait(2); main.deminiaturize(nil); await wait(1); await front(); await look("after the Dock")
        NSApp.presentationOptions = [.hideDock, .hideMenuBar]
        let still = NSWindow(contentRect: NSScreen.main!.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        still.isReleasedWhenClosed = false; still.backgroundColor = .black; still.collectionBehavior = [.fullScreenAuxiliary, .moveToActiveSpace]
        still.alphaValue = 0; still.makeKeyAndOrderFront(nil); await NSAnimationContext.runAnimationGroup { $0.duration = 0.2; still.animator().alphaValue = 1 }
        await wait(3); m.badge += 1; NSApp.presentationOptions = []; still.orderOut(nil); await front(); await look("after still")
        for look2: String in ["NSAppearanceNameDarkAqua", "NSAppearanceNameAqua", "NSAppearanceNameDarkAqua"] { NSApp.appearance = NSAppearance(named: .init(look2)); await wait(0.8); await look(look2, picture: look2.contains("Dark")) }
        main.toggleFullScreen(nil); await wait(3); sayChain("full screen"); main.toggleFullScreen(nil); await wait(3); await front(); await look("after full screen")
        run("/usr/bin/pmset", ["displaysleepnow"]); await wait(4); run("/usr/bin/caffeinate", ["-u", "-t", "2"]); await wait(1); await front(); await look("after display sleep")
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

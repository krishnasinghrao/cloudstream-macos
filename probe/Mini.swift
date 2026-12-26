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
}

struct Side: View {
    @Bindable var m = Model.shared
    var body: some View {
        VStack(spacing: 0) {
            List(selection: $m.selection) {
                Section { ForEach(0..<2, id: \.self) { Row(n: $0).badge(m.badge).tag($0) } }
                Section("Library") { ForEach(2..<12, id: \.self) { Row(n: $0).badge(m.badge).tag($0) } }
                Section { Row(n: 12).tag(12) }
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
            if let v = l.value(forKey: k) { s += " \(k)=\(String(describing: v).prefix(120))" }
        }
        if let k = l.animationKeys(), !k.isEmpty { s += " anim=\(k)" }
        say(s)
        l.sublayers?.forEach { dump($0, depth + 1) }
    }
    static func dumpRow(_ row: Int) {
        guard let t = outline(main.contentView!), let r = t.rowView(atRow: row, makeIfNecessary: false), let l = r.layer else { say("no row \(row)"); return }
        say("LAYERS row \(row)"); dump(l, 0)
    }

    static func go() async {
        try? FileManager.default.createDirectory(atPath: "/tmp/shots", withIntermediateDirectories: true)
        let m = Model.shared
        await wait(2)
        NSApp.activate(); main.makeKeyAndOrderFront(nil); main.setFrame(NSRect(x: 20, y: 60, width: 990, height: 640), display: true)
        await wait(1)
        await look("start", picture: true)
        for r in 0..<14 where r < 8 { dumpRow(r) }
        func back(_ n: String) async { NSApp.activate(); main.makeKeyAndOrderFront(nil); await wait(1.2); await look("after " + n) }

        let other = NSWindow(contentRect: NSRect(x: 600, y: 300, width: 300, height: 200), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        other.isReleasedWhenClosed = false; other.collectionBehavior = [.fullScreenPrimary]
        other.makeKeyAndOrderFront(nil); await wait(1); await look("other window key"); other.orderOut(nil); await back("other window")
        run("/usr/bin/open", ["-a", "Finder"]); await wait(1.5); await look("other app active"); dumpRow(1); await back("other app")
        for i in 0..<13 { m.selection = i; await wait(0.03) }
        m.selection = 0; await back("quick selection")
        for _ in 0..<20 { m.badge += 1; await wait(0.02) }; await back("badges")
        m.sheet = true; await wait(1); await look("sheet"); m.sheet = false; await back("sheet")
        m.disabled = true; m.overlay = true; m.hideBar = true; await wait(1); await look("overlay, disabled"); m.disabled = false; m.overlay = false; m.hideBar = false; await back("overlay")
        run("/usr/bin/open", ["-a", "Mission Control"]); await wait(2); await look("Mission Control", picture: true)
        run("/usr/bin/open", ["-a", "Mission Control"]); await wait(1.5); await back("Mission Control")
        NSApp.appearance = NSAppearance(named: .darkAqua); await wait(1); await look("dark", picture: true); dumpRow(1); dumpRow(2)
        NSApp.appearance = NSAppearance(named: .aqua); await wait(1); await look("light")
        NSApp.appearance = NSAppearance(named: .darkAqua); await wait(1); await look("dark again")
        main.miniaturize(nil); await wait(2); main.deminiaturize(nil); await wait(1); await back("the Dock")
        NSApp.hide(nil); await wait(1.5); NSApp.unhide(nil); await wait(1); await back("hidden")
        main.orderOut(nil); await wait(2); await back("order out")
        let cover = NSWindow(contentRect: NSScreen.main!.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        cover.isReleasedWhenClosed = false; cover.backgroundColor = .black; cover.level = .floating
        cover.orderFront(nil); await wait(6); await look("covered"); m.badge += 1; m.selection = 5; await wait(1); cover.orderOut(nil); await back("covered"); m.selection = 0
        main.toggleFullScreen(nil); await wait(3); await look("full screen", picture: true)
        main.toggleFullScreen(nil); await wait(3); await back("full screen")
        other.makeKeyAndOrderFront(nil); other.toggleFullScreen(nil); await wait(4); await look("other full screen"); m.badge += 1
        other.toggleFullScreen(nil); await wait(3); other.orderOut(nil); await back("other full screen")
        run("/usr/bin/sudo", ["-n", "/usr/bin/memory_pressure", "-S", "-l", "critical", "-s", "3"]); await wait(1); await back("memory pressure")
        run("/usr/bin/pmset", ["displaysleepnow"]); await wait(4); run("/usr/bin/caffeinate", ["-u", "-t", "2"]); await wait(2); await back("display sleep")
        for i in 0..<6 { main.setFrame(NSRect(x: 20, y: 60, width: 990 + Double(i % 2) * 20, height: 640), display: true); await wait(0.1) }
        await back("resizes")
        dumpRow(1)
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

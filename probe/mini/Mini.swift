import AppKit
import SwiftUI

let variant = ProcessInfo.processInfo.environment["V"] ?? "A"
let start = ContinuousClock.now
func say(_ s: String) { let c = (ContinuousClock.now - start).components; print(String(format: "%7.0f", Double(c.seconds) * 1000 + Double(c.attoseconds) / 1e15), s); fflush(stdout) }

@MainActor @Observable final class Model { static let shared = Model(); var tick = 0 }

struct Pin: NSViewRepresentable {
    var sync = false
    func makeNSView(context: Context) -> PinView { let v = PinView(); v.sync = sync; return v }
    func updateNSView(_ v: PinView, context: Context) { v.pin() }
    final class PinView: NSView {
        var sync = false
        weak var pinned: NSSplitViewItem?
        var observations: [NSKeyValueObservation] = []
        override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); pin(); DispatchQueue.main.async { [weak self] in self?.pin() } }
        func pin() {
            var a = superview
            while let v = a, !(v is NSSplitView) { a = v.superview }
            guard let split = a as? NSSplitView, let c = split.delegate as? NSSplitViewController,
                  let item = c.splitViewItems.first(where: { isDescendant(of: $0.viewController.view) }) else { return }
            enforce(item)
            guard pinned !== item else { return }
            pinned = item
            let now = sync
            let again: @Sendable () -> Void = { [weak self] in
                if now { MainActor.assumeIsolated { if let self, let i = self.pinned { self.enforce(i) } } }
                else { DispatchQueue.main.async { if let self, let i = self.pinned { self.enforce(i) } } }
            }
            observations = [item.observe(\.canCollapse) { _, _ in again() }, item.observe(\.isCollapsed) { _, _ in again() },
                            item.observe(\.minimumThickness) { _, _ in again() }, item.observe(\.maximumThickness) { _, _ in again() }]
        }
        func enforce(_ item: NSSplitViewItem) {
            if item.canCollapse { item.canCollapse = false }
            if item.canCollapseFromWindowResize { item.canCollapseFromWindowResize = false }
            if item.minimumThickness != 230 { item.minimumThickness = 230 }
            if item.maximumThickness != 300 { item.maximumThickness = 300 }
            if item.isCollapsed { item.isCollapsed = false }
        }
    }
}

struct Side: View {
    var body: some View {
        List(selection: .constant(1 as Int?)) {
            ForEach(0..<12, id: \.self) { Label("Plan to Watch \($0)", systemImage: "star").badge(200).tag($0) }
        }.listStyle(.sidebar)
    }
}

struct Root: View {
    @State private var visibility = NavigationSplitViewVisibility.all
    @ViewBuilder var side: some View {
        switch variant {
        case "A": Side().navigationSplitViewColumnWidth(min: 230, ideal: 240, max: 300).toolbar(removing: .sidebarToggle).background(Pin().frame(width: 0, height: 0))
        case "B", "C", "F": Side().navigationSplitViewColumnWidth(min: 230, ideal: 240, max: 300).toolbar(removing: .sidebarToggle)
        case "D": Side().toolbar(removing: .sidebarToggle).navigationSplitViewColumnWidth(min: 230, ideal: 240, max: 300)
        case "E", "J": Side().navigationSplitViewColumnWidth(min: 230, ideal: 240, max: 300)
        case "G": Side().frame(minWidth: 230, idealWidth: 240, maxWidth: 300).navigationSplitViewColumnWidth(min: 230, ideal: 240, max: 300).toolbar(removing: .sidebarToggle)
        case "H": Side().navigationSplitViewColumnWidth(min: 230, ideal: 240, max: 300).toolbar(removing: .sidebarToggle).background(Pin(sync: true).frame(width: 0, height: 0))
        case "I": Side().navigationSplitViewColumnWidth(240).toolbar(removing: .sidebarToggle)
        case "K": Side().toolbar(removing: .sidebarToggle).background(Pin().frame(width: 0, height: 0)).navigationSplitViewColumnWidth(min: 230, ideal: 240, max: 300)
        default: Side()
        }
    }
    var detail: some View {
        NavigationStack { ScrollView { Color.gray.frame(height: 1500) }.navigationTitle("Home").searchable(text: .constant("")) }
    }
    var split: some View {
        Group {
            switch variant {
            case "C", "J": NavigationSplitView { side } detail: { detail }
            case "F": NavigationSplitView(columnVisibility: $visibility) { side } detail: { detail }
            default: NavigationSplitView(columnVisibility: .constant(.all)) { side } detail: { detail }
            }
        }
    }
    var body: some View {
        let tick = Model.shared.tick
        let _ = say("root \(tick)")
        split.navigationSplitViewStyle(.balanced)
            .overlay(alignment: .bottom) { if tick == 99 { Text("x") } }
            .animation(.easeInOut(duration: 0.2), value: tick == 98)
    }
}

final class Watch: NSObject {
    var last = "", link: CADisplayLink?
    @MainActor func go() { link = NSScreen.main?.displayLink(target: self, selector: #selector(step)); link?.add(to: .main, forMode: .common) }
    @MainActor @objc func step() {
        for w in NSApp.windows where w.isVisible && w.frame.width > 300 { if let c = w.contentView { walk(c) } }
    }
    @MainActor func walk(_ v: NSView) {
        if let s = v as? NSSplitView, let i = (s.delegate as? NSSplitViewController)?.splitViewItems.first {
            let text = "SIDEBAR \(Int(i.viewController.view.frame.width)) min=\(Int(i.minimumThickness)) max=\(Int(i.maximumThickness)) cc=\(i.canCollapse)"
            if text != last { last = text; say(text) }
        }
        v.subviews.forEach(walk)
    }
}

final class Delegate: NSObject, NSApplicationDelegate {
    let watch = Watch()
    func applicationDidFinishLaunching(_ n: Notification) {
        NSApp.setActivationPolicy(.regular); NSApp.activate()
        watch.go()
        Task { @MainActor in
            for _ in 0..<5 { try? await Task.sleep(for: .milliseconds(300)); Model.shared.tick += 1 }
            try? await Task.sleep(for: .milliseconds(400)); NSApp.terminate(nil)
        }
    }
}

@main struct Mini: App {
    @NSApplicationDelegateAdaptor(Delegate.self) var delegate
    var body: some Scene {
        WindowGroup { Root().frame(minWidth: 980, minHeight: 600) }
            .windowResizability(.contentMinSize).windowToolbarStyle(.unified(showsTitle: true)).defaultSize(width: 1280, height: 800)
    }
}

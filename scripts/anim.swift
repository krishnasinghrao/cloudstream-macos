import AppKit
// Does an animated resize hold the main run loop's display link?
let app = NSApplication.shared; app.setActivationPolicy(.regular)
print("reduce motion", NSWorkspace.shared.accessibilityDisplayShouldReduceMotion, "auto anims", UserDefaults.standard.object(forKey: "NSAutomaticWindowAnimationsEnabled") ?? "unset", "resize time", UserDefaults.standard.object(forKey: "NSWindowResizeTime") ?? "unset")
final class T: NSObject { var at: [Double] = []; @objc func tick(_ l: CADisplayLink) { at.append(CACurrentMediaTime()) } }
let t = T()
let w = NSWindow(contentRect: NSRect(x: 200, y: 200, width: 870, height: 490), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
w.makeKeyAndOrderFront(nil); app.activate(ignoringOtherApps: true)
let l = w.contentView!.displayLink(target: t, selector: #selector(T.tick(_:))); l.add(to: .main, forMode: .common)
func run(_ s: Double) { let e = Date().addingTimeInterval(s); while Date() < e { if let ev = app.nextEvent(matching: .any, until: Date().addingTimeInterval(0.01), inMode: .default, dequeue: true) { app.sendEvent(ev) } } }
run(1)
for (n, h) in [("animated", 364.0), ("animated", 490.0), ("animated", 700.0), ("at once", 364.0), ("at once", 490.0)] {
    let from = t.at.count, a = CACurrentMediaTime()
    w.setFrame(NSRect(x: 200, y: 200, width: 870, height: h), display: true, animate: n == "animated")
    let b = CACurrentMediaTime(); let during = t.at.count - from; run(0.6)
    let r = Array(t.at[max(0, from - 1)...]); let gap = zip(r, r.dropFirst()).map { $1 - $0 }.max() ?? 0
    print(n, Int(h), "call held", Int((b - a) * 1000), "ms, display ticks meanwhile", during, ", longest time without a tick", Int(gap * 1000), "ms")
}

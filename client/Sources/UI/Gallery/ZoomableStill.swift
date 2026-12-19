import AppKit
import SwiftUI

// MARK: - Zoom state

/// The still view's zoom, shared by the bar's buttons, the keyboard and the
/// scroll view that does the zooming (ADR-0024).
@MainActor
@Observable
final class StillZoom {
    /// Points per still pixel, as the scroll view magnifies.
    fileprivate(set) var magnification: CGFloat = 1
    fileprivate(set) var limits = StillZoomMath.Limits(fit: 1, minimum: 1, maximum: 8, actual: 0.5)
    /// Screen pixels per point, for "100%" meaning one still pixel per
    /// screen pixel.
    fileprivate(set) var backingScale: CGFloat = 2
    @ObservationIgnored fileprivate weak var view: StillScrollView?

    var isFitted: Bool { StillZoomMath.isClose(magnification, limits.fit) }
    var canZoomIn: Bool { magnification < limits.maximum && !StillZoomMath.isClose(magnification, limits.maximum) }
    var canZoomOut: Bool { magnification > limits.minimum && !StillZoomMath.isClose(magnification, limits.minimum) }

    /// "Fit", or the share of actual pixels shown ("150%").
    var label: String {
        isFitted ? "Fit" : "\(StillZoomMath.percent(magnification: magnification, backingScale: backingScale))%"
    }

    func zoomIn() { view?.zoom(by: StillZoomMath.step) }
    func zoomOut() { view?.zoom(by: 1 / StillZoomMath.step) }
    func fit() { view?.fit() }

    /// Fit when zoomed; actual pixels (or twice the fit, for a small still)
    /// when fitted.
    func toggleFit() {
        if isFitted { view?.zoomToDetail(around: nil) } else { view?.fit() }
    }
}

/// Zoom arithmetic, without AppKit (unit-tested).
enum StillZoomMath {
    /// Each ⌘+ or ⌘- multiplies or divides by this.
    static let step: CGFloat = 1.5
    /// Deepest zoom, as screen pixels per still pixel: 8 is 800%.
    static let deepest: CGFloat = 8

    struct Limits: Equatable {
        /// The whole still fits the view.
        var fit: CGFloat
        var minimum: CGFloat
        var maximum: CGFloat
        /// One still pixel per screen pixel.
        var actual: CGFloat
    }

    /// Magnifications for a still of `image` pixels in a view of `view`
    /// points on a screen of `backingScale`. A still smaller than the view
    /// is enlarged to fit; zooming out stops at the fit (or at actual size,
    /// whichever is smaller), zooming in at 800% or twice the fit.
    static func limits(image: CGSize, view: CGSize, backingScale: CGFloat) -> Limits {
        let scale = backingScale > 0 ? backingScale : 1
        guard image.width > 0, image.height > 0, view.width > 0, view.height > 0,
              image.width.isFinite, image.height.isFinite, view.width.isFinite, view.height.isFinite else {
            return Limits(fit: 1, minimum: 1, maximum: deepest / scale, actual: 1 / scale)
        }
        let fit = min(view.width / image.width, view.height / image.height)
        let actual = 1 / scale
        return Limits(fit: fit, minimum: min(fit, actual), maximum: max(fit * 2, deepest / scale), actual: actual)
    }

    static func clamp(_ magnification: CGFloat, _ limits: Limits) -> CGFloat {
        min(max(magnification, limits.minimum), limits.maximum)
    }

    /// Where a double-click or ⌘0 from the fit goes: actual pixels, or
    /// twice the fit when the still is already shown larger than that.
    static func detail(_ limits: Limits) -> CGFloat {
        clamp(limits.actual > limits.fit * 1.05 ? limits.actual : limits.fit * 2, limits)
    }

    static func percent(magnification: CGFloat, backingScale: CGFloat) -> Int {
        Int((magnification * max(backingScale, 1) * 100).rounded())
    }

    static func isClose(_ a: CGFloat, _ b: CGFloat) -> Bool {
        abs(a - b) <= max(abs(b), 0.0001) * 0.005
    }
}

// MARK: - View

/// The still, zoomable: pinch, ⌘+ ⌘- ⌘0, double-click to look closer or
/// fit again, drag or scroll to look around. An NSScrollView does the
/// magnifying, as Preview's does.
struct ZoomableStillView: NSViewRepresentable {
    let stillID: String
    let image: NSImage?
    /// The still's size in pixels: the document's size, so swapping a
    /// thumbnail for the full frame never moves the zoom.
    let pixelSize: CGSize
    let zoom: StillZoom
    var onClick: () -> Void = {}
    var onActivity: () -> Void = {}

    func makeNSView(context: Context) -> StillScrollView {
        let view = StillScrollView()
        view.zoomState = zoom
        zoom.view = view
        return view
    }

    func updateNSView(_ view: StillScrollView, context: Context) {
        view.onClick = onClick
        view.onActivity = onActivity
        view.zoomState = zoom
        zoom.view = view
        view.show(stillID: stillID, image: image, pixelSize: pixelSize)
    }
}

/// Keeps a still smaller than the view in its middle.
private final class CenteringClipView: NSClipView {
    override func constrainBoundsRect(_ proposedBounds: NSRect) -> NSRect {
        var rect = super.constrainBoundsRect(proposedBounds)
        guard let document = documentView else { return rect }
        if rect.width > document.frame.width { rect.origin.x = (document.frame.width - rect.width) / 2 }
        if rect.height > document.frame.height { rect.origin.y = (document.frame.height - rect.height) / 2 }
        return rect
    }
}

/// The still as a layer the size of its pixels; the scroll view scales it.
private final class StillDocumentView: NSView {
    weak var scroller: StillScrollView?
    private var dragStart: (point: NSPoint, origin: NSPoint)?

    override var isFlipped: Bool { true }
    override var wantsUpdateLayer: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.contentsGravity = .resize
        layer?.minificationFilter = .trilinear
        layer?.magnificationFilter = .linear
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func setImage(_ image: NSImage?) {
        layer?.contents = image
    }

    override func updateLayer() {}

    override func mouseDown(with event: NSEvent) {
        scroller?.onClick?()
        if event.clickCount == 2 {
            scroller?.doubleClick(at: convert(event.locationInWindow, from: nil))
            return
        }
        guard let clip = scroller?.contentView else { return }
        dragStart = (event.locationInWindow, clip.bounds.origin)
    }

    override func mouseDragged(with event: NSEvent) {
        guard let scroller, let start = dragStart, scroller.isZoomedIn else { return }
        let clip = scroller.contentView
        let scale = max(scroller.magnification, 0.0001)
        let dx = (event.locationInWindow.x - start.point.x) / scale
        let dy = (event.locationInWindow.y - start.point.y) / scale
        // Flipped document: dragging down shows what is above.
        clip.scroll(to: NSPoint(x: start.origin.x - dx, y: start.origin.y + dy))
        scroller.reflectScrolledClipView(clip)
        NSCursor.closedHand.set()
    }

    override func mouseUp(with event: NSEvent) {
        dragStart = nil
        window?.invalidateCursorRects(for: self)
    }

    override func resetCursorRects() {
        if scroller?.isZoomedIn == true { addCursorRect(visibleRect, cursor: .openHand) }
    }
}

/// Magnifies the still between its fit and 800%, keeps the fit while the
/// view resizes, and reports the zoom to `StillZoom`.
final class StillScrollView: NSScrollView {
    weak var zoomState: StillZoom?
    var onClick: (() -> Void)?
    var onActivity: (() -> Void)?
    private let document = StillDocumentView(frame: NSRect(x: 0, y: 0, width: 16, height: 9))
    private var stillID: String?
    private var pixelSize = CGSize(width: 16, height: 9)
    /// Follows the fit when the view resizes, until someone zooms.
    private var followsFit = true
    private var tracking: NSTrackingArea?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        contentView = CenteringClipView()
        drawsBackground = false
        contentView.drawsBackground = false
        hasHorizontalScroller = true
        hasVerticalScroller = true
        autohidesScrollers = true
        scrollerStyle = .overlay
        allowsMagnification = true
        usesPredominantAxisScrolling = false
        document.scroller = self
        documentView = document
        NotificationCenter.default.addObserver(self, selector: #selector(liveMagnifyEnded),
                                               name: NSScrollView.didEndLiveMagnifyNotification, object: self)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    var isZoomedIn: Bool {
        guard let limits = zoomState?.limits else { return false }
        return magnification > limits.fit && !StillZoomMath.isClose(magnification, limits.fit)
    }

    private var limits: StillZoomMath.Limits {
        StillZoomMath.limits(image: pixelSize, view: bounds.size, backingScale: window?.backingScaleFactor ?? 2)
    }

    /// A new still starts fitted; the same still keeps its zoom when its
    /// full frame replaces the thumbnail.
    func show(stillID: String, image: NSImage?, pixelSize: CGSize) {
        document.setImage(image)
        let size = CGSize(width: max(1, pixelSize.width), height: max(1, pixelSize.height))
        guard stillID != self.stillID || size != self.pixelSize else { return }
        self.stillID = stillID
        self.pixelSize = size
        document.frame = NSRect(origin: .zero, size: size)
        followsFit = true
        applyLimits()
    }

    override func layout() {
        super.layout()
        applyLimits()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        applyLimits()
    }

    private func applyLimits() {
        let limits = limits
        minMagnification = limits.minimum
        maxMagnification = limits.maximum
        if followsFit {
            if magnification != limits.fit { magnification = limits.fit }
        } else {
            let clamped = StillZoomMath.clamp(magnification, limits)
            if clamped != magnification { magnification = clamped }
        }
        report()
    }

    func zoom(by factor: CGFloat) {
        set(StillZoomMath.clamp(magnification * factor, limits), around: nil)
    }

    func fit() {
        followsFit = true
        magnification = limits.fit
        report()
    }

    func zoomToDetail(around point: NSPoint?) {
        set(StillZoomMath.detail(limits), around: point)
    }

    func doubleClick(at point: NSPoint) {
        if isZoomedIn { fit() } else { zoomToDetail(around: point) }
    }

    /// `point` in the still's own coordinates; the middle of what shows
    /// when nil.
    private func set(_ value: CGFloat, around point: NSPoint?) {
        let visible = contentView.bounds
        let center = point ?? NSPoint(x: visible.midX, y: visible.midY)
        setMagnification(value, centeredAt: center)
        followsFit = StillZoomMath.isClose(magnification, limits.fit)
        report()
    }

    override func magnify(with event: NSEvent) {
        super.magnify(with: event)
        followsFit = StillZoomMath.isClose(magnification, limits.fit)
        report()
    }

    override func smartMagnify(with event: NSEvent) {
        doubleClick(at: document.convert(event.locationInWindow, from: nil))
    }

    @objc private func liveMagnifyEnded(_ note: Notification) {
        followsFit = StillZoomMath.isClose(magnification, limits.fit)
        report()
    }

    private func report() {
        guard let zoomState else { return }
        let limits = limits
        if zoomState.limits != limits { zoomState.limits = limits }
        if zoomState.magnification != magnification { zoomState.magnification = magnification }
        let scale = window?.backingScaleFactor ?? 2
        if zoomState.backingScale != scale { zoomState.backingScale = scale }
        window?.invalidateCursorRects(for: document)
    }

    // Pointer movement keeps the viewer's bar showing on the full screen.
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect], owner: self)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        onActivity?()
    }
}

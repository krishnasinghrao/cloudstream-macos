import Foundation

/// Canonical subtitle-color presets shared by Settings and the player popover.
///
/// mpv's `sub-color`/`sub-back-color` expect `#RRGGBBAA`.
enum SubtitleColor {
    static let white = "#FFFFFFFF"
    static let yellow = "#FFFF00FF"
    static let cyan = "#00FFFFFF"
    static let green = "#00FF00FF"

    static let presets: [(name: String, color: String)] = [
        ("White", white),
        ("Yellow", yellow),
        ("Cyan", cyan),
        ("Green", green),
    ]
}

/// One subtitle styling bundle: what Settings sliders/popover edit and what
/// `MetalVideoView.setSubtitleStyle` forwards to mpv. Colors are canonical
/// `#RRGGBBAA` strings by the time they get here.
struct SubtitleStyle: Equatable, Sendable {
    var fontSize: Double
    var outlineWidth: Double
    var textColor: String?
    var backgroundColor: String?

    static let defaultFontSize: Double = 55
    static let defaultOutlineWidth: Double = 3

    init(
        fontSize: Double? = nil,
        outlineWidth: Double? = nil,
        textColor: String? = nil,
        backgroundColor: String? = nil,
    ) {
        self.fontSize = fontSize ?? Self.defaultFontSize
        self.outlineWidth = outlineWidth ?? Self.defaultOutlineWidth
        self.textColor = textColor
        self.backgroundColor = backgroundColor
    }
}

import XCTest
@testable import CloudStream

final class SubtitleStyleTests: XCTestCase {
    func testAllPresetsAreOpaqueRGBA() {
        for (_, color) in SubtitleColor.presets {
            XCTAssertEqual(color.count, 9, "preset \(color) must be #RRGGBBAA")
            XCTAssertEqual(color.hasPrefix("#"), true)
            let alpha = color.suffix(2)
            XCTAssertEqual(alpha.lowercased(), "ff", "preset \(color) must be fully opaque")
        }
    }

    func testSubtitleStyleDefaults() {
        let style = SubtitleStyle()
        XCTAssertEqual(style.fontSize, 55)
        XCTAssertEqual(style.outlineWidth, 3)
    }
}

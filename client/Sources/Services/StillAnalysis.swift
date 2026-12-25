import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// What the gallery reads from a saved frame (ADR-0024, Part 2): the black
/// bars to trim, the name of its aspect ratio and its main colours. The
/// decisions are pure functions over pixel buffers, so tests can feed them
/// made-up frames; the Core Graphics helpers only fill those buffers.
enum StillAnalysis {
    /// A rectangle in pixels, origin at the top left (image order).
    struct Crop: Equatable, Sendable {
        var x: Int
        var y: Int
        var width: Int
        var height: Int
    }

    /// Brightest a bar pixel may be (luma, 0–255). Black lands near 0 once
    /// the video range is expanded; the headroom covers noise and the soft
    /// edge some encodes leave.
    static let barLuma: UInt8 = 24
    /// Share of a line's pixels allowed above `barLuma`.
    static let barNoise = 0.01
    /// Thinnest bar worth trimming, as a share of that side of the frame.
    static let minBarShare = 0.01
    /// Least share of each side the picture must keep after trimming.
    static let minPictureShare = 0.5

    // MARK: - Black bars

    /// The picture inside letterbox or pillarbox bars, or nil when there is
    /// nothing to trim. Bars are trimmed in pairs (top with bottom, left with
    /// right): a dark sky above one bar is part of the picture, so an
    /// uneven pair loses only the thinner bar's depth on both sides. A
    /// wholly dark frame is never trimmed.
    /// - Parameter luma: one byte per pixel, row by row from the top.
    static func letterboxCrop(luma: [UInt8], width: Int, height: Int) -> Crop? {
        guard width > 0, height > 0, luma.count >= width * height else { return nil }
        return luma.withUnsafeBufferPointer { pixels -> Crop? in
            let rowAllowance = Int(Double(width) * barNoise)
            let columnAllowance = Int(Double(height) * barNoise)
            func rowIsBar(_ y: Int) -> Bool {
                var bright = 0
                let start = y * width
                for x in 0..<width where pixels[start + x] > barLuma {
                    bright += 1
                    if bright > rowAllowance { return false }
                }
                return true
            }
            func columnIsBar(_ x: Int) -> Bool {
                var bright = 0
                for y in 0..<height where pixels[y * width + x] > barLuma {
                    bright += 1
                    if bright > columnAllowance { return false }
                }
                return true
            }
            guard let top = (0..<height).first(where: { !rowIsBar($0) }),
                  let bottom = (0..<height).reversed().first(where: { !rowIsBar($0) }) else { return nil }
            let left = (0..<width).first(where: { !columnIsBar($0) }) ?? 0
            let right = (0..<width).reversed().first(where: { !columnIsBar($0) }) ?? width - 1
            let vertical = cut(leading: top, trailing: height - 1 - bottom, side: height)
            let horizontal = cut(leading: left, trailing: width - 1 - right, side: width)
            guard vertical.leading + vertical.trailing + horizontal.leading + horizontal.trailing > 0 else { return nil }
            return Crop(x: horizontal.leading, y: vertical.leading,
                        width: width - horizontal.leading - horizontal.trailing,
                        height: height - vertical.leading - vertical.trailing)
        }
    }

    /// How much of one pair of bars to cut, or (0, 0).
    private static func cut(leading: Int, trailing: Int, side: Int) -> (leading: Int, trailing: Int) {
        let thinner = min(leading, trailing)
        let thicker = max(leading, trailing)
        guard thinner >= max(2, Int((Double(side) * minBarShare).rounded(.up))) else { return (0, 0) }
        // A few pixels' difference is the encode, not the picture: cut both
        // bars whole so no black line is left.
        let even = thicker - thinner <= max(4, thinner / 20)
        let first = even ? leading : thinner
        let second = even ? trailing : thinner
        guard Double(side - first - second) >= Double(side) * minPictureShare else { return (0, 0) }
        return (first, second)
    }

    // MARK: - Aspect ratio

    struct StandardRatio: Sendable, Equatable {
        let value: Double
        /// "2.39:1".
        let label: String
        /// What film people call it, when it has a name.
        let name: String?
    }

    static let standardRatios: [StandardRatio] = [
        .init(value: 4.0 / 3.0, label: "1.33:1", name: "4:3"),
        .init(value: 1.375, label: "1.37:1", name: "Academy"),
        .init(value: 1.43, label: "1.43:1", name: "IMAX"),
        .init(value: 1.66, label: "1.66:1", name: "European widescreen"),
        .init(value: 16.0 / 9.0, label: "1.78:1", name: "16:9"),
        .init(value: 1.85, label: "1.85:1", name: "Flat"),
        .init(value: 1.90, label: "1.90:1", name: "IMAX digital"),
        .init(value: 2.0, label: "2.00:1", name: "Univisium"),
        .init(value: 2.20, label: "2.20:1", name: "70 mm"),
        .init(value: 2.35, label: "2.35:1", name: "Scope"),
        .init(value: 2.39, label: "2.39:1", name: "Scope"),
        .init(value: 2.55, label: "2.55:1", name: "CinemaScope"),
        .init(value: 2.76, label: "2.76:1", name: "Ultra Panavision 70"),
    ]

    /// Farthest a frame may be from a standard ratio and still take its name.
    static let ratioTolerance = 0.015

    /// The frame's ratio as a label ("2.39:1") and, when it is close to a
    /// standard one, its name ("Scope"). nil for an unknown size.
    static func ratio(width: Int, height: Int) -> (label: String, name: String?)? {
        guard width > 0, height > 0 else { return nil }
        let value = Double(width) / Double(height)
        if let nearest = standardRatios.min(by: { abs($0.value - value) < abs($1.value - value) }),
           abs(nearest.value - value) <= nearest.value * ratioTolerance {
            return (nearest.label, nearest.name)
        }
        return (String(format: "%.2f:1", value), nil)
    }

    // MARK: - Palette

    /// Up to `count` main colours of `rgb` (packed R, G, B bytes), the most
    /// common first, as 0xRRGGBB. k-means from seeds spread evenly by
    /// brightness, so the same frame always gives the same palette.
    static func palette(rgb: [UInt8], count: Int = 5, iterations: Int = 12) -> [UInt32] {
        let total = rgb.count / 3
        guard total > 0, count > 0 else { return [] }
        var points = [SIMD3<Float>](repeating: .zero, count: total)
        for index in 0..<total {
            points[index] = SIMD3(Float(rgb[index * 3]), Float(rgb[index * 3 + 1]), Float(rgb[index * 3 + 2]))
        }
        func brightness(_ point: SIMD3<Float>) -> Float { 0.299 * point.x + 0.587 * point.y + 0.114 * point.z }
        let sorted = points.sorted { brightness($0) < brightness($1) }
        var centres: [SIMD3<Float>] = []
        for seed in 0..<count {
            let point = sorted[min(total - 1, (seed * 2 + 1) * total / (count * 2))]
            if !centres.contains(point) { centres.append(point) }
        }
        var assignment = [Int](repeating: 0, count: total)
        for _ in 0..<max(1, iterations) {
            var sums = [SIMD3<Float>](repeating: .zero, count: centres.count)
            var counts = [Int](repeating: 0, count: centres.count)
            for (index, point) in points.enumerated() {
                var best = 0
                var bestDistance = Float.greatestFiniteMagnitude
                for (centre, value) in centres.enumerated() {
                    let delta = point - value
                    let distance = (delta * delta).sum()
                    if distance < bestDistance {
                        best = centre
                        bestDistance = distance
                    }
                }
                assignment[index] = best
                sums[best] += point
                counts[best] += 1
            }
            var moved = false
            for centre in centres.indices where counts[centre] > 0 {
                let mean = sums[centre] / Float(counts[centre])
                if mean != centres[centre] {
                    centres[centre] = mean
                    moved = true
                }
            }
            if !moved { break }
        }
        var sizes = [Int](repeating: 0, count: centres.count)
        for centre in assignment { sizes[centre] += 1 }
        var seen = Set<UInt32>()
        return centres.indices
            .filter { sizes[$0] > 0 }
            .sorted { sizes[$0] != sizes[$1] ? sizes[$0] > sizes[$1] : $0 < $1 }
            .map { packed(centres[$0]) }
            .filter { seen.insert($0).inserted }
    }

    private static func packed(_ colour: SIMD3<Float>) -> UInt32 {
        func byte(_ value: Float) -> UInt32 { UInt32(min(255, max(0, value.rounded()))) }
        return byte(colour.x) << 16 | byte(colour.y) << 8 | byte(colour.z)
    }

    /// "#1A2B3C".
    static func hex(_ colour: UInt32) -> String {
        String(format: "#%06X", colour & 0xFFFFFF)
    }

    // MARK: - Core Graphics

    /// The frame with its bars trimmed, as PNG data; nil when there is
    /// nothing to trim or it can't be read.
    static func trimmedPNG(_ data: Data) -> Data? {
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, options),
              let image = CGImageSourceCreateImageAtIndex(source, 0, options),
              let luma = luma(of: image),
              let crop = letterboxCrop(luma: luma, width: image.width, height: image.height),
              let cropped = image.cropping(to: CGRect(x: crop.x, y: crop.y, width: crop.width, height: crop.height))
        else { return nil }
        return png(cropped)
    }

    /// One luma byte per pixel, row by row from the top.
    static func luma(of image: CGImage) -> [UInt8]? {
        let (width, height) = (image.width, image.height)
        guard width > 0, height > 0, width <= BoundedImageDecoder.maxSourcePixels / height else { return nil }
        var buffer = [UInt8](repeating: 0, count: width * height)
        let drawn = buffer.withUnsafeMutableBytes { raw -> Bool in
            guard let context = CGContext(data: raw.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
                                          bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            context.interpolationQuality = .none
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return drawn ? buffer : nil
    }

    /// The main colours of an image, read from a copy at most
    /// `sampleDimension` pixels on its longest side. See-through parts (a
    /// title logo's ground) don't count.
    static func palette(of image: CGImage, count: Int = 5, sampleDimension: Int = 64) -> [UInt32] {
        let longest = max(image.width, image.height)
        guard longest > 0 else { return [] }
        let scale = min(1, Double(sampleDimension) / Double(longest))
        let width = max(1, Int((Double(image.width) * scale).rounded()))
        let height = max(1, Int((Double(image.height) * scale).rounded()))
        var buffer = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = buffer.withUnsafeMutableBytes { raw -> Bool in
            guard let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let context = CGContext(data: raw.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: width * 4, space: space,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.interpolationQuality = .medium
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return [] }
        var rgb = [UInt8]()
        rgb.reserveCapacity(width * height * 3)
        for pixel in 0..<(width * height) {
            let alpha = Int(buffer[pixel * 4 + 3])
            guard alpha >= 128 else { continue }
            for channel in 0..<3 {
                rgb.append(UInt8(min(255, Int(buffer[pixel * 4 + channel]) * 255 / alpha)))
            }
        }
        return palette(rgb: rgb, count: count)
    }

    static func png(_ image: CGImage) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data as CFMutableData, UTType.png.identifier as CFString, 1, nil)
        else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return data as Data
    }
}

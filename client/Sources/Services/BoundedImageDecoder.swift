import AppKit
import ImageIO
import UniformTypeIdentifiers

/// Decodes artwork without letting its pixel dimensions decide memory use.
enum BoundedImageDecoder {
    /// Above this the file is rejected before any pixel buffer is allocated.
    static let maxSourcePixels = 64_000_000
    /// Longest side of the decoded rendition; larger sources are downsampled.
    static let maxRenditionDimension = 2560

    struct Rendition {
        let image: NSImage
        let pixelWidth: Int
        let pixelHeight: Int
    }

    /// Pixel count of the encoded image, read from its header without
    /// decoding; nil when it is not an image or exceeds the source limit.
    static func sourcePixels(of data: Data) -> Int? {
        dimensions(of: data).map { $0.width * $0.height }
    }

    /// An image's size in pixels as it is shown, read from its header; nil
    /// when it isn't an image within the source limit.
    static func pixelSize(of data: Data) -> CGSize? {
        // EXIF orientations 5 to 8 turn the picture a quarter: width and
        // height swap once it is shown upright.
        dimensions(of: data).map { (5...8).contains($0.orientation) ? CGSize(width: $0.height, height: $0.width) : CGSize(width: $0.width, height: $0.height) }
    }

    private static func dimensions(of data: Data) -> (source: CGImageSource, width: Int, height: Int, orientation: Int)? {
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, options),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, options) as? [CFString: Any],
              let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
              width > 0, height > 0, width <= maxSourcePixels / height else { return nil }
        return (source, width, height, (properties[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1)
    }

    /// - Parameter maxDimension: longest side wanted; never above
    ///   `maxRenditionDimension`, never upscaled.
    static func decode(_ data: Data, maxDimension: Int = maxRenditionDimension) -> Rendition? {
        guard let (source, width, height, _) = dimensions(of: data) else { return nil }
        let rendition = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: min(max(width, height), maxRenditionDimension, max(1, maxDimension)),
        ] as CFDictionary
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, rendition) else { return nil }
        return Rendition(image: NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height)),
                         pixelWidth: image.width, pixelHeight: image.height)
    }

    /// A small file for a decoded rendition: JPEG at quality 0.8, or PNG when
    /// the image has transparency. nil when it cannot be encoded.
    static func encode(_ image: NSImage) -> Data? {
        guard let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        let opaque = [CGImageAlphaInfo.none, .noneSkipFirst, .noneSkipLast].contains(cgImage.alphaInfo)
        let data = NSMutableData()
        let type = (opaque ? UTType.jpeg : UTType.png).identifier as CFString
        guard let destination = CGImageDestinationCreateWithData(data as CFMutableData, type, 1, nil) else { return nil }
        let properties: [CFString: Any] = opaque ? [kCGImageDestinationLossyCompressionQuality: 0.8] : [:]
        CGImageDestinationAddImage(destination, cgImage, properties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return data as Data
    }
}

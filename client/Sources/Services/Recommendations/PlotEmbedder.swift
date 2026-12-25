import Foundation
import NaturalLanguage

/// Turns a plot into a vector whose direction is its meaning, so "a heist in
/// a dream" sits near other mind-benders that share no word with it. Uses the
/// English sentence model that is part of macOS: nothing is downloaded and no
/// text leaves the Mac. The model is loaded for a batch and let go after it.
enum PlotEmbedder {
    /// Sentences of a plot that count; the first ones say what it is about.
    static let sentenceLimit = 4
    /// A component of 1/8 fills a signed byte; larger ones are rare and cut.
    static let scale = 127.0 * 8

    /// One vector per plot; an empty one for a plot that isn't English or
    /// can't be read. nil when this Mac has no sentence model.
    static func vectors(for plots: [String]) -> [Data]? {
        guard let model = NLEmbedding.sentenceEmbedding(for: .english) else { return nil }
        return plots.map { plot in autoreleasepool { vector(for: plot, model: model) } }
    }

    private static func vector(for plot: String, model: NLEmbedding) -> Data {
        guard NLLanguageRecognizer.dominantLanguage(for: plot) == .english else { return Data() }
        let tokenizer = NLTokenizer(unit: .sentence)
        tokenizer.string = plot
        var sum = [Double](repeating: 0, count: model.dimension)
        var count = 0
        tokenizer.enumerateTokens(in: plot.startIndex..<plot.endIndex) { range, _ in
            if let part = model.vector(for: String(plot[range])), part.count == sum.count {
                for index in part.indices { sum[index] += part[index] }
                count += 1
            }
            return count < sentenceLimit
        }
        return count > 0 ? quantized(sum) : Data()
    }

    /// A unit vector in signed bytes.
    static func quantized(_ vector: [Double]) -> Data {
        let length = vector.reduce(0) { $0 + $1 * $1 }.squareRoot()
        guard length > 0, length.isFinite else { return Data() }
        return Data(vector.map { UInt8(bitPattern: Int8(max(-127, min(127, ($0 / length * scale).rounded())))) })
    }
}

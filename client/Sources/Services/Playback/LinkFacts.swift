import Foundation
import Synchronization

/// Which sound a link says it has. Extensions have no field for it: one link
/// for each language carries it only in its name.
enum AudioVersion: Hashable, Sendable {
    /// The name says nothing about it.
    case unknown
    case original
    /// A language code, with a region where the name gives one ("fr", "pt-BR").
    case language(String)
    /// One file with several languages, as far as the name lists them.
    case several([String])
    /// Dubbed, but the name doesn't say into what.
    case dubbed
}

/// What a link's name says about it, apart from its address: quality, sound,
/// words drawn into the picture, and the source without all of that.
///
/// Names are free text, so a word counts only where it can't mean something
/// else, and `unknown` is a real answer: such a link is treated as if nobody
/// had read its name.
struct LinkFacts: Hashable, Sendable {
    /// The picture's height; 0 when unknown.
    var quality: Int
    var audio: AudioVersion
    /// The language of subtitles that are part of the picture.
    var burnedSubtitles: String?
    /// The name without what it says about the sound.
    var label: String
    /// The source without language, quality, format and codec: "Server MP4
    /// (French Audio)" and "Server DASH Original Audio" are both "Server".
    var family: String

    /// One sound and its burned-in words: what a row of the audio menu stands for.
    struct Version: Hashable, Sendable {
        var audio: AudioVersion
        var burnedSubtitles: String?
    }

    var version: Version { Version(audio: audio, burnedSubtitles: burnedSubtitles) }
    var familyKey: String { family.lowercased() }

    /// - Parameter title: the title's own name. Its words say nothing about
    ///   the link: a film can have a language or a people in its name.
    init(_ link: StreamLinkDto, title: String = "") {
        let text = Text(name: link.name, source: link.source, quality: link.quality, title: title)
        if let known = Self.known.withLock({ $0[text] }) {
            self = known
            return
        }
        self.init(reading: link, title: title)
        let facts = self
        Self.known.withLock {
            if $0.count >= 2000 { $0.removeAll(keepingCapacity: true) }
            $0[text] = facts
        }
    }

    private struct Text: Hashable { let name, source: String, quality: Int, title: String }
    /// The links are ranked again with each one that arrives, and a name says
    /// the same every time.
    private static let known = Mutex<[Text: LinkFacts]>([:])

    private init(reading link: StreamLinkDto, title: String) {
        let source = link.source.isEmpty ? link.name : link.source
        let titleWords = Set(LinkWords.split(title).map(\.text))
        var name = LinkWords(link.name.isEmpty ? source : link.name, title: titleWords)
        let from = name.text == source ? name : LinkWords(source, title: titleWords)
        if name.audio == .unknown { (name.audio, name.burnedSubtitles) = (from.audio, from.burnedSubtitles) }
        quality = StreamFit.isKnownQuality(link.quality) ? link.quality : name.quality
        audio = name.audio
        burnedSubtitles = name.burnedSubtitles
        label = name.without(\.isAboutSound) ?? link.name
        family = from.without { $0.isAboutSound || $0.isTechnical } ?? source
    }

    /// The same for a source's name alone, as it is remembered and set.
    init(sourceName: String) {
        self.init(StreamLinkDto(url: "", name: sourceName, source: sourceName, quality: 0, type: ""))
    }
}

/// A name cut into words, and which of them speak about the sound.
private struct LinkWords {
    struct Word {
        let text: String
        let range: Range<String.Index>
        /// The bracket it stands in; 0 for none.
        let bracket: Int
        let isUppercase: Bool
        var isAboutSound = false
        var isTechnical = false
    }

    let text: String
    private(set) var words: [Word]
    var audio = AudioVersion.unknown
    var burnedSubtitles: String?
    private(set) var quality = 0

    static func split(_ text: String) -> [Word] {
        var words: [Word] = [], bracket = 0, brackets = 0
        var start: String.Index?
        func close(at end: String.Index) {
            guard let from = start else { return }
            start = nil
            let raw = text[from..<end]
            words.append(Word(text: raw.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil).lowercased(),
                              range: from..<end, bracket: bracket, isUppercase: raw == raw.uppercased()))
        }
        for index in text.indices {
            let character = text[index]
            if character.isLetter || character.isNumber {
                if start == nil { start = index }
                continue
            }
            close(at: index)
            if "([{".contains(character) { brackets += 1; bracket = brackets }
            if ")]}".contains(character) { bracket = 0 }
        }
        close(at: text.endIndex)
        return words
    }

    /// No name needs more; an extension could send one without end.
    private static let mostWords = 100

    init(_ text: String, title: Set<String>) {
        self.text = text
        words = Array(Self.split(text).prefix(Self.mostWords))
        for index in words.indices {
            if let height = Self.height(words[index].text) {
                quality = max(quality, height)
                words[index].isTechnical = true
            } else if Self.technical.contains(words[index].text) {
                words[index].isTechnical = true
            }
        }
        readSound(title)
    }

    // MARK: Sound

    private mutating func readSound(_ title: Set<String>) {
        func word(_ index: Int) -> String { words.indices.contains(index) ? words[index].text : "" }
        /// "French Audio", "Audio: French", "French Dub".
        func isMarked(_ index: Int, length: Int = 1) -> Bool {
            let next = word(index + length)
            return Self.audioWords.contains(next) || Self.dubWords.contains(next) || Self.audioWords.contains(word(index - 1))
                || Self.subWords.contains(next) && Self.audioWords.contains(word(index + length + 1))
        }

        var found: [String] = [], drawn: String?
        var isOriginal = false, isSeveral = false, isDubbed = false, isSubbed = false
        var index = 0
        while index < words.count {
            let text = words[index].text
            defer { index += 1 }
            let marked = isMarked(index)
            guard marked || !title.contains(text) else { continue }
            if Self.dubWords.contains(text) { isDubbed = true; words[index].isAboutSound = true; continue }
            if Self.subtitleWords.contains(text), !Self.audioWords.contains(word(index + 1)) {
                if text == "subbed" || text == "sub" {
                    isSubbed = true
                    words[index].isAboutSound = true
                }
                // "Subs: English, French", "Sub Español": the subtitles' languages.
                var after = index + 1
                while after < words.count, words[after].bracket == words[index].bracket,
                      let (_, length) = language(at: after, isMarked: false, title: title), !isMarked(after, length: length) {
                    after += length
                }
                index = after - 1
                continue
            }
            if Self.audioWords.contains(text) { words[index].isAboutSound = true; continue }
            if (text == "dual" || text == "multi" || text == "multiaudio"), !word(index + 1).hasPrefix("sub") {
                isSeveral = true
                words[index].isAboutSound = true
                continue
            }
            if text == "original" {
                let isAlone = words[index].bracket > 0 && words.count { $0.bracket == words[index].bracket } == 1
                if marked || isAlone || index == words.count - 1 { isOriginal = true; words[index].isAboutSound = true }
                continue
            }
            if let code = Self.burnedMarks[text] {
                (isOriginal, drawn) = (true, code)
                words[index].isAboutSound = true
                continue
            }
            guard let (code, length) = language(at: index, isMarked: marked, title: title) else { continue }
            let last = index + length - 1, next = word(last + 1)
            if Self.subtitleWords.contains(next) {
                // "Russian sub Audio": the original voices, Russian words in the
                // picture. "English Subtitles" says nothing about the sound.
                guard next == "sub" && Self.audioWords.contains(word(last + 2)) || next.hasPrefix("hardsub") else {
                    if next == "sub" || next == "subbed" { isSubbed = true }
                    index = last + 1
                    continue
                }
                (isOriginal, drawn) = (true, code)
                words[last + 1].isAboutSound = true
            } else if !found.contains(code) {
                found.append(code)
            }
            for position in index...last { words[position].isAboutSound = true }
            index = last
        }
        // "Brazilian Portuguese" is one language, said twice.
        found = found.filter { code in !found.contains { $0.hasPrefix(code + "-") } }
        burnedSubtitles = drawn
        audio = if drawn != nil { .original }
            else if isSeveral || found.count > 1 { .several(found) }
            else if let language = found.first { .language(language) }
            else if isOriginal { .original }
            else if isDubbed { .dubbed }
            // "Server (Sub)" beside "Server (Dub)": the original voices.
            else if isSubbed { .original }
            else { .unknown }
    }

    /// The language that starts at a word, and how many words name it.
    private func language(at index: Int, isMarked: Bool, title: Set<String>) -> (code: String, length: Int)? {
        let text = words[index].text
        let next = words.indices.contains(index + 1) ? words[index + 1].text : ""
        if let code = Self.languages[text] {
            if let region = Self.regions[code]?[next] {
                // "Spanish Latin America" takes a third word along.
                let third = words.indices.contains(index + 2) ? words[index + 2].text : ""
                return (region, next == "latin" && third == "america" ? 3 : 2)
            }
            return (code, 1)
        }
        // Short codes are words or names too ("it", "no", "mal").
        if text.count == 3, let code = Self.shortCodes[text], isMarked || isInListOfCodes(index, alone: true) { return (code, 1) }
        if text.count == 2, Self.twoLetterCodes.contains(text), isMarked || isInListOfCodes(index, alone: false) { return (text, 1) }
        if text == "vf", isMarked || words[index].isUppercase { return ("fr", 1) }
        // Behind "audio" or "dub" any language of the world counts.
        if isMarked, text.count > 3, let code = LanguageMatcher.codeOfName(text) { return (code, 1) }
        return nil
    }

    /// "[Hin-Eng]", "HI/EN": a bracket that holds only codes, or two of them
    /// side by side in capitals.
    private func isInListOfCodes(_ index: Int, alone: Bool) -> Bool {
        func isCode(_ word: Word) -> Bool {
            Self.shortCodes[word.text] != nil || Self.twoLetterCodes.contains(word.text) || Self.languages[word.text] != nil
        }
        let word = words[index]
        if word.bracket > 0 {
            let group = words.filter { $0.bracket == word.bracket }
            return group.allSatisfy(isCode) && (alone || group.count > 1)
        }
        return word.isUppercase && [index - 1, index + 1].contains {
            words.indices.contains($0) && words[$0].isUppercase && words[$0].bracket == 0 && isCode(words[$0])
        }
    }

    // MARK: What is left of a name

    /// The text without the words that `isLeftOut` names, and without the
    /// brackets and separators they leave behind. Nil when nothing remains.
    func without(_ isLeftOut: (Word) -> Bool) -> String? {
        let gap: Character = "\u{0}"
        func isFiller(_ character: Character) -> Bool { character == gap || " -–—|·,:/+&".contains(character) }
        var rest: [Character] = [], from = text.startIndex
        for word in words where isLeftOut(word) {
            rest += text[from..<word.range.lowerBound]
            rest.append(gap)
            from = word.range.upperBound
        }
        guard from > text.startIndex else { return words.isEmpty ? nil : text }
        rest += text[from...]
        // A bracket with nothing but gaps in it is a gap itself.
        var index = 0, opened: [Int] = []
        while index < rest.count {
            if "([{".contains(rest[index]) {
                opened.append(index)
            } else if ")]}".contains(rest[index]), let start = opened.popLast() {
                let inside = rest[(start + 1)..<index]
                if inside.contains(gap), inside.allSatisfy(isFiller) {
                    rest.replaceSubrange(start...index, with: [gap])
                    index = start
                }
            }
            index += 1
        }
        // Around a gap, the separators go with it.
        let kept = rest.split { $0 == gap }.map { String($0).trimmingCharacters(in: CharacterSet(charactersIn: " -–—|·,:/+&.")) }
            .filter { $0.contains { $0.isLetter || $0.isNumber } }
        guard !kept.isEmpty else { return nil }
        var joined = kept.joined(separator: " ")
        for bracket in "([{" { joined = joined.replacingOccurrences(of: "\(bracket) ", with: String(bracket)) }
        for bracket in ")]}" { joined = joined.replacingOccurrences(of: " \(bracket)", with: String(bracket)) }
        return joined
    }

    // MARK: Words

    private static func height(_ word: String) -> Int? {
        if word == "4k" || word == "uhd" { return 2160 }
        guard word.hasSuffix("p") || word.hasSuffix("i"), let height = Int(word.dropLast()), (144...4320).contains(height) else { return nil }
        return height
    }

    private static let audioWords: Set = ["audio", "audios"]
    private static let dubWords: Set = ["dub", "dubbed", "dubs"]
    private static let subWords: Set = ["sub"]
    private static let subtitleWords: Set = ["sub", "subs", "subbed", "subtitle", "subtitles", "subtitled", "hardsub", "hardsubs", "hardsubbed", "softsub", "softsubs"]
    private static let technical: Set = [
        "mp4", "mkv", "webm", "hls", "m3u8", "dash", "mpd", "hevc", "x265", "h265", "x264", "h264", "avc", "av1", "vp9",
        "10bit", "8bit", "hdr", "hdr10", "sdr",
    ]
    /// Original voices with these words in the picture.
    private static let burnedMarks = ["vostfr": "fr", "vost": "fr", "vose": "es"]

    /// Names that mean a language wherever they stand outside a title.
    private static let languages: [String: String] = [
        "english": "en", "french": "fr", "francais": "fr", "truefrench": "fr", "vff": "fr", "vfq": "fr-CA",
        "spanish": "es", "espanol": "es", "castellano": "es-ES", "castilian": "es-ES", "latino": "es-419", "esla": "es-419",
        "portuguese": "pt", "portugues": "pt", "ptbr": "pt-BR", "brazilian": "pt-BR", "dublado": "pt-BR",
        "german": "de", "deutsch": "de", "italian": "it", "italiano": "it", "russian": "ru", "ukrainian": "uk", "polish": "pl",
        "arabic": "ar", "turkish": "tr", "persian": "fa", "farsi": "fa", "hebrew": "he", "dutch": "nl", "swedish": "sv",
        "danish": "da", "norwegian": "no", "finnish": "fi", "greek": "el", "czech": "cs", "hungarian": "hu", "romanian": "ro",
        "hindi": "hi", "tamil": "ta", "telugu": "te", "malayalam": "ml", "kannada": "kn", "bengali": "bn", "bangla": "bn",
        "marathi": "mr", "punjabi": "pa", "gujarati": "gu", "urdu": "ur",
        "japanese": "ja", "korean": "ko", "chinese": "zh", "mandarin": "zh", "cantonese": "yue", "thai": "th",
        "vietnamese": "vi", "indonesian": "id", "malay": "ms", "filipino": "fil", "tagalog": "fil",
    ]
    private static let regions: [String: [String: String]] = [
        "pt": ["brazil": "pt-BR", "brasil": "pt-BR", "br": "pt-BR", "brazilian": "pt-BR", "portugal": "pt-PT"],
        "es": ["latin": "es-419", "latino": "es-419", "latam": "es-419", "la": "es-419", "spain": "es-ES", "mexico": "es-419"],
        "fr": ["canada": "fr-CA", "canadian": "fr-CA"],
    ]
    private static let shortCodes: [String: String] = [
        "eng": "en", "fre": "fr", "fra": "fr", "spa": "es", "esp": "es", "por": "pt", "ger": "de", "deu": "de", "ita": "it",
        "rus": "ru", "ukr": "uk", "pol": "pl", "ara": "ar", "tur": "tr", "hin": "hi", "tam": "ta", "tel": "te", "mal": "ml",
        "kan": "kn", "ben": "bn", "mar": "mr", "pan": "pa", "guj": "gu", "urd": "ur", "jpn": "ja", "jap": "ja", "kor": "ko",
        "chi": "zh", "zho": "zh", "tha": "th", "vie": "vi", "ind": "id",
    ]
    private static let twoLetterCodes: Set = [
        "en", "fr", "es", "pt", "de", "it", "ru", "uk", "pl", "ar", "tr", "hi", "ta", "te", "ml", "kn", "bn", "ja", "ko", "zh",
        "th", "vi", "id", "nl", "sv",
    ]
}

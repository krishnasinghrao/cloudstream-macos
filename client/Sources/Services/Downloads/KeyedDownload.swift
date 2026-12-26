import Foundation

/// The keys of downloaded streams that their source sends encrypted
/// (ADR-0031): one owner-only folder per download, `<root>/<download id>/`,
/// whose file `key` holds the content key as hex. ffmpeg reads the key from
/// here, so that it never stands in an argument, and the player opens the
/// saved video with it.
///
/// Not in the downloads store, which is copied before migrations, and not in
/// the Keychain, which asks again after every update of an unsigned build.
/// `.noindex` keeps Spotlight out.
struct DownloadKeys: Sendable {
    let root: URL

    static let standard = DownloadKeys(root: defaultRoot)

    /// Application Support/CloudStream/DownloadKeys.noindex, or under the
    /// isolated test root.
    static var defaultRoot: URL {
        let name = "DownloadKeys.noindex"
        if let isolated = AppEnvironment.directory(name) { return isolated }
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return support.appendingPathComponent("CloudStream", isDirectory: true).appendingPathComponent(name, isDirectory: true)
    }

    func folder(_ id: UUID) -> URL { root.appendingPathComponent(id.uuidString, isDirectory: true) }
    func keyFile(_ id: UUID) -> URL { folder(id).appendingPathComponent("key") }

    func hasKey(_ id: UUID) -> Bool { FileManager.default.fileExists(atPath: keyFile(id).path) }

    /// The key of a saved video, for the player.
    func key(_ id: UUID) -> ClearKeyDto? {
        guard let text = try? String(contentsOf: keyFile(id), encoding: .utf8), MediaResourcePolicy.isHexKey(text) else { return nil }
        // The whole file has this one key, whatever ID the source gave it.
        return ClearKeyDto(kid: nil, key: text)
    }

    /// Writes a value that only this user may read.
    fileprivate func write(_ value: String, to file: URL, of id: UUID) throws {
        let fm = FileManager.default
        for folder in [root, folder(id)] {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        try? fm.removeItem(at: file)
        guard fm.createFile(atPath: file.path, contents: Data(value.utf8), attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
    }

    func remove(_ id: UUID) {
        try? FileManager.default.removeItem(at: folder(id))
    }

    var isEmpty: Bool { ((try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []).isEmpty }

    /// Removes the keys of downloads that no longer exist.
    func removeAll(except kept: Set<UUID>) {
        let folders = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        for folder in folders where UUID(uuidString: folder.lastPathComponent).map({ !kept.contains($0) }) ?? false {
            try? FileManager.default.removeItem(at: folder)
        }
    }
}

/// One ffmpeg run that reads an encrypted stream with the key its source gave
/// and writes it encrypted again with the same key: nothing unscrambled ever
/// reaches the disk. The arguments name files that hold the key.
struct KeyedDownload: Sendable {
    /// What ffmpeg opens an input as; each takes the key under another name.
    enum Input: String, Sendable, CaseIterable {
        case file, dash, hls

        init(url: String, type: String?) {
            let path = (URL(string: url)?.path ?? url).lowercased()
            if DownloadPolicy.isHLS(url: url, type: type) { self = .hls }
            else if type?.uppercased() == "DASH" || path.hasSuffix(".mpd") { self = .dash }
            else { self = .file }
        }

        func option(for key: ClearKeyDto) -> (name: String, value: String) {
            let (name, value) = key.kid.map { ("decryption_keys", "\($0)=\(key.key)") } ?? ("decryption_key", key.key)
            switch self {
            case .file: return (name, value)
            case .dash: return ("cenc_" + name, value)
            // The HLS demuxer hands these to the one that reads each piece.
            case .hls: return ("seg_format_options", "\(name)=\(value)")
            }
        }
    }

    let id: UUID
    let key: ClearKeyDto
    /// The video, then each separate audio track.
    let inputs: [Input]
    let keys: DownloadKeys
    /// The key ID written into the file; a random one when the source gave none.
    let kid: String

    init(id: UUID, key: ClearKeyDto, inputs: [Input], keys: DownloadKeys = .standard) {
        self.id = id
        self.key = key
        self.inputs = inputs
        self.keys = keys
        kid = key.kid ?? UUID().uuidString.replacing("-", with: "").lowercased()
    }

    private func inputFile(_ input: Input) -> URL { keys.folder(id).appendingPathComponent("input-" + input.rawValue) }

    /// Writes the files that the arguments name.
    func prepare() throws {
        guard MediaResourcePolicy.isHexKey(key.key), key.kid.map(MediaResourcePolicy.isHexKey) ?? true else {
            throw MediaResourcePolicy.Rejection.invalidDecryptionKey
        }
        keys.remove(id)
        try keys.write(key.key, to: keys.keyFile(id), of: id)
        for input in Set(inputs) { try keys.write(input.option(for: key).value, to: inputFile(input), of: id) }
    }

    /// The run is over: only the key of a finished video stays.
    func finish(keepsKey: Bool) {
        guard keepsKey else { return keys.remove(id) }
        for input in Input.allCases { try? FileManager.default.removeItem(at: inputFile(input)) }
    }

    /// `-/name file`: ffmpeg takes the option's value from the file
    /// (scripts/media-patches/ffmpeg-option-values-from-files.patch).
    func inputArguments(_ index: Int) -> [String] {
        let input = inputs[index]
        return ["-/" + input.option(for: key).name, inputFile(input).path]
    }

    var outputArguments: [String] {
        ["-encryption_scheme", "cenc-aes-ctr", "-/encryption_key", keys.keyFile(id).path, "-encryption_kid", kid]
    }

    /// Decodes one picture and two seconds of every sound track of the finished
    /// file with its key. With a wrong key ffmpeg stops at the first error.
    /// [keyPictureOnly]: some good videos can't be entered in the middle without
    /// a complaint about pictures that came before, except at a key picture;
    /// others only the usual way.
    func checkArguments(file: URL, at seconds: Double, keyPictureOnly: Bool = false) -> [String] {
        ["-hide_banner", "-nostdin", "-loglevel", "error", "-xerror", "-err_detect", "explode"]
            + (keyPictureOnly ? ["-skip_frame", "nokey", "-noaccurate_seek"] : [])
            + ["-/decryption_key", keys.keyFile(id).path, "-ss", String(format: "%.3f", seconds), "-t", "2", "-i", file.path,
         "-map", "0:v:0", "-map", "0:a?", "-frames:v", "1", "-c:v", "mjpeg", "-c:a", "pcm_s16le", "-f", "null", "-"]
    }

    /// Where to look. One good place is enough: a damaged spot in the
    /// source's own video says nothing about the key.
    static func checkPositions(duration: Double?) -> [Double] {
        guard let duration, duration.isFinite, duration > 4 else { return [0] }
        return [0, duration / 4, duration / 2, duration * 3 / 4]
    }

    /// What to open the video as after a failed run, when its address named
    /// another kind: ffmpeg refuses a key option that the demuxer it chose
    /// lacks, and doesn't say which one that was. nil for any other failure.
    func nextGuess(stderrTail: String) -> DirectFileJob.Manifest? {
        guard let video = inputs.first else { return nil }
        // An HLS playlist that neither its address nor its type gives away.
        if video != .hls, stderrTail.contains("Not detecting m3u8/hls") { return .hls }
        guard stderrTail.contains("Option \(video.option(for: key).name) not found") else { return nil }
        switch video {
        case .file: return .dash
        case .dash: return .hls
        case .hls: return nil
        }
    }
}

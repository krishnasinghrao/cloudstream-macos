import AppKit
import CoreSpotlight
import CryptoKit
import Foundation
import Synchronization

/// Throwaway measuring code (claude/speed-probe, never merged).
@MainActor
enum SpeedProbe {
    nonisolated static let mode = ProcessInfo.processInfo.environment["CS_PROBE"] ?? ""
    static let titles = Int(ProcessInfo.processInfo.environment["CS_PROBE_TITLES"] ?? "") ?? 500
    /// The fixture extension's provider, so that saved titles have a source.
    static let provider = SHA256.hash(data: Data("15:developer:localfixture".utf8)).hexString + ":FixtureProvider"
    static let label = ProcessInfo.processInfo.environment["CS_PROBE_LABEL"] ?? "x"
    nonisolated static let samples = ProcessInfo.processInfo.environment["CS_PROBE_SAMPLE"]
    nonisolated static let beat = Atomic<UInt64>(0)
    nonisolated static let sampled = Atomic<Bool>(false)
    nonisolated static let phaseName = Mutex<String>("none")

    static func say(_ text: String) {
        print("PROBE \(label) n=\(titles) \(text)")
        fflush(stdout)
    }

    // MARK: Clocks

    nonisolated static func now() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1e6 }
    static func mainCPU() -> Double { Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)) / 1e6 }
    nonisolated static func processCPU() -> Double { Double(clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID)) / 1e6 }

    struct Usage {
        var cpu = 0.0, footprint = 0.0, wakeups = 0.0, written = 0.0, peak = 0.0
    }

    nonisolated static func usage(_ pid: Int32) -> Usage {
        var info = rusage_info_v4()
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) }
        }
        guard result == 0 else { return Usage() }
        var base = mach_timebase_info_data_t()
        mach_timebase_info(&base)
        let ticks = Double(info.ri_user_time + info.ri_system_time)
        return Usage(cpu: ticks * Double(base.numer) / Double(base.denom) / 1e6,
                     footprint: Double(info.ri_phys_footprint) / 1_048_576,
                     wakeups: Double(info.ri_pkg_idle_wkups + info.ri_interrupt_wkups),
                     written: Double(info.ri_diskio_byteswritten) / 1024,
                     peak: Double(info.ri_lifetime_max_phys_footprint) / 1_048_576)
    }

    nonisolated static func processes() -> [(name: String, pid: Int32)] {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/ps")
        process.arguments = ["-axo", "pid=,args="]
        let pipe = Pipe()
        process.standardOutput = pipe
        guard (try? process.run()) != nil else { return [] }
        let text = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        var found: [(name: String, pid: Int32)] = [("app", getpid())]
        for line in text.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard let pid = Int32(trimmed.prefix { $0.isNumber }), trimmed.contains("bin/java") else { continue }
            found.append((trimmed.hasSuffix("--worker") ? "worker" : "engine", pid))
        }
        return found
    }

    static func memory(_ when: String) async {
        let all = await Task.detached { processes() }.value
        let parts = all.map { entry -> String in
            let use = usage(entry.pid)
            return "\(entry.name)=\(Int(use.footprint))MB(peak \(Int(use.peak)))"
        }
        say("MEMORY \(when): " + parts.joined(separator: " ") + " images=\(ImageCache.shared.memory.totalCost / 1_048_576)MB")
    }

    // MARK: Phases

    /// Runs `action`, then waits until the main thread has been free for
    /// `quiet` ms, and says how long it was busy.
    static func measure(_ name: String, limit: Double = 20_000, quiet: Double = 500, _ action: () -> Void) async {
        phaseName.withLock { $0 = name }
        sampled.store(false, ordering: .relaxed)
        let cpu = mainCPU(), all = processCPU(), start = now()
        beat.store(DispatchTime.now().uptimeNanoseconds, ordering: .relaxed)
        action()
        var previous = start, busyUntil = start, longest = 0.0, hitches = 0, spent = mainCPU()
        while previous - start < limit {
            try? await Task.sleep(for: .milliseconds(4))
            let time = now()
            beat.store(DispatchTime.now().uptimeNanoseconds, ordering: .relaxed)
            let gap = time - previous - 4
            // A late timer is not a busy main thread: count what it worked.
            let worked = mainCPU() - spent
            spent += worked
            if gap > 25, worked > 6 { busyUntil = time; hitches += 1 }
            if worked > 6 { longest = max(longest, gap) }
            previous = time
            if time - busyUntil > quiet { break }
        }
        beat.store(0, ordering: .relaxed)
        say("PHASE \(name): settled=\(Int(busyUntil - start))ms longest=\(Int(longest))ms pauses=\(hitches) mainCPU=\(Int(mainCPU() - cpu))ms appCPU=\(Int(processCPU() - all))ms")
    }

    static func timed(_ name: String, times: Int = 3, _ work: () throws -> Int) {
        var out: [String] = []
        var count = 0
        for _ in 0..<times {
            let start = now()
            count = (try? work()) ?? -1
            out.append(String(format: "%.1f", now() - start))
        }
        say("CALL \(name) (\(count)): " + out.joined(separator: " ") + " ms")
    }

    static func scrollView() -> NSScrollView? {
        var best: NSScrollView?
        var area: CGFloat = 0
        func visit(_ view: NSView) {
            if let scroll = view as? NSScrollView, let document = scroll.documentView, document.frame.height > scroll.frame.height,
               scroll.frame.width > 400, scroll.frame.width * scroll.frame.height > area {
                best = scroll
                area = scroll.frame.width * scroll.frame.height
            }
            view.subviews.forEach(visit)
        }
        for window in NSApp.windows where window.isVisible { if let content = window.contentView { visit(content) } }
        return best
    }

    /// 60 steps a second of `step` points.
    static func scroll(_ name: String, step: CGFloat, frames: Int) async {
        guard let scroll = scrollView() else { say("SCROLL \(name): no scroll view"); return }
        phaseName.withLock { $0 = name }
        sampled.store(false, ordering: .relaxed)
        if let samples { takeSample("scroll_" + name, samples) }
        let cpu = mainCPU(), all = processCPU()
        var times: [Double] = []
        for _ in 0..<frames {
            beat.store(DispatchTime.now().uptimeNanoseconds, ordering: .relaxed)
            let start = now()
            let y = scroll.contentView.bounds.origin.y + step
            scroll.contentView.scroll(to: NSPoint(x: 0, y: y))
            scroll.reflectScrolledClipView(scroll.contentView)
            await withCheckedContinuation { done in DispatchQueue.main.async { DispatchQueue.main.async { done.resume() } } }
            let spent = now() - start
            times.append(spent)
            if spent < 16 { try? await Task.sleep(for: .milliseconds(16 - spent)) }
        }
        beat.store(0, ordering: .relaxed)
        let sorted = times.sorted()
        say(String(format: "SCROLL %@: frames=%d median=%.1fms p95=%.1fms worst=%.0fms over33ms=%d mainCPU/frame=%.1fms appCPU/frame=%.1fms y=%.0f of %.0f", name, frames,
                   sorted[frames / 2], sorted[frames * 95 / 100], sorted[frames - 1], times.filter { $0 > 33 }.count,
                   (mainCPU() - cpu) / Double(frames), (processCPU() - all) / Double(frames),
                   scroll.contentView.bounds.origin.y, scroll.documentView?.frame.height ?? 0))
    }

    static func jump(_ name: String, to fraction: CGFloat) async {
        await measure(name) {
            guard let scroll = scrollView(), let document = scroll.documentView else { return }
            scroll.contentView.scroll(to: NSPoint(x: 0, y: max(0, (document.frame.height - scroll.frame.height) * fraction)))
            scroll.reflectScrolledClipView(scroll.contentView)
        }
    }

    static func rest(_ seconds: Double) async { try? await Task.sleep(for: .seconds(seconds)) }

    static func idle(_ name: String, seconds: Double) async {
        let all = await Task.detached { processes() }.value
        let before = all.map { usage($0.pid) }
        await rest(seconds)
        let after = all.map { usage($0.pid) }
        for (index, entry) in all.enumerated() {
            say(String(format: "IDLE %@ %@: cpu=%.2f%% wakeups=%.1f/s written=%.0fKB in %.0fs", name, entry.name,
                       (after[index].cpu - before[index].cpu) / seconds / 10, (after[index].wakeups - before[index].wakeups) / seconds,
                       after[index].written - before[index].written, seconds))
        }
    }

    // MARK: Seeding

    static func seedIfAsked() -> Bool {
        guard mode == "seed" else { return false }
        let start = now()
        let store = LibraryStore.shared
        let stamp = Date(timeIntervalSince1970: 1_790_000_000)
        let words = ["Silent", "River", "Night", "Golden", "Last", "Paper", "Winter", "Glass", "Hidden", "Broken", "Summer", "Iron", "Little", "Lost", "City", "Garden"]
        let genres = ["Drama", "Comedy", "Action", "Thriller", "Romance", "Science Fiction", "Mystery", "Animation"]
        var items: [BackupDocument.Item] = [], episodes: [BackupDocument.Episode] = []
        for index in 0..<titles {
            let url = "https://large.example/title/\(index)"
            let id = LibraryIdentity.remote(providerID: provider, url: url)
            // Half in Completed, a fifth in Plan to Watch, the rest shared.
            let status = index % 10 < 5 ? WatchType.completed : index % 10 < 7 ? .planToWatch : index % 10 == 7 ? .watching : index % 10 == 8 ? .onHold : .dropped
            let series = index % 3 != 0
            let used = stamp.addingTimeInterval(-Double(index) * 60)
            items.append(.init(id: id, title: "\(words[index % 16]) \(words[(index / 16) % 16]) \(index)", posterURL: "https://img.large.example/\(index).jpg", bannerURL: nil,
                providerName: "FixtureProvider", providerURL: url, mediaType: series ? "TvSeries" : "Movie", watchTypeRaw: status.rawValue, isFavorite: index % 7 == 0,
                lastEpisodeData: series ? "e-\(index)-0" : nil, lastSeason: series ? 1 : nil, lastEpisode: series ? 1 : nil,
                progressSeconds: index % 40 == 7 ? 600 : status == .completed ? 1430 : 0, totalDurationSeconds: 1440, lastUpdated: used,
                createdAt: stamp.addingTimeInterval(-86_400 * 700 - Double(index) * 3600), knownEpisodeCount: 5, userNote: index % 50 == 0 ? "note" : nil, userRating: index % 6,
                providerID: provider, identityVersion: LibraryIdentity.version, identityResolution: "resolved",
                noteUpdatedAt: nil, ratingUpdatedAt: used, favoriteUpdatedAt: used, watchTypeUpdatedAt: used, progressUpdatedAt: used))
            for episode in 0..<(series ? 5 : 0) {
                episodes.append(.init(itemID: id, episodeData: "e-\(index)-\(episode)", season: 1, episode: episode + 1, positionSeconds: 300, durationSeconds: 1440,
                    watched: episode % 2 == 0, updatedAt: stamp.addingTimeInterval(-Double(index * 5 + episode) * 600), kind: "episode", audio: nil))
            }
        }
        do { try store.importSnapshot(.init(items: items, episodes: episodes, playback: []), mode: .replace) }
        catch { say("SEED failed \(error)"); exit(3) }
        func details(_ index: Int, episodes: Int) -> DetailsDto {
            let series = index % 3 != 0
            return DetailsDto(provider: "FixtureProvider", providerId: provider, url: "https://large.example/title/\(index)", name: items[index].title,
                type: series ? "TvSeries" : "Movie", posterUrl: "https://img.large.example/\(index).jpg", backgroundPosterUrl: "https://img.large.example/b\(index % 60).jpg", logoUrl: nil,
                plot: "A \(words[index % 16].lowercased()) story of a \(words[(index / 3) % 16].lowercased()) family in a \(words[(index / 7) % 16].lowercased()) town, where everything changes when a stranger arrives with a secret that nobody was meant to know.",
                year: 1980 + index % 45, durationMinutes: 45, score: 5000 + index % 5000, tags: [genres[index % 8], genres[(index / 8) % 8]],
                actors: (0..<8).map { ActorDto(name: "Person \((index * 7 + $0 * 13) % 900)", role: "Role", image: nil) }, contentRating: nil, comingSoon: false,
                episodes: (0..<episodes).map { EpisodeDto(data: "e-\(index)-\($0)", name: "Episode \($0 + 1)", season: $0 / 24 + 1, episode: $0 % 24 + 1, posterUrl: "https://img.large.example/\($0 % 60).jpg",
                    description: "Something happens in this episode that matters for the next one, and somebody finds out about it a little too late.", score: nil, date: 1_600_000_000 + $0 * 604_800, runTimeMinutes: 24, audio: nil) },
                movieData: series ? nil : "m-\(index)")
        }
        for index in 0..<titles {
            _ = try? store.absorbMetadata(details: details(index, episodes: 0), itemID: items[index].id, notify: false)
        }
        if let directory = DetailsPageStore.defaultDirectory() {
            let pages = DetailsPageStore(directory: directory)
            for index in [5, 1] {
                let page = details(index, episodes: index == 5 ? 480 : 24)
                pages.write(page, key: page.id)
            }
        }
        seedImages()
        let preferences = UserPreferences.shared
        preferences.onboardingComplete = true
        preferences.libraryViewOptions = [:]
        UserDefaults.standard.synchronize()
        say("SEED done in \(Int(now() - start))ms")
        return true
    }

    /// 60 different JPEG posters, linked under every title's cache name.
    static func seedImages() {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("CloudStreamMac/images", isDirectory: true)
        try? FileManager.default.removeItem(at: caches)
        try? FileManager.default.createDirectory(at: caches, withIntermediateDirectories: true)
        func name(_ url: String) -> URL {
            caches.appendingPathComponent(SHA256.hash(data: Data(url.utf8)).hexString + ".img")
        }
        var seed: UInt32 = 7
        func jpeg(_ width: Int, _ height: Int, _ hue: Int) -> Data? {
            guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8, samplesPerPixel: 3, hasAlpha: false,
                isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0), let pixels = bitmap.bitmapData else { return nil }
            for y in 0..<height {
                for x in 0..<width {
                    seed = seed &* 1_664_525 &+ 1_013_904_223
                    let noise = Int(seed >> 28)
                    let offset = y * bitmap.bytesPerRow + x * 3
                    pixels[offset] = UInt8(truncatingIfNeeded: (x / 4 + hue * 4 + noise) % 256)
                    pixels[offset + 1] = UInt8(truncatingIfNeeded: (y / 4 + hue * 9 + noise) % 256)
                    pixels[offset + 2] = UInt8(truncatingIfNeeded: ((x + y) / 8 + hue * 17 + noise) % 256)
                }
            }
            return bitmap.representation(using: .jpeg, properties: [.compressionFactor: 0.6])
        }
        for index in 0..<min(60, titles) {
            if let data = jpeg(500, 750, index) { try? data.write(to: name("https://img.large.example/\(index).jpg")) }
            if index < 12, let data = jpeg(1920, 1080, index) { try? data.write(to: name("https://img.large.example/b\(index).jpg")) }
        }
        for index in 60..<max(61, titles) {
            try? FileManager.default.linkItem(at: name("https://img.large.example/\(index % 60).jpg"), to: name("https://img.large.example/\(index).jpg"))
        }
        for index in 12..<60 {
            try? FileManager.default.linkItem(at: name("https://img.large.example/b\(index % 12).jpg"), to: name("https://img.large.example/b\(index).jpg"))
        }
    }

    // MARK: The run

    // MARK: How a launch looks from outside

    nonisolated static func processStart() -> Double {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        sysctl(&mib, 4, &info, &size, nil, 0)
        let start = info.kp_proc.p_starttime
        let wall = Date().timeIntervalSince1970 - (Double(start.tv_sec) + Double(start.tv_usec) / 1e6)
        return now() - wall * 1000
    }

    private typealias Capture = @convention(c) (CGRect, UInt32, UInt32, UInt32) -> Unmanaged<CGImage>?
    private nonisolated static let capture: Capture? = {
        guard let symbol = dlsym(dlopen(nil, RTLD_NOW), "CGWindowListCreateImage") else { return nil }
        return unsafeBitCast(symbol, to: Capture.self)
    }()

    /// The window as 64 x 40 grey values.
    nonisolated static func look(_ window: UInt32) -> [UInt8]? {
        guard let image = capture?(.null, 8, window, 1 | 16)?.takeRetainedValue() else { return nil }
        var pixels = [UInt8](repeating: 0, count: 64 * 40)
        let drawn = pixels.withUnsafeMutableBytes { bytes -> Bool in
            guard let context = CGContext(data: bytes.baseAddress, width: 64, height: 40, bitsPerComponent: 8, bytesPerRow: 64,
                                          space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            context.interpolationQuality = .medium
            context.draw(image, in: CGRect(x: 0, y: 0, width: 64, height: 40))
            return true
        }
        return drawn ? pixels : nil
    }

    static func launchRun() async {
        let app = AppState.shared
        let born = processStart()
        func at() -> Int { Int(now() - born) }
        say("TIME hook=\(at())")
        NSApp.activate()
        var window: NSWindow?
        while window == nil {
            window = NSApp.windows.first { $0.isVisible && $0.frame.width > 500 }
            if window == nil { try? await Task.sleep(for: .milliseconds(4)) }
        }
        guard let window else { return }
        let shown = at()
        let number = UInt32(window.windowNumber)
        let frames = Task.detached(priority: .userInitiated) { () -> [(Double, [UInt8])] in
            var frames: [(Double, [UInt8])] = []
            while now() - born < 16_000 {
                let start = now()
                if let look = look(number) { frames.append((start - born, look)) }
                let spent = now() - start
                try? await Task.sleep(for: .milliseconds(max(5, 80 - spent)))
            }
            return frames
        }
        while !app.isEngineBootstrapped, at() < 60_000 { try? await Task.sleep(for: .milliseconds(5)) }
        let usable = at()
        var details = -1, homepage = -1
        let client = DaemonClient.shared
        let start = now()
        let answered = (try? await client.home(provider: provider)) != nil
        details = Int(now() - start) * (answered ? 1 : -1)
        let again = now()
        _ = try? await client.home(provider: provider)
        homepage = Int(now() - again)
        say("TIME window=\(shown) engineUsable=\(usable) coldExtension=\(details) sameAgain=\(homepage)")
        let looks = await frames.value
        if let last = looks.last?.1 {
            func rest(_ look: [UInt8]) -> Double {
                Double(zip(look, last).reduce(0) { $0 + abs(Int($1.0) - Int($1.1)) }) / Double(last.count)
            }
            let differences = looks.map { ($0.0, rest($0.1)) }
            let most = max(differences.map(\.1).max() ?? 1, 0.01)
            // From the first frame on: when it last differed by more than a share of the whole change.
            func done(_ share: Double) -> Int { Int(differences.last { $0.1 > most * share }?.0 ?? 0) }
            var area = 0.0
            for (one, two) in zip(differences, differences.dropFirst()) { area += (two.0 - one.0) * one.1 / most }
            say("LOOK frames=\(looks.count) first=\(Int(differences[0].0)) 50%=\(done(0.5)) 90%=\(done(0.1)) 98%=\(done(0.02)) index=\(Int(differences[0].0 + area)) change=\(String(format: "%.1f", most))")
            say("CURVE " + differences.enumerated().filter { $0.offset % 5 == 0 && $0.element.0 < 9000 }.map { "\(Int($0.element.0 / 100)):\(Int($0.element.1 / most * 100))" }.joined(separator: " "))
        }
        func spent(_ when: String) async {
            let all = await Task.detached { processes() }.value
            say("SPENT \(when): " + all.map { entry in
                let use = usage(entry.pid)
                return "\(entry.name)=\(Int(use.cpu))ms/\(Int(use.footprint))MB"
            }.joined(separator: " ") + " main=\(Int(mainCPU()))ms")
        }
        await spent("16 s")
        await rest(24)
        await spent("40 s")
    }

    static func startIfAsked() {
        guard ["run", "quick", "memory", "launch", "install", "first"].contains(mode) else { return }
        if mode == "first" {
            Task {
                for _ in 0..<240 where !AppState.shared.isEngineBootstrapped { await rest(0.5) }
                await installFixtures()
                await rest(85)
                await idle("home in front", seconds: 60)
                await memory("after first use")
            }
            return
        }
        if mode == "launch" || mode == "install" {
            Task {
                if mode == "launch" { await launchRun() } else {
                    for _ in 0..<240 where !AppState.shared.isEngineBootstrapped { await rest(0.5) }
                    await installFixtures()
                    await rest(5)
                }
                fflush(stdout)
                NSApp.terminate(nil)
                await rest(10)
                _exit(0)
            }
            return
        }
        if let samples { startWatchdog(samples) }
        Task {
            let activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .latencyCritical], reason: "probe")
            await run()
            ProcessInfo.processInfo.endActivity(activity)
            fflush(stdout)
            _exit(0)
        }
    }

    /// Takes one `sample` of a phase whose main thread is stuck.
    nonisolated static func startWatchdog(_ directory: String) {
        let thread = Thread {
            while true {
                Thread.sleep(forTimeInterval: 0.03)
                let last = beat.load(ordering: .relaxed)
                guard last > 0, !sampled.load(ordering: .relaxed), DispatchTime.now().uptimeNanoseconds > last + 250_000_000 else { continue }
                sampled.store(true, ordering: .relaxed)
                let name = phaseName.withLock { $0 }.replacingOccurrences(of: " ", with: "_")
                takeSample(name, directory)
            }
        }
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    nonisolated static func takeSample(_ name: String, _ directory: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sample")
        process.arguments = [String(getpid()), "3", "2", "-mayDie", "-file", "\(directory)/\(name.replacingOccurrences(of: " ", with: "_")).txt"]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try? process.run()
    }

    static func run() async {
        let app = AppState.shared
        let store = LibraryStore.shared
        NSApp.activate()
        await measure("launch", quiet: 1500) {}
        await rest(4)
        for window in NSApp.windows where window.isVisible { window.setContentSize(NSSize(width: 1280, height: 800)); window.makeKeyAndOrderFront(nil) }
        await measure("home shown") {}
        await memory("home, just launched")
        for _ in 0..<240 where !app.isEngineBootstrapped { await rest(0.5) }
        say("ENGINE usable=\(app.isEngineBootstrapped)")
        await installFixtures()
        await rest(12)
        await measure("home settled") {}
        await memory("home, 12 s later")
        let session = app.windowSession

        // Plain costs of the reads every screen shares.
        timed("counts") { let counts = try store.counts(); return counts.completed }
        timed("items(completed)") { try store.items(withWatchType: .completed).count }
        timed("favorites") { try store.favorites.count }
        timed("continueWatching") { try store.continueWatching.count }
        timed("libraryTitlesByProvider") { try store.libraryTitlesByProvider().count }
        timed("titlesNeedingMetadata") { try store.titlesNeedingMetadata(includeTMDb: false).count }
        timed("titlesNeedingMetadata tmdb") { try store.titlesNeedingMetadata(includeTMDb: true).count }
        timed("allEntries") { try store.allEntries().count }
        timed("spotlight items") { SpotlightIndexer.searchableItems(for: try store.allEntries() + store.favorites + store.continueWatching).count }
        timed("history rows") { try HistoryView.rows().count }
        timed("unresolvedGroups") { try store.unresolvedGroups(providers: LibraryIdentityMigration.catalog(plugins: app.providers)).count }
        timed("identity pass", times: 2) { try store.migrateProviderIdentities(providers: LibraryIdentityMigration.catalog(plugins: app.providers)).unresolved.count }
        timed("isEmptyLibrary") { try store.isEmptyLibrary() ? 1 : 0 }

        await measure("open Completed 1") { session.navigateTo(.completed) }
        await measure("back Home") { session.navigateTo(.home) }
        await measure("open Completed 2") { session.navigateTo(.completed) }
        await scroll("grid slow", step: 25, frames: 240)
        await scroll("grid fast", step: 120, frames: 180)
        await memory("after grid fast")
        await measure("after grid scroll") {}
        await jump("grid jump middle", to: 0.5)
        await scroll("grid from middle", step: 60, frames: 120)
        await memory("after grid middle")
        await jump("grid jump end", to: 1)
        await memory("after jump end")
        await jump("grid jump top", to: 0)
        await memory("after grid")
        if let samples { await Task.detached { tools(samples, "grid") }.value }
        if mode == "memory" {
            await rest(8)
            await memory("after grid, 8 s later")
            await measure("mem back Home") { session.navigateTo(.home) }
            await rest(3)
            await memory("home after grid")
            await measure("mem list again") { session.navigateTo(.completed) }
            await rest(3)
            await memory("list again")
            return
        }

        for text in ["r", "ri", "riv", "rive", "river"] { await measure("filter \(text)", quiet: 250) { session.libraryFilter = text } }
        await measure("filter cleared") { session.libraryFilter = "" }
        var options = LibraryViewOptions()
        options.sort = .alphabetical
        await measure("sort by name") { app.preferences.libraryViewOptions["completed"] = options }
        if let item = (try? store.items(withWatchType: .completed))?.first {
            await measure("favourite in list") { store.toggleFavorite(item) }
            await measure("5-15 s after change", quiet: 9000) {}
        }
        options.displayMode = .gallery
        await measure("to gallery") { app.preferences.libraryViewOptions["completed"] = options }
        await rest(1)
        await scroll("gallery", step: 60, frames: 180)
        options.displayMode = .categorized
        await measure("to categorized") { app.preferences.libraryViewOptions["completed"] = options }
        await rest(1)
        await scroll("categorized", step: 60, frames: 180)
        options.displayMode = .grid
        await measure("to grid") { app.preferences.libraryViewOptions["completed"] = options }

        await measure("open History") { session.navigateTo(.history) }
        await scroll("history", step: 60, frames: 180)
        await measure("open small title page") { session.openLibraryItem(id: LibraryIdentity.remote(providerID: provider, url: "https://large.example/title/1"), provider: "FixtureProvider", providerID: provider, url: "https://large.example/title/1") }
        await measure("back to History") { session.detailPath.removeAll() }
        await measure("open 480-episode page") { session.openLibraryItem(id: LibraryIdentity.remote(providerID: provider, url: "https://large.example/title/5"), provider: "FixtureProvider", providerID: provider, url: "https://large.example/title/5") }
        await scroll("480-episode page", step: 60, frames: 180)
        if let item = try? store.item(id: LibraryIdentity.remote(providerID: provider, url: "https://large.example/title/5")) {
            await measure("favourite on title page") { store.toggleFavorite(item) }
        }
        await measure("open Home from page") { session.navigateTo(.home) }
        await scroll("home", step: 30, frames: 90)
        if let item = (try? store.items(withWatchType: .completed))?.first {
            await measure("favourite on Home") { store.toggleFavorite(item) }
            await measure("15 s after change on Home", quiet: 14_000) {}
        }
        await measure("open Search") { session.navigateTo(.search) }
        await measure("open Extensions") { session.navigateTo(.extensions) }
        await measure("open Downloads") { session.navigateTo(.downloaded) }
        await measure("open Gallery") { session.navigateTo(.gallery) }
        await measure("open Home again") { session.navigateTo(.home) }
        await memory("after everything")
        if samples == nil, mode == "run" {
            await rest(40)
            // Idle as the user has it: no activity assertion.
            await idle("home in front", seconds: 60)
            NSApp.hide(nil)
            await rest(5)
            await idle("hidden", seconds: 60)
        }
        await memory("hidden")
        NSApp.unhide(nil)
        await rest(1)
        if let samples { await Task.detached { tools(samples, "end") }.value }
    }

    nonisolated static func tools(_ directory: String, _ when: String) {
        for (tool, arguments) in [("vmmap", ["-summary", String(getpid())]), ("heap", ["-s", String(getpid())])] {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/" + tool)
            process.arguments = arguments
            let path = "\(directory)/\(tool)-\(when).out"
            FileManager.default.createFile(atPath: path, contents: nil)
            process.standardOutput = FileHandle(forWritingAtPath: path)
            process.standardError = FileHandle.nullDevice
            try? process.run()
            process.waitUntilExit()
        }
    }

    static func installFixtures() async {
        guard let folder = ProcessInfo.processInfo.environment["CS_PROBE_EXTENSIONS"] else { return }
        do {
            let client = DaemonClient.shared
            if try await client.plugins().isEmpty {
                _ = try await client.setDeveloperMode(true)
                for name in mode == "memory" ? [] : ["fixture", "configurable"] {
                    let start = now()
                    let plugin = try await client.installExtensionFile(path: "\(folder)/\(name).cs3")
                    _ = try await client.setPluginEnabled(plugin.id, enabled: true)
                    say("EXTENSION \(name) installed and enabled in \(Int(now() - start))ms")
                }
                await AppState.shared.extensions.refresh()
            }
            for plugin in try await client.plugins() {
                guard let provider = plugin.providerIds?.first ?? plugin.providers.first else { continue }
                let start = now()
                await client.warmWorker(provider: provider)
                say("PROVIDER \(provider == Self.provider) \(provider)")
                say("WARM \(plugin.name) state=\(plugin.state ?? "") answered after \(Int(now() - start))ms")
            }
        } catch { say("EXTENSION failed: \(error)") }
    }
}

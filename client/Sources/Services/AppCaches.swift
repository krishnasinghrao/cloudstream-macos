import Foundation

/// Everything Settings ▸ Clear Cache removes: regenerable data only. Video is
/// never cached on disk (mpv buffers in memory per session); downloads,
/// installed extensions and the library are user data and are not touched.
@MainActor
enum AppCaches {
    static func diskUsageBytes() async -> Int64 {
        let images = await ImageCache.shared.diskUsageBytes()
        let homePages = await DiscoverStore.shared.savedBytes()
        let infoPages = await AppState.shared.savedDetailsBytes()
        return images + homePages + infoPages + (AppEnvironment.isIsolated() ? 0 : Int64(URLCache.shared.currentDiskUsage))
    }

    static func clearAll() {
        ImageCache.shared.clearAll()
        // Saved Home pages (PERF-02); what Home shows now stays until it reloads.
        DiscoverStore.shared.clearSaved()
        // Saved info pages (PERF-03); open pages stay until they reload.
        AppState.shared.clearSavedDetails()
        // Responses cached by URLSession.shared (e.g. search suggestions).
        if !AppEnvironment.isIsolated() { URLCache.shared.removeAllCachedResponses() }
    }
}

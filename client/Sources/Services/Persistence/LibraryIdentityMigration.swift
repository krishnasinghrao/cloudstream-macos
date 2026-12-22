import Foundation

/// Immutable dry-run input/output. No display-name collision can silently
/// select an installation or merge durable rows.
enum LibraryIdentityMigration {
    struct Provider: Sendable, Hashable { let id: String; let name: String }
    struct Item: Sendable {
        let id: String
        let providerID: String?
        let providerName: String
        let url: String
        let isDownload: Bool
    }
    struct Change: Sendable, Equatable {
        let oldID: String
        let newID: String
        let providerID: String
    }
    /// An explicitly reassigned title whose new identity the library already
    /// holds. It folds into that title instead of failing the choice (#66).
    struct Merge: Sendable, Equatable {
        let oldID: String
        let intoID: String
        let providerID: String
    }
    struct Download: Sendable { let id: UUID; let path: String }
    struct LocalChange: Sendable, Equatable {
        let oldID: String
        let newID: String
        let downloadID: UUID
    }
    struct Report: Sendable {
        var localChanges: [LocalChange] = []
        var changes: [Change] = []
        var merges: [Merge] = []
        var unresolved: [String: String] = [:]
        var conflicts: [String] = []
        var recoverySnapshot: URL?
        var canApply: Bool { conflicts.isEmpty }
    }

    static func catalog(plugins: [PluginDto]) -> [Provider] {
        plugins.flatMap { plugin in
            guard let ids = plugin.providerIds, ids.count == plugin.providers.count else { return [Provider]() }
            return zip(ids, plugin.providers).map { Provider(id: $0.0, name: $0.1) }
        }
    }

    static func plan(items: [Item], providers: [Provider], assignments: [String: Provider] = [:], downloads: [Download] = []) -> Report {
        var report = Report()
        var resolved: [(item: Item, providerID: String, newID: String)] = []
        for item in items.sorted(by: { $0.id < $1.id }) where !item.isDownload {
            let providerID: String
            if let selected = assignments[item.id] { providerID = selected.id }
            else if let known = item.providerID, !known.isEmpty { providerID = known }
            else {
                let candidates = Set(providers.filter { $0.name == item.providerName && !$0.id.isEmpty }.map(\.id))
                guard candidates.count == 1, let candidate = candidates.first else {
                    report.unresolved[item.id] = candidates.isEmpty ? "Provider unavailable" : "Multiple providers have this name"
                    continue
                }
                providerID = candidate
            }
            resolved.append((item: item, providerID: providerID, newID: LibraryIdentity.remote(providerID: providerID, url: item.url)))
        }
        // An identity belongs first to the title that already holds it and
        // keeps it. During an explicit choice every other title keeps its own.
        var owners: [String: String] = [:]
        if !assignments.isEmpty {
            for item in items where assignments[item.id] == nil { owners[item.id] = item.id }
        }
        for target in resolved where target.newID == target.item.id { owners[target.newID] = target.item.id }
        for (item, providerID, newID) in resolved {
            if !assignments.isEmpty, assignments[item.id] == nil { continue }
            if let owner = owners[newID], owner != item.id {
                // The user chose this provider for the title, so the copy saved
                // twice becomes one title; automatic passes never merge.
                if assignments[item.id] != nil {
                    report.merges.append(.init(oldID: item.id, intoID: newID, providerID: providerID))
                    continue
                }
                report.conflicts.append("Two stored titles resolve to the same provider identity.")
            } else { owners[newID] = item.id }
            if newID != item.id || item.providerID != providerID {
                report.changes.append(.init(oldID: item.id, newID: newID, providerID: providerID))
            }
        }
        // A path is only legacy evidence, not durable identity. Never guess
        // when two shared records claim it. Explicit remote reassignment does
        // not also migrate unrelated local rows.
        if assignments.isEmpty {
            var localOwners: [UUID: String] = [:]
            for item in items.sorted(by: { $0.id < $1.id }) where item.isDownload {
                let candidates = Set(downloads.filter { $0.path == item.url }.map(\.id))
                let known = LibraryIdentity.downloadID(from: item.id)
                guard let downloadID = known ?? (candidates.count == 1 ? candidates.first : nil) else {
                    report.unresolved[item.id] = candidates.isEmpty ? "Download record unavailable" : "Multiple downloads have this path"
                    continue
                }
                if let owner = localOwners[downloadID], owner != item.id {
                    report.conflicts.append("Two local titles resolve to the same download identity.")
                } else { localOwners[downloadID] = item.id }
                let newID = LibraryIdentity.localDownload(downloadID)
                if newID != item.id { report.localChanges.append(.init(oldID: item.id, newID: newID, downloadID: downloadID)) }
            }
        }
        return report
    }
}

extension LibraryIdentityMigration {
    /// An installed provider that may serve titles saved from another
    /// (DATA-04). Only ever offered; the user picks.
    struct Candidate: Sendable, Equatable, Identifiable {
        enum Reason: Sendable, Equatable { case nameAndSite, name, site }
        let provider: Provider
        let reason: Reason
        var id: String { provider.id }
    }

    /// Providers with the saved provider's name (any case) or serving the
    /// saved address's site, the ones matching both first. `sites` maps a
    /// provider ID to its site's host.
    static func candidates(providerName: String, host: String?, catalog: [Provider],
                           sites: [String: String]) -> [Candidate] {
        func site(_ host: String?) -> String? {
            guard let host = host?.lowercased(), !host.isEmpty else { return nil }
            return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
        }
        let wanted = site(host)
        var seen = Set<String>()
        let found: [Candidate] = catalog.compactMap { provider in
            guard !provider.id.isEmpty, seen.insert(provider.id).inserted else { return nil }
            let sameName = provider.name.caseInsensitiveCompare(providerName) == .orderedSame
            let sameSite = wanted != nil && site(sites[provider.id]) == wanted
            switch (sameName, sameSite) {
            case (true, true): return Candidate(provider: provider, reason: .nameAndSite)
            case (true, false): return Candidate(provider: provider, reason: .name)
            case (false, true): return Candidate(provider: provider, reason: .site)
            case (false, false): return nil
            }
        }
        func rank(_ reason: Candidate.Reason) -> Int {
            switch reason {
            case .nameAndSite: return 0
            case .name: return 1
            case .site: return 2
            }
        }
        return found.sorted {
            rank($0.reason) != rank($1.reason) ? rank($0.reason) < rank($1.reason)
                : $0.provider.name != $1.provider.name ? $0.provider.name < $1.provider.name : $0.id < $1.id
        }
    }
}

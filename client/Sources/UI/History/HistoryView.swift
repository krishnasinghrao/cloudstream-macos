import SwiftUI

/// Watch history: every episode and movie
/// played, most recent first, grouped by day, with lifetime stats.
struct HistoryView: View {
    @Environment(WindowSession.self) private var windowSession
    @Environment(AppState.self) private var appState
    @State private var providerAssignment: ProviderAssignment?
    @State private var confirmClear = false
    @State private var history = History()

    /// The rows and day groups as last read, reused until the library
    /// changes: the clear dialog, the provider sheet and hovering re-render
    /// the body, and each read is up to 500 entries plus a fetch per title.
    @MainActor
    final class History {
        private var key: (version: UInt64, profile: UInt64)?
        private(set) var rows: [Row] = []
        private(set) var groups: [DayGroup] = []

        func update(version: UInt64, profile: UInt64, read: () throws -> [Row]) {
            if let key, key.version == version, key.profile == profile { return }
            // A failed read is reported and tried again on the next render, never kept.
            guard let fresh = LibraryStore.shared.readForDisplay(or: Optional<[Row]>.none, { try read() }) else {
                rows = []
                groups = []
                key = nil
                return
            }
            rows = fresh
            groups = HistoryView.groupedByDay(fresh)
            key = (version, profile)
        }
    }

    struct Row: Identifiable {
        let id: String
        let itemID: String
        let title: String
        let posterURL: String?
        let provider: String
        let providerID: String?
        let providerURL: String
        let label: String?
        let fraction: Double?
        let watched: Bool
        let updatedAt: Date
        var isDownload = false
        /// What Change Poster works on.
        var details: DetailsDto?
    }

    var body: some View {
        let _ = history.update(version: LibraryStore.shared.version, profile: LibraryStore.shared.profileGeneration) { try Self.rows() }
        let rows = history.rows

        ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 20) {
                HStack(alignment: .firstTextBaseline) {
                    Spacer()
                    Button("Clear History…", role: .destructive) { confirmClear = true }
                        .disabled(rows.isEmpty)
                }

                if rows.isEmpty {
                    ContentUnavailableView(
                        "Nothing watched yet",
                        systemImage: "clock.arrow.circlepath",
                        description: Text("Episodes and movies you play appear here."),
                    )
                    .frame(maxWidth: .infinity, minHeight: 260)
                } else {
                    LazyVStack(alignment: .leading, spacing: 18, pinnedViews: [.sectionHeaders]) {
                        ForEach(history.groups, id: \.day) { group in
                            Section {
                                ForEach(group.rows) { row in
                                    historyRow(row)
                                }
                            } header: {
                                Self.dayTitle(group.day)
                                    .font(.headline)
                                    .foregroundStyle(.secondary)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.vertical, 4)
                                    .background(Color.canvas)
                            }
                        }
                    }
                }
            }
            .padding(.horizontal, 28)
            .padding(.vertical, 16)
        }
        .sheet(item: $providerAssignment) { ProviderAssignmentSheet(assignment: $0) }
        .confirmationDialog("Clear all watch history?", isPresented: $confirmClear) {
            Button("Clear History", role: .destructive) { LibraryStore.shared.perform { try LibraryStore.shared.clearAllWatchHistory() } }
        } message: {
            Text("Resume positions and watched marks for every title are removed. Library lists and favorites are kept.")
        }
        .onLock { confirmClear = false }
    }

    private func historyRow(_ row: Row) -> some View {
        Button {
            windowSession.openLibraryItem(id: row.itemID, provider: row.provider, providerID: row.providerID, url: row.providerURL)
        } label: {
            HStack(spacing: 14) {
                PosterImage(url: row.posterURL, contentMode: .fit)
                    .frame(width: 44, height: 66)
                    .clipShape(.rect(cornerRadius: 5, style: .continuous))
                VStack(alignment: .leading, spacing: 3) {
                    Text(row.title)
                        .font(.body.weight(.semibold))
                        .lineLimit(1)
                    HStack(spacing: 6) {
                        if let label = row.label {
                            Text(label)
                            Text("·").foregroundStyle(.tertiary)
                        }
                        Text(row.provider)
                    }
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    if let fraction = row.fraction, !row.watched {
                        ProgressView(value: fraction)
                            .progressViewStyle(.linear)
                            .frame(maxWidth: 220)
                            .tint(.accentColor)
                    }
                }
                Spacer()
                if row.watched {
                    Label("Watched", systemImage: "checkmark.circle.fill")
                        .labelStyle(.iconOnly)
                        .foregroundStyle(Color.accentColor)
                }
                Text(row.updatedAt, format: .dateTime.hour().minute())
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            .padding(.vertical, 6)
        }
        .buttonStyle(HoverRowButtonStyle())
        .padding(.horizontal, -8)
        .contextMenu {
            Button("Open") { windowSession.openLibraryItem(id: row.itemID, provider: row.provider, providerID: row.providerID, url: row.providerURL) }
            if !row.isDownload, appState.isProviderMissing(row.providerID) {
                Button("Choose Provider…") {
                    providerAssignment = ProviderAssignment(id: row.itemID, title: row.title,
                        profileID: ProfileStore.shared.activeID, owner: LibraryStore.shared.identityOwnerToken)
                }
            }
            if let details = row.details { ChangePosterMenuItems(details: details) }
            Divider()
            Button("Remove from History", role: .destructive) { LibraryStore.shared.perform { try LibraryStore.shared.deleteHistoryEntry(id: row.id) } }
            Button("Clear History for “\(row.title)”", role: .destructive) { LibraryStore.shared.perform { try LibraryStore.shared.clearWatchHistory(itemID: row.itemID) } }
        }
    }

    // MARK: Data

    @MainActor
    static func rows(limit: Int = 500, in store: LibraryStore = .shared) throws -> [Row] {
        let entries = try store.watchHistory(limit: limit)
        let played = Set(entries.map(\.itemID))
        var titles = Dictionary(try store.titles().filter { played.contains($0.id) }.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        // An older entry can name its title by an ID the title had before.
        for id in played where titles[id] == nil { titles[id] = try store.item(id: id).map(SavedTitle.init) }
        return entries.compactMap { entry in
            guard let item = titles[entry.itemID] else { return nil }
            let label: String?
            switch (entry.season, entry.episode) {
            case _ where entry.isMovie: label = item.mediaType == "Download" ? "Download" : MediaTypeDisplay.name(for: item.mediaType)
            case let (season?, episode?): label = "S\(season) · E\(episode)"
            case let (nil, episode?): label = "Episode \(episode)"
            default: label = nil
            }
            return Row(
                id: entry.id,
                itemID: item.id,
                title: item.title,
                posterURL: store.displayPosterURL(for: item) ?? item.bannerURL,
                provider: item.providerName, providerID: item.providerID,
                providerURL: item.providerURL,
                label: label,
                fraction: entry.durationSeconds > 0 ? min(1, entry.positionSeconds / entry.durationSeconds) : nil,
                watched: entry.watched,
                updatedAt: entry.updatedAt,
                isDownload: item.mediaType == "Download",
                details: store.detailsPreview(for: item),
            )
        }
    }

    struct DayGroup { let day: Date; let rows: [Row] }

    /// "Today" and "Yesterday" read faster than a full date for recent days.
    static func dayTitle(_ day: Date, calendar: Calendar = .current) -> Text {
        if calendar.isDateInToday(day) { return Text("Today") }
        if calendar.isDateInYesterday(day) { return Text("Yesterday") }
        let sameYear = calendar.isDate(day, equalTo: Date(), toGranularity: .year)
        return sameYear
            ? Text(day, format: .dateTime.weekday(.wide).month().day())
            : Text(day, format: .dateTime.weekday(.wide).month().day().year())
    }

    static func groupedByDay(_ rows: [Row], calendar: Calendar = .current) -> [DayGroup] {
        var order: [Date] = []
        var buckets: [Date: [Row]] = [:]
        for row in rows {
            let day = calendar.startOfDay(for: row.updatedAt)
            if buckets[day] == nil { order.append(day) }
            buckets[day, default: []].append(row)
        }
        return order.map { DayGroup(day: $0, rows: buckets[$0] ?? []) }
    }
}

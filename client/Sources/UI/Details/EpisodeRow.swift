import AppKit
import SwiftUI

// MARK: - Episode Row

/// One episode: thumbnail tap (or the Play button) starts playback; Download
/// is its own button — no button nested inside a button.
struct EpisodeRow: View {
    let episode: EpisodeDto
    let provider: String
    /// The show, for Add to Page; nil hides it.
    var title: DetailsDto? = nil
    let indexLabel: String
    var progress: EpisodeProgressSnapshot? = nil
    /// The episode the primary Play button will start.
    var isUpNext = false
    var onPlay: () -> Void
    var onSetWatched: ((Bool) -> Void)? = nil
    var onMarkPreviousWatched: (() -> Void)? = nil
    var onPlayLocal: ((URL) -> Void)? = nil
    var onDownload: () -> Void
    var providerID: String? = nil
    /// Download from a source the user picks (right-click ▸ "Download … from…").
    var onDownloadFrom: ((DownloadPolicy.SourceChoice) -> Void)? = nil

    /// What a title's download button shows and its menu offers. A download
    /// under way comes before a file from an earlier one.
    enum DownloadControl: Equatable {
        case saved, busy, finishing, download

        static func of(state: DownloadService.ItemState?, hasFile: Bool) -> Self {
            switch state {
            case .queued, .resolving, .downloading, .paused: return .busy
            case .finalizing: return .finishing
            case nil, .completed, .failed, .cancelled: return hasFile ? .saved : .download
            }
        }
    }

    private var isWatched: Bool { progress?.watched == true }

    /// The thumbnail's play affordance and the row's hover fill track the
    /// pointer separately: the row highlights anywhere over it.
    @State private var hovering = false
    @State private var rowHovering = false
    @State private var showSourcePicker = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// Synopses cleaned once: the row re-renders as the pointer enters and
    /// leaves it, and cleaning runs several regular expressions.
    @MainActor private static let descriptions: NSCache<NSString, NSString> = {
        let cache = NSCache<NSString, NSString>()
        cache.countLimit = 2_000
        return cache
    }()

    @MainActor static func description(of episode: EpisodeDto) -> String {
        guard let raw = episode.description, !raw.isEmpty else { return "" }
        if let cached = descriptions.object(forKey: raw as NSString) { return cached as String }
        let clean = HTMLStringSanitizer.sanitize(raw)
        descriptions.setObject(clean as NSString, forKey: raw as NSString)
        return clean
    }

    private var queueItem: DownloadService.QueueItem? {
        DownloadService.shared.queueItem(forProvider: provider, episodeData: episode.data)
    }

    private var completedRecord: DownloadRecord? {
        DownloadService.shared.completedRecord(provider: provider, episodeData: episode.data)
    }

    var body: some View {
        HStack(spacing: 16) {
            Button(action: onPlay) {
                ZStack(alignment: .bottomLeading) {
                    PosterImage(url: episode.posterUrl, headers: title?.posterHeaders, contentMode: .fit)
                        .frame(width: 140, height: 80)
                        .clipShape(.rect(cornerRadius: 6, style: .continuous))

                    if let fraction = progress?.fraction, !isWatched {
                        // Android-style resume bar pinned to the thumbnail's bottom edge.
                        GeometryReader { proxy in
                            VStack {
                                Spacer()
                                ZStack(alignment: .leading) {
                                    Rectangle().fill(Color.black.opacity(0.55))
                                    Rectangle().fill(Color.accentColor)
                                        .frame(width: proxy.size.width * fraction)
                                }
                                .frame(height: 3)
                            }
                        }
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                    }

                    if isWatched {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.callout)
                            .symbolRenderingMode(.palette)
                            .foregroundStyle(.white, Color.accentColor)
                            .shadow(color: .black.opacity(0.5), radius: 2)
                            .padding(5)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                            .accessibilityLabel("Watched")
                    }

                    if episode.isDub {
                        Text("DUB")
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(.black)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(Color.yellow, in: .rect(cornerRadius: 3))
                            .padding(5)
                    }
                }
                .frame(width: 140, height: 80)
                .overlay {
                    if hovering {
                        ZStack {
                            Color.black.opacity(0.25)
                            Image(systemName: "play.fill")
                                .font(.title3)
                                .foregroundStyle(.white)
                                .shadow(color: .black.opacity(0.5), radius: 3)
                        }
                        .clipShape(.rect(cornerRadius: 6, style: .continuous))
                    }
                }
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(hovering ? Color.primary.opacity(0.3) : .clear, lineWidth: 1)
                )
            }
            .buttonStyle(PressFeedbackButtonStyle())
            .help("Play \(indexLabel)")
            .onHover { hovering in
                self.hovering = hovering
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text(episode.name ?? indexLabel)
                        .font(.body.weight(.semibold))
                        .foregroundStyle(isWatched ? .secondary : .primary)
                        .lineLimit(1)

                    if let remaining = progress?.remainingSeconds, progress?.isResumable == true {
                        Text(WatchProgressPolicy.remainingLabel(remaining))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(Color.accentColor)
                    } else if let runtime = episode.runTimeMinutes {
                        Text(MediaTypeDisplay.duration(minutes: runtime))
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                    }

                    if isUpNext {
                        Text("UP NEXT")
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(Color.accentColor)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .overlay(Capsule().strokeBorder(Color.accentColor.opacity(0.6), lineWidth: 1))
                    }
                }

                let cleanDesc = Self.description(of: episode)
                if !cleanDesc.isEmpty {
                    Text(cleanDesc)
                        .font(.callout)
                        .lineSpacing(2)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }

            Spacer()

            downloadControl
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(rowHovering ? Color.hoverFill : Color.cardSurface)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.cardBorder, lineWidth: 1)
        )
        .contentShape(.rect(cornerRadius: 10, style: .continuous))
        .onHover { rowHovering = $0 }
        .padding(.vertical, 1)
        .contextMenu { rowMenu }
    }

    @ViewBuilder
    private var rowMenu: some View {
        Button("Play \(indexLabel)", action: onPlay)
        if let onSetWatched {
            Divider()
            if isWatched {
                Button("Mark as Unwatched") { onSetWatched(false) }
            } else {
                Button("Mark as Watched") { onSetWatched(true) }
            }
        }
        if let onMarkPreviousWatched {
            Button("Mark All Previous as Watched", action: onMarkPreviousWatched)
        }
        if let title {
            AddToPageMenu(details: title, episode: episode)
        }
        Divider()
        if DownloadControl.of(state: queueItem?.state, hasFile: completedRecord != nil) == .download {
            Button("Download \(indexLabel)", action: onDownload)
            if onDownloadFrom != nil {
                Button("Download \(indexLabel) from…") { showSourcePicker = true }
            }
        }
        Button("Copy Episode Name") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(episode.name ?? indexLabel, forType: .string)
        }
    }

    @ViewBuilder
    private var downloadControl: some View {
        let item = queueItem, record = completedRecord
        Group {
            switch DownloadControl.of(state: item?.state, hasFile: record != nil) {
            case .saved:
                Button {
                    if let onPlayLocal, let record {
                        onPlayLocal(record.destinationURL)
                    } else {
                        onPlay()
                    }
                } label: {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.title3)
                        .foregroundStyle(Color.accentColor)
                        .frame(width: 28, height: 28)
                }
                .buttonStyle(.borderless)
                .help("Downloaded — click to play local file")
                .accessibilityLabel("Play downloaded \(indexLabel)")
            case .busy:
                if let item {
                    Button {
                        DownloadService.shared.cancel(item)
                    } label: {
                        ZStack {
                            // A paused transfer is not working: show where it
                            // stopped rather than an indeterminate spinner.
                            if item.state == .downloading || item.state == .paused {
                                ProgressView(value: item.progress)
                                    .progressViewStyle(.circular)
                                    .controlSize(.small)
                            } else {
                                ProgressView()
                                    .progressViewStyle(.circular)
                                    .controlSize(.small)
                            }
                            Image(systemName: "xmark")
                                .font(.system(size: 8, weight: .bold))
                                .foregroundStyle(Color.secondary)
                        }
                        .frame(width: 28, height: 28)
                    }
                    .buttonStyle(.borderless)
                    .help(item.state == .resolving ? "Resolving link… click to cancel"
                        : item.state == .queued ? "Queued… click to cancel"
                        : item.state == .paused ? "Paused at \(item.progressLabel) — click to cancel"
                        : "Downloading \(item.progressLabel)… click to cancel")
                    .accessibilityLabel("Cancel download of \(indexLabel)")
                }
            case .finishing:
                // The file is moved into place: nothing to cancel any more.
                ProgressView()
                    .progressViewStyle(.circular)
                    .controlSize(.small)
                    .frame(width: 28, height: 28)
                    .help("Finishing…")
                    .accessibilityLabel("Finishing the download of \(indexLabel)")
            case .download:
                Button {
                    withAnimation(reduceMotion ? nil : .spring(response: 0.35, dampingFraction: 0.75)) {
                        onDownload()
                    }
                } label: {
                    Image(systemName: "arrow.down.circle")
                        .font(.title3)
                        .frame(width: 28, height: 28)
                }
                .buttonStyle(.borderless)
                .help(onDownloadFrom == nil ? "Download \(indexLabel)" : "Download \(indexLabel) — right-click to choose a source")
                .accessibilityLabel("Download \(indexLabel)")
            }
        }
        .popover(isPresented: $showSourcePicker, arrowEdge: .leading) {
            if let onDownloadFrom {
                DownloadSourcePicker(
                    title: "Download \(indexLabel) from",
                    footnote: nil,
                    provider: provider,
                    providerID: providerID,
                    episodeData: episode.data,
                    onChoose: onDownloadFrom,
                )
            }
        }
        .animation(reduceMotion ? nil : .spring(response: 0.35, dampingFraction: 0.75), value: item?.state)
    }
}

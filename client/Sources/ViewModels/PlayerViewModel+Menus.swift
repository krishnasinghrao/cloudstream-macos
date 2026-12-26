import Foundation

/// The audio and quality menus: what they list (``LinkMenu``), and what a pick
/// in them does.
extension PlayerViewModel {
    var linkMenu: LinkMenu {
        guard let session else { return LinkMenu(links: [], selected: 0, playing: .init(), preferences: .none) }
        return LinkMenu(
            links: session.links, selected: session.selectedLinkIndex,
            playing: .init(tracks: audioTracks, activeTrack: activeAudioTrackId,
                           streamQualities: streamQualities.map { (bandwidth: $0.bandwidth, label: label(of: $0)) },
                           streamQuality: playingQuality, pickedStreamQuality: pickedQuality, isPicked: isSourcePicked),
            preferences: currentWishes, note: { self.learnedLabel(for: $0) })
    }

    var hasSourceMenu: Bool { (session?.links.count ?? 0) > 1 || streamQualities.count > 1 }

    /// A track of the open file, or another link that has this sound.
    func selectSound(_ sound: LinkMenu.Sound) {
        guard let session else { return }
        switch sound {
        case .track(let id):
            selectAudioTrack(id)
        case .version(let version):
            guard let playing = activeLink, linkFacts(playing).version != version,
                  let index = LinkMenu.link(for: version, in: session.links, selected: session.selectedLinkIndex,
                                            failed: failedLinkURLs, title: session.details.name) else { return }
            selectMirror(index)
        }
    }

    func selectQuality(_ quality: LinkMenu.Quality) {
        guard let session else { return }
        switch quality {
        case .automatic:
            selectAutomatically()
        case .stream(let bandwidth):
            selectQuality(bandwidth)
        case .link(let height):
            guard let index = LinkMenu.link(ofQuality: height, in: session.links, selected: session.selectedLinkIndex,
                                            failed: failedLinkURLs, title: session.details.name) else { return }
            // The one that plays already: only the choice is new.
            if index == session.selectedLinkIndex || activeLink.map({ linkFacts($0).quality }) == height {
                keepPlayingSource()
            } else {
                selectMirror(index)
            }
        }
    }
}

import SwiftUI

/// What the user hears: the tracks of the file that plays, and the sounds
/// that only other links have. Each once.
struct PlayerSoundPicker: View {
    let player: PlayerViewModel

    var body: some View {
        let menu = player.linkMenu
        if menu.sounds.isEmpty {
            Section("Audio") {
                Text("Default Audio Track")
            }
        }
        if !menu.sounds.isEmpty {
            Picker("Audio", selection: Binding(
                get: { menu.sound },
                set: { if let sound = $0 { player.selectSound(sound) } },
            )) {
                ForEach(menu.sounds) { row in
                    Text(row.title).tag(LinkMenu.Sound?.some(row.id))
                }
            }
            .pickerStyle(.inline)
        }
    }
}

/// The qualities and sources of the sound that plays.
struct PlayerSourcePicker: View {
    let player: PlayerViewModel

    var body: some View {
        let menu = player.linkMenu
        if menu.qualities.isEmpty {
            sources(menu).pickerStyle(.inline)
        } else {
            Picker("Quality", selection: Binding(
                get: { menu.quality },
                set: { if let quality = $0 { player.selectQuality(quality) } },
            )) {
                ForEach(menu.qualities) { row in
                    Text(row.title).tag(LinkMenu.Quality?.some(row.id))
                }
            }
            .pickerStyle(.inline)
            if menu.sources.count > 1 {
                Divider()
                sources(menu).pickerStyle(.menu)
            }
        }
        if player.hasLearnedSources {
            Divider()
            Button("Reset Learned Sources for This Title") { player.resetLearnedSources() }
        }
    }

    private func sources(_ menu: LinkMenu) -> some View {
        Picker("Source", selection: Binding(
            get: { menu.source },
            set: { player.selectMirror($0) },
        )) {
            ForEach(menu.sources) { row in
                Text(row.title).tag(row.id)
            }
        }
    }
}

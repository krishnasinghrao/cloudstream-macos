import SwiftUI

/// SwiftUI binding to the player's picture (``PlayerStageView``).
///
/// The single load path: the engine loads a
/// stream exactly once per `StreamLoadRequest.id` — at creation, or when the
/// view model issues a new request (episode change, mirror failover). Engine
/// state flows back into the view model through read-only handlers; there is
/// no binding that writes it back to mpv.
struct MpvPlayerView: NSViewRepresentable {
    let player: PlayerViewModel
    let request: StreamLoadRequest

    func makeNSView(context: Context) -> PlayerStageView { PlayerStageView(player: player, request: request) }

    func updateNSView(_ stage: PlayerStageView, context: Context) { stage.update(to: request) }

    static func dismantleNSView(_ stage: PlayerStageView, coordinator: ()) { stage.end() }
}

# UI QA Checklist (macOS)

Manual regression pass. Run before each release cut and after any player/settings change.

## Keyboard & menus

- [ ] Type "star wars" (with spaces) into Search — no playback toggle fires, spaces appear.
- [ ] Arrow keys move the text cursor in every field.
- [ ] ⌘1/2/3/4/5/6 jump to Home/Watching/Plan/Favorites/Completed/Downloaded; ⇧⌘E opens Extensions.
- [ ] ⌘, opens the standard Settings window; tabs switch.
- [ ] During playback: Space pauses, ←/→ seek 10 s, ↑/↓ volume, F fullscreen, M mute, Esc exits fullscreen then closes.
- [ ] During playback: ⌘W closes only the player; ⌘Q quits the whole app; ⌘Tab switches apps.
- [ ] Playback menu items are disabled (not hidden) with no session.
- [ ] ⇧⌘N / ⇧⌘M work for next-episode/mute; File ▸ New Window (⌘N) and Window ▸ Minimize (⌘M) still work.

## Player window

- [ ] Play opens a separate window; main window stays alive behind it with its state.
- [ ] No overlap between the Done/title controls and the traffic lights (windowed and fullscreen).
- [ ] Window title shows "Title — S1, E2" for series.
- [ ] Green button / F / double-click fullscreen; controls adapt.
- [ ] Resume: start an episode mid-way, close, reopen — playback resumes (no silent restart at 0:00).
- [ ] Multi-subtitle episode: all subtitle tracks appear in the captions menu.
- [ ] Find Subtitles… in the captions menu, windowed and in full screen: finds subtitles for a film and an episode, the picked one shows at once, and playing the episode again brings it back. On a downloaded video the file lands beside it.
- [ ] Settings ▸ Subtitles: signing in to OpenSubtitles.com shows the downloads left today; signing out clears it.
- [ ] Subtitle color Yellow/Cyan/Green render visibly and correctly.
- [ ] No PiP button in the HUD.
- [ ] Subtitle Appearance stays open while a video plays and the pointer rests in it for some seconds.
- [ ] Continuous Playback OFF (Settings ▸ Playback): episode end closes the player. ON: next episode auto-starts.
- [ ] Up Next: let the stream buffer during the countdown (throttle the network): the countdown waits, and the next episode starts only after this one's video has run out.
- [ ] 4K source on a 4K or 5K display: Show Stream Info reports the source size and fine detail and subtitle edges are sharp, not a stretched 1080p picture.
- [ ] Live channel: opens at the live position (no resume), shows **Live**, has no remaining time; Now Playing in Control Centre shows Live.
- [ ] Live seeking: ←/→ and the scrubber move only inside the drawn (downloaded) part; pausing or seeking shows **Replay** and **Go Live**, which returns to the broadcast.
- [ ] Live reconnect: cut the network for a few seconds, then for a minute. The first reconnects by itself; the second ends in an error with **Try Again**. Pausing during a reconnect stops it; play resumes it.
- [ ] Live history: the channel is in History with no percentage and not in Continue Watching.
- [ ] Error card: one plain line, which names the reason when a search for sources found none (a site that answers with an error or can't be reached), **Try Again** and **Close**. Try Again plays a source that has not failed yet, else the same one again; Close closes the player.
- [ ] Quiet player: while a video loads or re-buffers only the spinner shows; a failed source, fresh links or a reconnect put no note on screen; a source that sends nothing any more is left without a question, a slow one stays.
- [ ] Quality of This Source: picking one opens the stream again at the same place, with the same sound and subtitles; Automatic goes back.

## Library & Home

- [ ] Add a title to any of the five watch states; each appears under its sidebar collection (incl. On Hold and Dropped — nothing vanishes).
- [ ] Home updates within ~a beat of any library mutation without scroll jumps.
- [ ] "0m left" never appears; unknown-duration items show position only; <1 min shows "<1m".
- [ ] "Mark as Watched" on a card moves a film to Completed; of a series it ticks the episode in progress and leaves the list alone. Either way the card goes, and Play on a series goes on with the next episode.
- [ ] Library "Date Added" differs from "Recent Activity" for old entries; "Release Date" orders titles of one year by day, then name, and keeps titles with no date or year last in both directions; Pages offer the same sort.
- [ ] Library sort, direction and type/provider filters survive leaving the page and relaunching, separately per collection.
- [ ] Dragging a library card rearranges smoothly, switches the sort to "Custom Order", and the order survives relaunch; releasing outside the window leaves no hidden card. "Move to Beginning/End" in the card menu does the same without the mouse.
- [ ] With an order made by hand, sort by Name and drag a card: "Custom order replaced" shows with Undo, and Undo brings back the old order and the Name sort.
- [ ] Favorites ▸ Select ▸ Remove…, and Remove from Favorites in the card menu: the titles leave Favorites and stay in Watching, Plan to Watch and so on.
- [ ] Type a private note on a title page and, with the cursor still in it, quit with ⌘Q (or switch profile, or lock): the note is there afterwards.
- [ ] Press ⌘R on a title page and go back at once: no error banner.
- [ ] Close every window, then use the menu bar's Open CloudStream, Search… and Show Downloads, a Go command and File ▸ New Library Page…: each opens a window that shows what was asked. The same with the window in the Dock.
- [ ] Home's hero: Play starts the title (or resumes it at the place the button names), a click anywhere else on the hero opens its page (More ▸ More Info too, and VoiceOver on the title), the dots and arrows turn it, it stops turning while pointed at and after one round, and its text reads well in light and dark appearance.
- [ ] Home's hero runs edge to edge behind the toolbar. In dark appearance it fades into the page, in light it ends in a clean edge, and the same goes for a title's page; its text, badges and buttons read well in both. The whole backdrop shows in a normal window; in a very wide one it keeps its shape on the right. Scrolling the rows under the toolbar brings its background and title back, and in full screen the hero starts below it.
- [ ] Window tabs (⌘N windows merged, or View ▸ Show Tab Bar): every tab names its screen (Home, the title, the page), also the ones behind; on Home and a title's page the artwork starts below the bar. Closing the last extra tab or hiding the bar brings the artwork back behind the toolbar. The same in full screen.
- [ ] Titles whose provider lists no logo show TMDB's in the hero and on their page (text first, then the logo fades in; at once the next time). On a network that blocks TMDB the name stays as text and nothing waits.
- [ ] A suggestion's reason is true. Not Interested removes it at once; Undo brings it back; Settings ▸ Library ▸ Home ▸ Reset allows all of them again.
- [ ] Rating or marking a title on Home does not reshuffle the hero or the rows; a watched title leaves them.
- [ ] Settings ▸ Library ▸ Suggest titles from my library off: no hero, no suggestion rows, and More Like This is the provider's list alone.
- [ ] More Like This on a title whose provider lists nothing shows the user's own similar titles, or no row at all.
- [ ] Open the app several times, also right after deleting its window settings: the sidebar never changes its width or cuts its names, and the hero appears once, with its picture.
- [ ] On macOS 27 every sidebar row keeps its icon, also in Mission Control: blue, white on a blue selection, grey when another app is in front.
- [ ] The Home library shelf remembers its collection across relaunch and shows it in that collection's sort, custom order included.
- [ ] A source picked in the player's Quality & Sources menu is tried first the next time that title plays; automatic failover does not change it.
- [ ] Sort menu is a single picker (no nested blue "Sort By ›" submenu).

## Search

- [ ] Toolbar search field (not an in-content fake); ⌘F focuses it on the Search screen.
- [ ] Suggestions navigate with ↑/↓ and Return; Esc dismisses.
- [ ] Results with non-ASCII titles (é, 中, emoji) render correctly.
- [ ] Failed providers show a "Some providers failed: …" note.

## Artwork in cards and details

- [ ] Search a source with landscape thumbnails: the cards are wider and the complete thumbnail, including text at both edges, remains visible.
- [ ] Mix portrait, landscape, square, and missing artwork in Home, Library, pages, and recommendations; cards keep their proportions, badges, selection borders, and progress bars.
- [ ] A provider's horizontal homepage hint affects placeholders; actual image dimensions override it when artwork loads.
- [ ] Open details with only a landscape (16:9) thumbnail: it fills the full-height 580 pt banner like a backdrop, whether the provider sent it as the poster, the backdrop, or both. A portrait or square poster is shown as before: a 2:3 poster on the right over a blurred copy of itself (440 pt banner); no artwork gives the compact banner.
- [ ] Titles with a backdrop, or with a portrait/square poster, look exactly as before the artwork-aware cards. While a logo loads the title text stays hidden (up to 1.5 s) instead of flashing and swapping.
- [ ] Right-click a title page's backdrop: Save Backdrop to Gallery comes first, then Save Poster to Gallery and Change Poster…. Right-click its logo: Save Title Logo to Gallery. With no logo the title text gives the backdrop's menu; with no backdrop only the poster is offered; the buttons keep their own menus. Each saves the picture clicked, and the logo is whole and readable in the Gallery in light and dark.
- [ ] A failed backdrop uses working primary artwork. Failed image requests retain the reserved canvas; no supplied image URLs produce a compact header. Reload retries failed artwork.
- [ ] At wide and narrow widths, the banner image reaches the trailing edge and fades smoothly into the page below; the upper half stays clear. Provider attribution stays with the metadata.
- [ ] Narrow details wrap actions and metadata into readable rows; keyboard navigation retains the logical action order.
- [ ] Resize details between a narrow window and full screen; artwork and controls remain usable. Check light/dark appearance, Reduce Motion, and Reduce Transparency.
- [ ] Navigate quickly between titles while images load; an old image never appears on the new title. Cached artwork appears immediately when returning.

## Library artwork layouts

- [ ] Switch between Grid, By Artwork, and Gallery in a Library collection and a custom page. Each collection/page remembers its own choice after relaunch.
- [ ] By Artwork separates landscape, portrait, square, and unclassified images. Unknown artwork is classified from measured dimensions as visible cards load; cached dimensions work offline after relaunch.
- [ ] Outside the gallery (Grid, By Artwork, search, Home shelves, Continue Watching, More Like This) every card is exactly 2:3, 16:9 or 1:1: portrait artwork gets 2:3, landscape 16:9 and square 1:1, with the artwork filling the box. Cards in a row or grid share one size.
- [ ] Gallery lays titles out in justified rows: every card in a row shares one height, full rows reach both edges with consistent gaps, and the last row is not stretched. A 16:9 card is as tall as the posters beside it and keeps its shape. Image completion resizes its own row without moving cards into other rows; resizing the window regroups rows in sort order.
- [ ] Sorting, search, filters, selection, context menus, and navigation work in all modes. Custom-order dragging in By Artwork stays within the same artwork section.
- [ ] A large collection stays lazy; switching display mode does not refetch or sort the underlying library, or download the entire collection's artwork.
- [ ] Settings ▸ Library ▸ Poster size: dragging the slider resizes the cards at once on Home (Continue Watching, Discover, the library row), in Grid, By Artwork and Gallery, on pages (titles and episodes), in Search and in More Like This, with no placeholders flashing. Cards in a row stay equally tall, at 60% and at 160%, with Show posters only on and off. Reset returns to 100%; the size survives a relaunch.
- [ ] Continue Watching ▸ right-click ▸ More Info opens that title's page and starts nothing; Back returns to Home. A file played from Downloads has no More Info.
- [ ] Clear Image Cache removes the geometry index as well as image files; no delayed metadata write restores cleared entries.

## Downloads

- [ ] Segmented control switches Queue / Downloaded Titles.
- [ ] Active downloads show speed + ETA (ETA only when duration is known).
- [ ] Pause/resume/cancel work; cancel removes the partial file.
- [ ] Delete asks for confirmation and names the file.
- [ ] Queueing the same episode twice is refused with a visible message.
- [ ] A title with "/" in the name (e.g. "Face/Off") downloads to a valid file.
- [ ] Quit the app mid-download: no ffmpeg process survives (Activity Monitor).

## Extensions & Settings

- [ ] Toggle/uninstall/sync failures surface as an error banner (test: stop engine, toggle).
- [ ] Uninstall / remove repository ask for confirmation.
- [ ] Sync shows a spinner while running.
- [ ] Settings ▸ Storage ▸ Clear All clears disk *and* memory cache (posters reload); each cache's own Clear empties only that cache and its size drops to zero.

## Watch history & playback

- [ ] Detail page: watched episodes show a tick, part-watched ones a progress bar; context menu marks watched/unwatched and "all previous".
- [ ] Reopening a part-watched episode offers Resume / Start Over.
- [ ] Play picks the next unwatched episode; finishing the last one moves a library title to Completed.
- [ ] Up Next countdown appears near the end; Play Now and Cancel work; ring is static with Reduce Motion on.
- [ ] Skip Intro / Credits appears from chapters or a marked intro; S skips.
- [ ] Audio/subtitle language and subtitle delay are remembered per show after relaunch.
- [ ] Drag a .srt/.vtt/.ass onto the player — it loads and is selected.
- [ ] Player ▸ tools ▸ Open In lists only installed players; IINA/mpv open with the right position and title.
- [ ] Sleep timer stops playback; screenshot lands in the chosen folder.

## Network & metadata

- [ ] Settings ▸ Network: switching DNS applies without restart; Test Connection reports each provider.
- [ ] Wi-Fi off: offline banner appears, downloads pause; Wi-Fi on: they resume on their own.
- [ ] Detail page shows recommendations, trailer, airing status/next episode where the provider has them; ⌘R reloads.

## Library, discovery & history

- [ ] Home ▸ Discover shows the selected provider's homepage; providers without one are not offered.
- [ ] Search type filters (Movies/Series/Anime…) narrow results.
- [ ] Library filters and bulk select (move status, remove) work on 100+ items.
- [ ] "N NEW" badge appears on a followed show after a new episode; notification fires once.
- [ ] History (⌘Y) lists recent episodes; stats are plausible; notes and personal rating persist.

## Backup, profiles & lock

- [ ] File ▸ Export Backup, then Import (Merge) on a fresh profile restores library, ticks and per-show settings.
- [ ] Import (Replace) asks twice and writes a safety backup first.
- [ ] Importing a CloudStream Android backup brings in bookmarks, favorites and resume positions.
- [ ] Profiles: create, rename, change icon, switch — each has its own library; downloads are shared.
- [ ] Lock on: relaunch shows the lock screen; Touch ID/password unlocks; cancelling stays locked.
- [ ] While locked: Settings window is covered, menu bar shows "CloudStream is locked", Dock menu is empty, a `cloudstreamapp://continue` link does nothing.
- [ ] Open a title page, a sheet (Change Poster, Extension Settings), a question (Clear History) or leave an Undo notice up, then lock with ⌃⌘L: only the lock screen shows, without a toolbar, and the window (and its tab, and Mission Control) is called "CloudStream". Go menu items are disabled, and VoiceOver reads only the lock screen. The same in full screen. After unlocking the toolbar is back and the layout doesn't jump.

## Diagnostics

- [ ] Settings ▸ Diagnostics ▸ Test All Providers streams results; Stop cancels; Copy Report copies text.
- [ ] "Disable N Failing" disables only failing providers.
- [ ] Log viewer switches Engine/App, filters, "Problems only" works; exported file contains no tokens or cookies.

## macOS integration

- [ ] Spotlight: typing a library title shows it; choosing it opens its page. Turning the setting off removes results.
- [ ] Menu bar extra lists Continue Watching and download status; can be hidden in Settings.
- [ ] Dock icon badge shows downloads in flight; Dock menu resumes a title.
- [ ] Handoff: a title page open on one Mac appears on another signed into the same Apple Account.
- [ ] Shortcuts app shows "Continue Watching" and "Search CloudStream".
- [ ] Help ▸ Keyboard Shortcuts (⌘/) lists shortcuts that actually work.

## Deep links

- [ ] `open "cloudstreamapp://search?q=dune"` searches; `cloudstreamapp://continue` resumes the latest title.
- [ ] `cloudstreamrepo://`, `cloudstream://`, `cs.repo://`, `cs3://` links open the Add-Repository sheet prefilled.
- [ ] `cloudstreamplayer://<query>` opens Search and runs the query.

## Appearance & accessibility

- [ ] Both light and dark appearances are coherent (no white-on-white, no stranded dark cards).
- [ ] Accent color follows System Settings (try graphite + multicolor).
- [ ] Reduce Motion: no scale/bounce animations.
- [ ] Increase Contrast: text remains legible (no tertiary-on-tertiary).
- [ ] VoiceOver: poster cards announce title; scrubber is adjustable (±10 s); all icon buttons have labels.
- [ ] Full Keyboard Access: Tab reaches sidebar, cards, and HUD controls.

## Extensions: keyboard and VoiceOver

- [ ] VoiceOver reads every extension row as name, version, state chip and tier ("Verified repository" / "Community repository"); decorative icons are skipped.
- [ ] Icon-only buttons announce their action with the target's name ("Sync <repository>", "More actions for <extension>", "Details for <extension>", "Dismiss error").
- [ ] The per-extension switch announces "Enable <name>" and its state.
- [ ] Keyboard only: Tab reaches the section picker, filter field, Sync All, Update All, Refresh and Add Repository; every row menu opens with Space; sheets close with Esc and confirm with Return.
- [ ] Consent, re-trust (fingerprints shown and read aloud) and uninstall confirmations are reachable and dismissible from the keyboard.
- [ ] Safe-mode, sandbox-fallback and managed-policy banners are read before the list.
- [ ] Settings → Advanced: Restart in Safe Mode is reachable and announces its purpose.


## Whole flows

These need a person at the running, packaged app. Automated tests cover the
logic behind each.

- [ ] Player: pick another quality of a stream while it plays — it opens at the same place after a short pause, with the same sound and subtitles.
- [ ] Downloads: queue a season to an external drive and pull it out — the items wait with one notice and go on once it is back.
- [ ] Extensions: search, leave the app alone for six minutes, search again — the extensions have stopped meanwhile (Activity Monitor) and answer again.

- [ ] Lock: with a file panel for Export or Import open, lock the app (sleep, or switch user) — the panel result is refused and nothing is read or written.
- [ ] Profiles: start Continue Watching, switch profile before it loads — nothing plays and the new profile's history is untouched.
- [ ] Profiles: queue a download in profile A, switch to B, let it finish — it appears in Downloads for both and in A's library only.
- [ ] Restore: import a backup while the engine is starting — the library restores, Settings shows "Finish Restoring Extensions", and finishing adds the repositories without changing the library again.
- [ ] Restore: choose a backup, switch profile before confirming — nothing is restored into the other profile.
- [ ] Android import with two accounts: the dialog offers all accounts or one; conflicts are listed.
- [ ] History: right-click a row, choose Change Poster…, and the new poster shows there and in the library.
- [ ] History: play a movie, see it in History and in "Movies watched"; remove its row; relaunch — it stays removed and Continue Watching no longer offers it.
- [ ] Player: start a dub episode of an anime; Next/Previous and autoplay stay within dub and in season/episode order.
- [ ] Player: take a screenshot into a folder that cannot be written — the notice says it could not be saved.
- [ ] Player: open an ultra-wide (32:9) and a vertical video on the smallest attached display; unplug an external display while the player window is on it — the window stays fully on screen.
- [ ] Downloads: pause three remux downloads at a limit of three, let three others start, resume the first three — never more than three transfer at once; turn Wi-Fi off and press Resume — it waits.
- [ ] Downloads: delete a download stored on an external disk that is unplugged — "disk not connected", the entry stays; with the file removed in Finder — "Remove from List" appears and deletes nothing.
- [ ] Extensions: clear a provider's credentials while it is running — the next request is unauthenticated; the address field can be emptied to restore the default.
- [ ] Spotlight: titles of the selected profile are found; after switching profile or turning the setting off they are not.
- [ ] Diagnostics: the Engine Output and Engine Errors logs show one start and one exit marker per engine launch, in order.
- [ ] VoiceOver, Reduce Motion, Reduce Transparency, light and dark, and display scale: History rows (movie label), Downloads rows (disk not connected / Remove from List), the Spotlight retry row and the restore button are announced and reachable from the keyboard.
- [ ] Player: play a source whose audio is a separate track behind different headers than its video: audio and video play in sync, seeking works, and switching mirror or closing the player leaves nothing playing. Stop the engine mid-playback: the player moves to the next mirror or reports the failure.
- [ ] Restore: import a large backup and keep using the app meanwhile — the app stays responsive, Settings shows "Restoring…", library edits are refused with "A restore is still being applied", and a video playing during the restore keeps its position afterwards.
- [ ] Library: uninstall the extension a saved title came from and reinstall it from another repository — the title offers "Choose Provider…"; choosing the new provider keeps its note, history and playback settings. While the engine is still starting, no title offers it.
- [ ] Library: with an old title whose provider was never recorded, install the only extension that provides it — the title opens without a relaunch.
- [ ] Profiles: make the selected profile's store unreadable, play something, restore access and retry in the banner — the position played meanwhile appears in that profile only.
- [ ] Library: quit, overwrite the library file (a copy of it!) with other bytes, start — the banner offers to set it aside; doing so opens an empty library and the Import Backup panel on the daily backups, and the old files lie in Application Support/CloudStream/Damaged Library ….
- [ ] Library: remove the extension a merged title was last played from — the title stays in Continue Watching with its position and plays from its other source.
- [ ] Continue Watching, a saved episode and Home's Play in the first seconds after launch: the player opens with its spinner and plays once the engine is ready.
- [ ] Home with many large backdrops (a provider with 4K artwork): scrolling stays smooth and memory in Activity Monitor settles instead of climbing.
- [ ] Minimum OS: every item above on macOS 15.0.

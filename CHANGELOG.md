# Changelog

All notable changes to CloudStream for macOS. Versions follow
[Semantic Versioning](https://semver.org). Add each change under
`## Unreleased`; the prepare-release workflow turns that section into the next
version's notes (see "Releasing" in docs/Maintenance.md). 1.6.1 was never
published: what it lists came out with 1.6.2. Neither was 1.7.1, which didn't hold up
on real sources, nor 1.7.2: what lasted of both came out with 1.8.0.

## Unreleased

## 1.8.0

Everything since 1.7.0. The player loads one source at a time and starts sooner,
extensions run only while you use them, and downloads wait instead of failing.

### Changed

- **Extensions run only while you use them**: each starts when you need it and stops
  five minutes later, whichever it is. None is started or kept running ahead of time.
- **Ready sooner after an update**: extensions are prepared for a new version of the app
  in the background, before you first open them.
- **Repositories are asked for news when their list is six hours old**, no longer at
  every start, and the app is ready up to a second sooner after it opens.
- **Trailers come from the extension's own process**, so a title whose extension is off
  has no trailer.
- **"Retry once after a network error" is gone**: a site that doesn't answer is no longer
  asked twice, so a search with a dead site in it ends sooner.
- **An error from an extension is always worded by CloudStream**, its answers have a size
  limit, and it no longer learns which DNS server you chose.
- **The log says more in less room**: changes to extensions and repositories, what an
  extension lacks on the Mac, and further back in time.
- **Play starts sooner**: Continue Watching and suggestions look for videos while the
  page loads, also right after launch. Just opening a page no longer asks any site
  for videos.
- **Downloads wait instead of failing** when the disk is full, its drive isn't connected
  or the internet is gone, and go on by themselves. One notice says what they wait for.
- **"Mark as Watched" on a series** ticks its episode instead of moving the whole show
  to Completed.
- **A damaged library or list of extensions** can be set aside with a button, so that
  CloudStream starts again and a daily backup can be imported.
- **Fetched subtitles belong to a profile** and are deleted with it, or when all of its
  history is cleared. Downloads save subtitles in the first language of your list.
- **Export Logs is the one export** for a problem report; it names no titles, files or
  sources of downloads. Export Diagnostics is gone.
- **Libraries from before 1.0** are no longer upgraded.
- **Resuming shows a picture sooner**: a stream now begins at the nearest point it
  can show at once, up to a few seconds before where you stopped, instead of
  trying the exact place first and jumping back.
- **Shorter waits when a video stops to load**: it goes on with 2 seconds in
  hand instead of 4 to 24. The messages that told you to pause for some minutes, or how
  many Mbps a stream needs, are gone: their numbers were often far off.
- **The next episode is ready more often**: it is opened ahead, and earlier,
  also when its link needs other connection settings than this episode's.
- **One source plays at a time.** CloudStream no longer loads a second source beside a slow one,
  nor changes source or quality by itself while a video plays: that took from the same line and
  often guessed wrong. The next source plays when one fails, doesn't open, or sends nothing
  any more. A slow one stays until you pick another, or a lower quality, under Quality & Sources.
- **Picking another quality of a stream** opens it anew at the same place, with a short pause.
- The setting "When a source keeps buffering" is gone, since nothing is left for it to decide.
- **The player says why** when an extension is switched off, can't work on a Mac, or is busy, and
  VoiceOver reads the message.
- **A stream with several qualities is one source** in Quality & Sources, with all of its qualities
  and languages under Quality of This Source. It came as one source for each quality, some without
  sound, and the largest always played first.
- **Quality of This Source** is there too when a title has only one source, for the next
  episode, and for live channels.
- **The quality a stream starts with** is measured better on lines to distant servers, which
  begin slowly.
- **One choice at the start**: the links that come within the first second are compared, and the
  best one starts. The first one started at once, and a better one replaced it, often as it was
  opening.
- **Sources come in your order**: the one you picked for the title, then the order and the quality in
  Settings. The app no longer learns which ones to try first, and that setting is gone.
- **Extensions are told apart by their ID alone**, also when two offer the same name.
- **Comparing titles**: the code extensions use to find the closest title is now
  CloudStream's own, because the library's licence didn't fit the app's.
  Matches stay the same.
- **Opening the same film again** is quicker: the index of a film in one file, several megabytes for a
  long one, is kept until you quit CloudStream.

### Fixed

- **DASH links start**: the player opened every quality of such a link, one after the
  other, before it showed a picture, and often ran out of time. Now only the best
  quality and its sound are opened.
- **Streams load faster from far-away servers**: one connection serves all pieces of a
  stream. Each used to come over a new one.
- **A paused video lets the Mac rest**, and the screen may turn off while a playing video
  is minimized or covered. Its sound goes on.
- **More extensions find their videos**: they decrypt and read text the way they do on
  Android, web pages they open in the background tell them their requests, cookies and
  failures, and video hosts go to the extractor made for them.
- **After a change of network, or when the Mac wakes**, searches and pages load at once
  instead of waiting for old connections.
- **A full disk no longer switches every extension off**, and quitting while one loads
  doesn't either.
- **A version you went back from** isn't installed again by itself.
- **Leaving a page ends its work**: searches, web pages and site checks for a title,
  Home or a test stop when you go.
- **Links found before the time ran out** are shown at once when you press Play again.
- **Reasons instead of codes**: Home and the extension test say why an extension can't
  be used, and "Test Connection" counts a site that asks for a check as reachable.
- **Quality labels** such as "1080p60" are read as 1080p, and protected streams keep their
  key when another extension finds them.
- **A download no longer fails** because the app was locked during a site check.
- **An extension that was off when CloudStream started** has its saved login again as soon
  as you switch it on.
- **Sync All and Disable All** no longer pause between one entry and the next.
- **Temporary files of extensions** are removed when they next start.
- **The window stays quick** while downloads run, backups are written or a disk with
  videos sleeps.
- **Titles keep their place** when you remove one of their extensions or a site changes its
  address: they stay in Continue Watching with their poster and play from the other source.
- **Play starts the same episode everywhere**: the next one of the version, dub or sub, that
  you watched last, and the first again after "Clear History".
- **Posters in view load first**, and pictures that failed offline come back when the
  network does. Home and search keep what is loaded.
- **Messages show in the main window while a video plays**, and VoiceOver speaks them.
- **Searches and pages opened while CloudStream starts** wait for it instead of failing.
- **Downloads give up on a hopeless source at once**, check that the file fits before they
  begin, and offer Download again after a failure. Quitting asks before it throws away a
  paused one.
- **Backups hold the extensions you have now**, and no longer hold up the window.
- **Films filed as documentary, cartoon or anime** get a film's poster and data.
- **The check for new episodes** waits until the Mac is awake and no video plays.
- **A withdrawn update** isn't installed, and macOS no longer asks for the Keychain after
  an update when no profile has a lock.
- **The Dock badge and Spotlight** stay right while no window is open.
- **An AI client** left open during this update has to be restarted once.
- **DASH links that stayed black**: resuming or jumping in such a link could stop the
  player for good. No other source started in that window either, and a processor
  core stayed busy, warming the Mac, until you quit CloudStream.
- **DASH links whose server refuses the video** say so within seconds, and the next
  source starts, instead of a black picture that waits for its time to run out.
- **DASH links that hold each quality in one file** can be resumed and jumped in.
- **The exported log says why a source failed**, in the player's own words and without
  addresses, also for a source you left before it showed a picture.
- **A file that is shorter than the video**, such as a notice that it was removed, no longer counts
  as watched to the end: the next source starts at your place, and no episode is ticked off.
- **A source you pick by hand** is remembered for the title once it plays, not when it fails to
  open. Every later start waited for such a source first.
- **A jump you make while a source still loads** is made as soon as it is open.
- **The sound and subtitles you chose** stay when a source loads again, also with the memory for
  each title switched off.
- **With App Lock on**, a minimized video goes on playing: the screen stays on, since a dark
  screen locks the app.
- **Sources that a failure jumped over** are tried after the others. They were left out until you
  pressed Try Again.
- **Subtitle Appearance** stays open while you use it. It went away with the control bar.
- **Small player repairs**: subtitles found late stay when a source loads again, the first timeline
  preview shows the place you point at, and a preview takes no more data than it needs.
- **Maximum quality and Download quality** hold inside a stream with several qualities. They
  chose only among sources, and the largest quality was played or saved.
- **Timeline previews of a stream** load its smallest quality instead of its largest.
- **A source of unknown quality** comes after the others. It was taken for a 400p one.
- **A single source that stays silent** gives way to fresh links after 10 to 20 seconds. It could
  hold the player for 45.

## 1.7.2

Everything since 1.7.0: that version's player and choice of sources, with fixes for
links that didn't start and streams that loaded slowly.

### Changed

- **Comparing titles**: the code extensions use to find the closest title is now
  CloudStream's own, because the library's licence didn't fit the app's.
  Matches stay the same.

### Fixed

- **DASH links start**: the player opened every quality of such a link, one after
  the other, before it showed a picture. That could take longer than the ten
  seconds the app waited, so the link looked broken. Now only the best quality
  and its sound are opened.
- **Streams load faster from far-away servers**: each piece of a stream was
  fetched over a new connection. One connection now serves all of them.
- **More patience with a stream that is on its way**: once its server has
  answered, it gets 20 seconds instead of 10 before another source is tried.
- **A second source no longer slows the first one down**: on a slow line, the app
  loads another source beside the playing one only when that one sends hardly
  anything any more.
- **Extensions rest when you do**: they used to keep running, with their memory, for
  hours after you last needed them. Now they stop after 15 minutes without use and
  start again when you come back. One that keeps the processor busy
  for nothing is stopped within minutes.
- **The screen may turn off while a playing video is minimized or covered.** Its
  sound goes on.
- **A paused video lets the Mac rest**: it woke the processor over a hundred times
  a second.
- An in-app update waits longer when macOS is busy and won't open the downloaded
  disk image yet.

## 1.7.1

### Added

- **Choose the audio language you want**: Settings ▸ Playback ▸ Audio is a list,
  the original language and then English at first. It decides which source plays,
  and which track in a file with several.
- **Every language under Audio**: some sources have a link for each language. They
  all stood under Quality & Sources, thirty rows and more. Now each language is
  one row in the audio menu, whether it is a track in the file or another source.
  Pick one and it plays at the same place, in the same quality where there is one.

### Changed

- **The best source plays, not the first to arrive**: the first link used to win
  even when much better ones came right behind it. Now your audio language comes
  first, then the quality. A video in the wrong language or in a low quality waits
  up to three seconds for a better source, and one found in the first 20 seconds
  can still take over without a stop. What you pick yourself always stays.
- **A shorter Quality & Sources menu**: one row for each quality, and the sources
  in a menu below. Automatic gives the choice back to CloudStream.
- **The language stays when a source fails**: the same language in a lower quality
  plays before another language, and the player tells you when there is no other
  way. A slow connection never changes the language.
- **Comparing titles**: the code extensions use to find the closest title is now
  CloudStream's own, because the library's licence didn't fit the app's.
  Matches stay the same.

### Fixed

- A source of unknown quality no longer plays before a 360p one.
- An in-app update waits longer when macOS is busy and won't open the downloaded
  disk image yet.

## 1.7.0

### Added

- **4K from servers that slow each connection down**: many video servers limit
  how fast one connection is. When that is too slow for the video, CloudStream
  now opens a few more and puts the pieces together. It measures each server by
  itself, stays at one connection where one is enough, and leaves a server that
  refuses alone. You can switch it off in Settings ▸ Playback.
- **Minutes of video ready**: on a Mac with enough free space, a video that is a
  single file loads five minutes ahead or more, on disk instead of in memory, so a
  connection that drops for a moment goes unnoticed. The space is given back as
  you watch, and nothing stays when the video closes.
- **How long to wait**: when a source is a little too slow for a video, the
  player says how long to pause so that the rest plays without stops.
- **A silent source gives way sooner**: when the first source hasn't opened
  after four seconds, a second one loads beside it, in the same quality where
  there is one, and whichever shows a picture first plays. A source you picked
  yourself is left alone.
- **Streams that come in several qualities fit your line**: such a stream now
  starts in the best quality your connection carries with room to spare, goes up
  when the line proves faster and down before the video would stop, without a
  reload you can see. Pick one yourself under Quality of This Source and it stays.
- **Save encrypted streams**: some sources send a video encrypted and give the
  player its key. Such a title could only be streamed. Now it can be
  downloaded too. The file stays encrypted and plays only in CloudStream, with
  timeline previews and without a connection, and it is used only when there is
  no other source or you pick it.
- **Find subtitles**: when a source has none in your language, choose Find
  Subtitles… in the player's subtitle menu, or in the menu of a downloaded
  video. CloudStream searches OpenSubtitles.com and lists first what is in your
  languages and made for a video like yours. The one you pick is turned on at
  once, or saved beside the download, and is there the next time too. You can
  download 5 a day, and about 20 with a free account of your own, which you can
  add in Settings ▸ Subtitles. With an account, CloudStream can also look by
  itself when a source has no subtitles in your languages. That is off until
  you switch it on.
- **Answer a site's check yourself**: some sites want to know that a person is
  there, and their videos were simply missing. CloudStream now tells you and
  opens the site's own check when you press Answer. If you'd rather not, it
  stops asking about that site.
- **Open Source Licenses**: the Help menu shows the licenses of all the software
  inside CloudStream.

### Changed

- **Timeline previews and the video share one download**: previews of single
  files use what the video already loaded and no longer get in its way.
- **Many more extensions work**: an extension could stop, or find no videos,
  because it mentioned a part of Android that the Mac doesn't have, often only
  for a settings screen the app never shows. Those parts are now filled in. Of
  the extensions in the best-known list, a third had such a fault. Now it is
  about one in a hundred. A site can still be down or refuse the app.
- **Extensions keep up with the Android app**: the library that extensions are
  built on now matches the Android app's newest version, 4.9.1.
- **Extensions you already have are converted again** the first time they start
  after this update. That first start can take a few seconds longer.
- **Newer video libraries**: videos play with mpv 0.42 and FFmpeg 9.1, which
  bring a year of fixes for unusual and damaged files. Pictures, sound and
  formats stay as they were.
- **Changing the source no longer interrupts the video**: the next source gets
  ready behind the one that plays and takes over at the same place. When a
  source may be changed is still up to "When a source keeps buffering" in
  Settings ▸ Playback. A server that just failed is tried last for five minutes.
- **Searches run steadier with many extensions**: on a Mac with 8 or 16 GB,
  each letter you typed could stop extensions and start the same ones again a
  moment later. They now stay running while a search still needs them, within
  the same amount of memory as before.

### Fixed

- **A search that comes back empty is tried once more**: some sites turn a
  request away for a moment, often right after another title played. The player
  now asks again after three seconds before it gives up, and the error says why
  when there is a plain reason, such as a site that can't be reached.
- **Titles on your pages are sorted by date too**: a title that is only on a
  page, not in your library, had no release date and came last. It is now looked
  up like the rest.
- **Change Poster in History**: right-click a title there, as everywhere else.
- **In-app updates give macOS more time**: when it refuses to open the downloaded
  disk image at first, the update tries for longer before it reports a failure.
- **The sidebar keeps its icons**: they sometimes disappeared until you opened
  CloudStream again, while the names beside them stayed. macOS mixed them with
  what is behind the sidebar. They are now drawn in a colour of their own.
- **Busy servers and expired links cost less time**: when a server asks to wait,
  CloudStream waits as long as it asks and tries again before it moves on. A
  link that expired since you opened the title is asked for again at once,
  without a full search for sources first.
- **Site checks waste less time**: extensions that ask the same site share one
  check, a check under way is no longer started over with each letter you type,
  and a page that turns out to have no check ends the wait early.
- **An extension that needs a missing part stops less often**: only the step
  that needs the part fails, the rest carries on, and the exported log names
  what is missing.

## 1.6.2

### Fixed

- **Videos start cleanly**: the window changed to the video's shape while the
  first pictures were already playing. It now has its shape before the video
  starts.
- **Sound and picture are in step sooner**: when a video's sound begins a moment
  after its picture, the picture ran ahead and took a second or two to come
  back in step. Now it takes about half a second.
- **Videos with a chosen language start sooner**: the player opened the file's
  own default sound or subtitles, then switched to the language you picked and
  loaded the start again. It now opens with your language.
- **More of Android for extensions**: some extensions look up what device they
  run on while they load, and stopped because the app didn't provide every
  detail that Android does. Those details are there now, along with a few other
  small parts of Android that extensions use as they load.
- **Diagnostics name what an extension misses**: when an extension needs
  something the app doesn't have, the exported log now says what it is.
- **Videos start sooner on slow sources**: when a video resumed or changed
  source, nothing showed until every second of video up to the exact spot had
  downloaded, although the timeline previews already worked. A video that
  isn't showing 1.5 seconds after it opens now starts at the nearest full
  picture before your place, usually a few seconds earlier. On a fast source
  it still starts at the exact spot.
- **Fewer "too many requests" refusals**: the player asked for each video in
  many small pieces, which some servers refuse after a while, and the video
  then stopped. It now asks once, except on servers that need the pieces.
- **Timeline previews no longer hold up the video**: they load over a
  connection of their own, and on a slow source they took the data the video
  was waiting for. The video now comes first: previews load as you move once
  it has 10 seconds buffered, and before that where the pointer rests.
- **A source that sends too little is recognized from the start**: in a
  video's first seconds the player compared the download with the sound alone,
  so it could stay on a source far too slow for the picture.
- **Diagnostics show why a video buffers**: the exported log says how long
  each stop took, how fast the source was and how much the video needs.
- **Large extensions work again**: some had grown past a size limit, so the
  app left out the parts that open titles and find sources. Extensions now
  convert whole, in far less memory, and have room to keep growing. Ones you
  already have are converted again the first time they start.
- **Extensions that need more memory**: one that runs out of memory while
  loading is started again right away with more, and the app remembers that.
- **More extensions load**: extensions that use Android's own JSON reader
  (`android.util.JsonReader`) no longer stop with an error when you install
  them.
- **Diagnostics say which extension failed and why**: the exported log names
  the extension behind a search for sources that found nothing, a site check,
  a refused connection and a title whose extension is missing. It no longer
  counts quitting as a provider's failure, has far fewer repeated lines, and
  still holds no titles and no websites.

## 1.6.1

### Fixed

- **Videos start sooner on slow sources**: when a video resumed or changed
  source, nothing showed until every second of video up to the exact spot had
  downloaded, although the timeline previews already worked. A video that isn't
  showing 1.5 seconds after it opens now starts at the nearest full picture
  before your place, usually a few seconds earlier. On a fast source it still
  starts at the exact spot.
- **Fewer "too many requests" refusals**: the player asked for each video in
  many small pieces, which some servers refuse after a while, and the video then
  stopped. It now asks once, except on servers that need the pieces.
- **Timeline previews no longer hold up the video**: they load over a connection
  of their own, and on a slow source they took the data the video was waiting
  for. The video now comes first: previews load as you move once it has 10
  seconds buffered, and before that where the pointer rests.
- **A source that sends too little is recognized from the start**: in a video's
  first seconds the player compared the download with the sound alone, so it
  could stay on a source far too slow for the picture.
- **Diagnostics show why a video buffers**: the exported log says how long each
  stop took, how fast the source was and how much the video needs.
- **Large extensions work again**: some had grown past a size limit, so the app
  left out the parts that open titles and find sources. Extensions now convert
  whole, in far less memory, and have room to keep growing. Ones you already
  have are converted again the first time they start.
- **Extensions that need more memory**: one that runs out of memory while
  loading is started again right away with more, and the app remembers that.
- **More extensions load**: extensions that use Android's own JSON reader
  (`android.util.JsonReader`) no longer stop with an error when you install
  them.
- **Diagnostics say which extension failed and why**: the exported log names
  the extension behind a search for sources that found nothing, a site check, a
  refused connection and a title whose extension is missing. It no longer
  counts quitting as a provider's failure, has far fewer repeated lines, and
  still holds no titles and no websites.

## 1.6.0

### Added

- **Suggestions from your own library**: Home now opens with a few titles
  worth watching tonight in edge-to-edge artwork, each with its reason
  ("Because you liked…", "You left off at S2 · E4", "Saved 8 months ago"), and
  Play starts them right there. Your library row now sits right below Continue
  Watching, and up to three rows after it bring back what got buried: Picked
  for You, a page that is still waiting, shows you left behind, a genre you
  like and more, chosen fresh each day. They come from your library, history,
  ratings, pages, notes, downloads and the title pages you opened. They are
  worked out on your Mac, without any recommendation service. Right-click a
  title and choose **Not Interested** to stop seeing it. **Settings → Library
  → Home** turns suggestions off or resets them.
- **More title logos**: Home's hero and title pages also show a title's logo
  from TMDB when its provider lists none or its logo doesn't load. Until one
  is there, or when there is none, the name shows as text.
- **Your titles in More Like This**: title pages mix titles from your own
  library into the provider's list, and show yours when the provider has none.
- **Show posters only** (**Settings → Library → Title Cards**, off by
  default): title cards on Home, in the Library, on pages, in Search and on
  title pages show just the artwork, without the title, episode, year or
  other text under it. Point at a poster to see its title; VoiceOver still
  reads it. Backups carry the setting.
- **Poster size** (**Settings → Library → Title Cards**): a slider makes title
  and episode cards smaller or bigger, from 60% to 160%, on Home, in the
  Library (every layout), on pages, in Search and in More Like This. Bigger
  posters are loaded sharper, not just stretched. Backups carry the setting.
- **More Info on Continue Watching**: right-click a card in Home's Continue
  Watching row and choose **More Info** to open the title's page instead of
  resuming it. A file played from Downloads has no title page, so its card
  doesn't offer it.
- **Save the backdrop or the title logo**: on a title's page, right-click the
  backdrop and choose **Save Backdrop to Gallery**, or right-click the title's
  logo and choose **Save Title Logo to Gallery**. Before, the menu only had the
  poster, whatever you clicked. Each is saved at its largest size, a logo keeps
  its transparent background, and the Gallery's Kind filter lists both.

### Changed

- **Home is calmer**: Continue Watching disappears when nothing is in
  progress, a new library starts with one hint instead of empty boxes, and
  next to suggestions the provider's homepage starts with two shelves and a
  **Show All** button.
- **Specials come last.** Play starts a show at its first regular episode, a
  finished show no longer runs on into its specials, and the season menu lists
  Specials, so they can be picked, marked and downloaded.
- **Completed means finished.** A show moves to Completed when you watch its
  last regular episode, not while it is still airing and not while you rewatch
  it.
- **Episodes continue where you left them** when you change episodes inside
  the player or open a downloaded video, following the saved-position setting.
- **Library pages show their custom order** when they were arranged; Custom
  Order is in the sort menu.
- **Delete CloudStream names the Gallery**, says that backups don't hold it and
  offers to export it first.
- **The idle lock works in the background**, without waiting for you to come
  back; a playing video holds it off. Deleting a locked profile asks for its
  owner first.
- **AI assistants (MCP)**: CloudStream asks you before an assistant opens an
  address that CloudStream didn't give it, even with auto-approve on.
- **An extension that hangs while loading** is set aside after repeated tries,
  like one that keeps crashing.
- **Remove in Favorites** takes titles out of Favorites and leaves them in
  Watching, Plan to Watch and your other lists. Before, it did the reverse.
- **Safe Mode runs no extension code at all**: installs and updates are checked
  and stored, and first run when Safe Mode is off.
- **Encrypted streams are not downloaded.** They were saved scrambled and
  reported as completed; now another source is used, or the download says that
  they can only be streamed. Delete a scrambled file from an earlier version.
- **Faster with a real library**: CloudStream starts sooner, and opening,
  sorting and changing a list, Favorites or History no longer makes the window
  wait. It used to read every saved title again for each of these; now it reads
  them once and keeps them up to date. Jumping far down a very long list no
  longer stalls it either.
- **Posters fill in sooner**: twice as many load at once, the first ones come
  as soon as the extensions are ready, and Home's big picture no longer keeps
  its place empty for two seconds on a slow connection.
- **Lighter on your Mac**: scrolling through many posters takes about half the
  memory on Macs with 8 GB, the engine wakes the processor a third less often
  while nothing plays, and Spotlight is told only about the titles that
  changed.

### Fixed

- **CloudStream opens without flickering**: while the app started, the sidebar
  could jump between a narrow and its normal width several times, with its
  names cut off, and Home's hero showed as an empty box and then as white text
  on nothing before its picture came. The sidebar now keeps its width, and the
  hero fades in once, with its picture. Artwork no longer starts behind the
  tab bar of a window that opens with one, and Home no longer says "No
  homepages yet" for a moment while your extensions are still being asked.
- Light appearance: the text and buttons on a title's page are readable again
  (they were white on a white fade), and on macOS 26 episode rows, download
  cards, loading shelves and artwork placeholders stand out from the page.
- Window tabs: a title's page now names its tab, which was blank, and its
  artwork starts below the tab bar instead of running behind it.
- **Extensions without internet on macOS 15 and 26**: the extension sandbox
  refused an extension's connection to CloudStream itself, so searches and
  links from every extension failed (seen on macOS 15.8.3 and 26.7.3).
- **TMDB on networks that block it**: some internet providers block TMDB,
  and every TMDB feature (Change Poster's TMDb tab, release dates, runtimes
  and posters filled in the background, search suggestions and gallery
  credits) then waited until it timed out. TMDB requests now also go through
  the engine's own DNS lookup (your DNS-over-HTTPS setting), next to macOS's
  own networking, and use whichever answers. When neither does, the TMDb tab
  says so with a **Try Again** button instead of loading for a long time,
  background lookups pause for 15 minutes instead of waiting out a timeout
  per title, and the diagnostics log records why.
- **Library and backups**: opening a title from an older backup could stop
  every later change from saving until a relaunch. One odd value from a provider or
  an old setting no longer blocks every backup, and a backup too large to
  restore leaves out the largest chosen posters and says so. Separate from This
  Title lasts, chosen posters survive clearing the history or playing another
  source, and a profile that was never opened causes no backup warning.
- **Downloads**: a video whose source left out parts was saved as Completed.
  Missing parts are now asked for again, then other sources are tried; if none has
  the last few, the download says so. A dropped connection continues on the
  same source, retries use fresh links, big files no longer fail at the very end
  on slow disks, and downloads wait instead of failing when the engine or the
  network is down. Deleting a video no longer deletes another video's
  subtitles, queueing a very long season no longer freezes the app, and live
  channels no longer offer a download that can't finish.
- **Player**: after a playback error nothing keeps playing behind the message
  and the Mac can sleep. A paused video stays paused when CloudStream switches
  source or restarts its engine. Try Again repeats what failed, the saved intro
  of a show appears on its next episodes, autoplay no longer takes the keyboard
  from the main window, and a trailer pauses the video that was playing.
- **Extensions**: one repository that timed out stopped automatic updates and
  revocations for all of them. Extensions start faster after an update, get
  changed sign-ins, addresses and DNS at once, keep working when their
  publisher starts publishing checksums or when they change their list of
  sources, and install without holding up playback. Repositories found through
  a web page are still refreshed after the page is removed, and skipped ones
  are listed with the reason.
- **Streams and titles that couldn't open**: addresses with a plus sign, very
  long addresses, playlists with spaces or other odd characters, and player
  scripts that hide their text in codes.
- **Gallery**: exports carry the notes on stills, more than 2,000 stills are
  imported whole, and a damaged export can't crash the Gallery.
- **AI assistants (MCP)**: a request can't be approved after the assistant gave
  up, the app locked or the profile changed, and an open question no longer
  freezes the rest of the app. Changes to a title with several sources reach
  the title itself, notes are added instead of replaced, and searches say which
  providers failed.
- **More sources on some titles**: more kinds of video links and players with
  very long addresses work, a title with many mirrors no longer loses some of
  them, and one host that fails no longer costs a title its other sources.
- **Continue Watching** no longer offers a film or episode that you stopped in
  its credits, and keeps a title you are watching when you add a second source
  of it. When a source can't resume and plays from the start, your saved
  position is kept until you have watched five minutes.
- **Downloads continue** after a relaunch when only the lost connection had
  stopped them, pause at once, and finish behind the lock when a site needs a
  hidden page. After a downloaded episode the next one plays from disk too,
  also without a connection.
- **One title, once**: a provider that answers from changing mirror addresses no
  longer makes a saved title look new, with **Add to Library** and its history
  on a second entry. Entries already doubled that way are joined when your
  library opens, after a recovery copy, with their status, favorite, rating,
  notes, pages and history.
- **Watched episodes stay marked** when a provider changes how it writes its
  episodes, and a title with several sources shows what you watched at any of
  them. History lists each episode once. **Clear Watch History** clears every
  source of the title.
- **Extension updates that can't run on your Mac** say why on the Extensions
  screen, and automatic updates stop trying the same file over and over.
  Extensions that ask for the Android version no longer stop there.
- **Pages follow merged titles**: an entry moves to the title that is shown,
  and a title is on a page once, whichever source you added it from.
- **AI assistants (MCP)**: duplicates are found by address, TMDB or IMDb ID
  and title, also among titles you only played; merging names the title that
  stays in front; one of two equal page entries can be removed with `entryId`;
  and analytics counts titles kept only on pages apart from missing ones.
- **Private notes are saved while you type**, and before you quit, lock or
  switch profiles. A note changed elsewhere meanwhile is kept beside yours.
- **Your own order**: rearranging a collection while another sort was showing
  replaced it for good. Now a notice offers **Undo**.
- **Backups**: a library that holds only pages is backed up too, Replace keeps
  the watch history of downloaded files, and Merge keeps merged titles merged
  and doesn't bring back a poster you had reset. A title saved twice no longer
  keeps a profile from opening, and cleared watch history stays cleared.
- **Open CloudStream**, **Search…** and **Show Downloads** in the menu bar, and
  the Go menu, open a window when all are closed.
- **Missing results**: one title with an unusual line break in its name no
  longer hides a provider's results or makes Home fail with "The engine
  stopped", and titles with a very long episode list open.
- **Networks that only offer IPv6** (NAT64): extensions reach sites that have
  no IPv6 address of their own.
- **Subtitles**: titles with many subtitles always offer your own file and the
  languages you prefer. Open In leaves out players that would play a stream
  without sound or scrambled.
- Extensions: a source missing from one start with a bad connection stays, an
  update isn't switched off for the old version's crashes, a slow start no
  longer hides all extensions, and saved settings no longer return to older
  values.
- Library: a selection no longer carries over to another profile, and dragging
  a card in a large collection is smooth. Leaving a title page while it reloads
  no longer shows "Couldn't reload: cancelled".
- An update is checked once more right before it is installed.
- An update no longer fails when macOS can't open its disk image at the first
  try.
- A search cut off by an engine restart offers Retry, Discover keeps the
  provider you chose in Safe Mode, and Show posters only keeps the title under
  cards without artwork.

### Security

- An extension could make CloudStream delete files outside the extension's own
  folder, or be given access to them, by leaving links there.
- Extensions, and the pages they open, can no longer reach your own network
  through public IPv6 addresses or WebRTC, stall or crash the engine with a
  crafted pattern or an oversized answer, use up every network connection, or
  receive other extensions' video links.
- **The app lock covers everything**: while CloudStream is locked, the toolbar
  is hidden, open sheets, questions and notices close, and window names and
  download notifications name no title. Page names, Share, Favorites and open
  sheets used to stay usable above the lock screen.
- One extension, stream or broken page text can no longer end or freeze the
  engine or the app for everything else, or take every shared connection.
- **Restore Previous Version** follows an organization's repository rules and
  is refused for an extension that its publisher withdrew.
- Deleting a profile also deletes the recovery copies of its library.
- **AI assistants (MCP)**: the question before adding a repository always names
  the address that is added, and an unreadable token is reported in Settings
  instead of being replaced silently.
- Stream addresses are no longer written to the macOS system log, and TMDB
  searches are no longer kept in a cache on disk.

## 1.5.0

### Added

- **AI assistants through MCP** ([ADR-0026](docs/adr/0026-local-mcp-server.md),
  [setup and tools](docs/mcp-api.md)): turn on **Settings → Advanced → AI /
  MCP** (off by default), pick your AI app and copy its ready-made setup:
  Claude Desktop, Claude Code, Codex, Cursor, VS Code, Antigravity, LM
  Studio, Windsurf, Gemini CLI and Zed are listed, and any other app that
  speaks MCP can start the bundled `cloudstream-mcp` or connect to a local
  address. Apps on the newest MCP version, which skips the handshake, work
  too. The assistant can then look
  through your library, history, pages, gallery, extensions and
  repositories, search your providers, check a `.cs3` file's compatibility
  without running it, and control the player. Changes to your library or
  extensions show a preview first and apply only once you allow them, unless
  you turn on auto-approve; adding or removing repositories, installing or
  removing extensions and deleting library data always wait for you to
  click Confirm in CloudStream. It works only on this Mac, only while
  CloudStream is open and unlocked, and only with the token you can rotate
  or revoke in Settings.
- **More MCP tools for curating and studying films:** an assistant can add a
  title it found on your providers to the library (without saving the same
  address twice), make and rename pages, put single episodes on them and
  arrange them in an order the app keeps, write notes on an episode or a
  moment, open the player at an episode or time, file gallery stills on
  boards with tags and a note, save the frame on screen, find titles by
  their notes or years, and see library statistics. It also gets the local
  path of each gallery image, and a failed extension stage now reports its
  cause, a redacted message and the extension's last error lines. These
  changes preview first like the others, and CloudStream keeps a recovery
  copy of the library before applying them, and before an assistant
  replaces a title's note or clears your watch history. Pages and episode
  notes made this way are kept in backups.

### Fixed

- **Extensions start about 8 seconds sooner.** Every extension process
  spent 8 seconds setting up encryption before it could answer, because
  its sandbox hid the system folder that holds the random number source.
  Searches across several extensions, the first play of a title and
  extensions that restart after being idle all wait less.
- **Backups:** automatic and manual backups no longer fail with "The backup
  file is damaged: Invalid preference 'playbackMaxQuality'". A setting at 0
  or 1, such as Maximum quality at Best available or one download at a
  time, was saved as on or off, and the backup then refused its own file.
- **Library:** choosing a provider for a title it already has saved, for
  example after removing one of two copies of the same extension, now
  merges the two into one title instead of failing with "conflicting
  provider identities". Status, favourite, rating, notes, history,
  playback settings and pages are kept, and the other titles in the group
  move over too.
- **Library:** a library database that another app or a restore left
  without its `-wal` and `-shm` files opens again. It used to fail at
  launch with "SQLite 14".
- **Extensions:** extensions that stopped on missing Android types (`Typeface`,
  `ViewGroup`, `TextView`, `PackageManager`) get further. Extensions that draw
  their own Android screens may still stop on other missing types.

## 1.4.0

### Added

- **Gallery** ([ADR-0024](docs/adr/0024-shot-gallery.md)): press G while
  something plays to save the frame, without subtitles, at the film's own
  size. Stills land in Unsorted and can go on boards you make in the
  sidebar's new Gallery section, with boards inside boards and a still on as
  many boards as you like. Stills sit in rows that keep each frame's shape,
  open large with their film, episode and moment, and Play from Here goes
  back to that moment. Backups don't include the gallery yet.
- **Gallery stills, part 2:** saved frames lose their black bars and show
  their aspect ratio by name, such as "2.39:1 (Scope)". Each still gets its
  five main colours as swatches you can click to copy, and you can add your
  own tags. The filter field finds stills by film, tag or ratio, and each
  gallery screen has Ratio and Tag pickers.
- **Gallery stills, part 3:** export a board, Unsorted or the whole gallery
  as a folder of images, and import images, folders of old screenshots or
  an exported gallery. Old screenshot names give the film and moment, and
  importing an export on another Mac brings back its boards and tags. In
  builds with a TMDB key, stills show the film's director and
  cinematographer, and the filter field finds stills by either.
- **Gallery redesign:** the gallery is now one Gallery row in the sidebar,
  with Stills and Boards. Boards show as collage cards and open as their
  own pages, with the boards inside them on top. Stills can be shown in
  rows, columns or a grid, grouped by film, ratio, month or tag, sorted
  six ways including by colour, filtered by ratio, tag, kind or whether
  they're on a board, and resized. Each board remembers its own view. A
  still opens large on a dark background, goes full screen with F, steps
  with the arrow keys and shows its details in clear sections beside it.
- **Save posters to the Gallery:** right-click a title anywhere, or the
  artwork on its page, and choose Save Poster to Gallery. The poster is
  saved at the largest size available and can go on boards like a still.
- **Export chosen stills:** ⌘-click or ⇧-click stills to pick them, then
  export them as one folder or add them all to a board. Export Still… on a
  still's menu exports just that one.
- **Zoom into stills:** pinch, press ⌘+ and ⌘- (⌘0 to fit), use the zoom
  buttons, or double-click to see actual pixels, then drag or scroll to
  look around.
- **Choose your own poster** ([ADR-0025](docs/adr/0025-custom-posters.md)):
  right-click a title's poster anywhere, or the artwork on its page, and
  choose Change Poster… to pick from every poster TMDB has for it (by
  language, or with no text), the artwork of its other sources, your
  Gallery stills, an image file, a pasted image or a link. An image that
  isn't poster-shaped is cropped first, where you choose. The poster shows
  everywhere the title does, stays through refreshes and comes back with a
  backup, and Use Default Poster puts the old one back.

### Fixed

- Gallery: wide stills no longer spill over their neighbours in Grid view
  or across a board's collage card, and the collage always shows one large
  still beside two small ones.
- Gallery: a still opened in full screen no longer leaves an empty band
  across the top, and its title and buttons line up.
- Gallery: the still view's buttons work in full screen, which now fills
  the screen without a title bar, and its top bar sits clear of the
  window's title bar.
- Gallery: the still view's buttons are small rounded rectangles that match
  the rest of the app, with Play from Here in white.
- Library and pages: in the Layout menu, Gallery and By Artwork now each
  show their own icon; they were the wrong way round.
- **Gallery:** Save Poster to Gallery now saves the poster you chose with
  Change Poster, not the provider's.
- **Library:** a title saved before its provider showed a poster now gets
  one when its details are next loaded, or from TMDB in builds with a TMDB
  key. Titles still without one are checked again once a week.
- **Security:** posters, artwork and subtitle files are now downloaded
  through the engine's network guard, the same one extension web pages use.
  An address an extension gives can no longer reach devices on your home
  network by using a name that points there.
- **Gallery:** a still saved with G just before the player closes is no
  longer lost without a word. It's saved once the frame is written, and if
  it can't be, a message says so. Images left behind by an interrupted
  save or import are cleaned up.
- **Pages:** a title that gets its poster later now shows it on your pages
  too, not only in the Library. Titles whose provider sent an empty poster
  address are checked again once a week like ones with none.
- **Gallery:** importing an image whose name looks like a very long
  timestamp no longer quits the app.
- **Gallery:** an export that fails or is stopped leaves no half-written
  folder behind, and imports and exports show their progress with a Stop
  button. An import keeps going, into Unsorted, if its board is deleted
  meanwhile, and an exported gallery's file is read without freezing the
  window.
- **Gallery:** the Gallery screen no longer reloads every still whenever
  something unrelated in the library changes, and exporting a large
  gallery starts faster.
- **Gallery:** the full-screen still follows display changes, such as
  unplugging a screen, and pressing F in a second window shows that
  window's still.
- **Gallery:** after G, the Add to Board button goes away once the still is
  on a board, rather than staying for eight seconds.
- **Change Poster:** the size shown for a picked image is its real size,
  not the preview's.
- **Links:** a Continue Watching link opened from another app now opens the
  title's page rather than starting playback.
- **Sidebar:** in a short window the sidebar's rows no longer draw over
  the account button at the bottom. The list stops above it and scrolls.
- **Title logos:** a title's logo no longer often shows as plain text the
  first time its page opens. The logo now loads ahead of the cast photos and
  episode pictures, and a logo that arrives late still replaces the text.
- **Home:** leaving Home, or closing its window, while its shelves were still
  arriving could stop the extension behind them, so its next search or play
  had to start it again. A slow window also no longer holds up that
  extension's other work.
- **Search:** after an extension is updated, turned off or removed, a search
  no longer shows results remembered from before. A remembered result the
  new search doesn't return again goes away once the search ends.
- **Extensions:** Test now checks each site again instead of passing on
  search results and links remembered from the last few minutes.
- **Most-used extensions:** the library filling in missing details, episode
  checks and pages loaded for a resting pointer no longer count as using an
  extension, so the ones kept running are the ones you actually use. The
  last minutes of use before quitting are kept too.

### Changed

- **Smoother streaming through the relay:** sources the app relays (those
  that need their own headers or cookies) now reuse their connection to the
  video server instead of opening a new one for every segment, range and
  seek, and a paused stream is no longer dropped after 10 seconds, so
  resuming doesn't have to reconnect.
- **Faster extension traffic:** extensions' connections pass each piece on
  at once instead of holding small writes back, a site whose first address
  doesn't answer is tried at its next address after 3 seconds instead of 15,
  and opening a title that is already loading in the background waits for
  that load instead of starting a second one.
- **Posters load ahead:** the cards just past the edge of Home's Discover
  shelves and of search results load while the first ones show, so
  scrolling a shelf shows artwork instead of placeholders. Nothing is loaded
  ahead on a low-data or metered network.
- **Snappier screens:** while the library fills in missing years and posters
  in the background, screens update together every few seconds instead of
  after every title. History, the Library's sort and filter menu, resizing
  the window and long episode lists also do less work each time they redraw.
- **Search:** pressing Return, or picking a suggestion, no longer restarts a
  search already running for the same words, and the last results of a burst
  show at once instead of waiting for the next extension to answer. Retry
  still searches again from the start.
- **Searches are remembered:** searching the same words again within 10
  minutes shows the earlier results at once, whatever the case or spacing,
  instead of asking every extension again. Failed or empty answers aren't
  kept, so those extensions are asked again, and an extension that hasn't
  answered after 20 seconds is given up on, so one stuck site no longer
  holds a search open.
- **Most-used extensions stay ready:** the app keeps the extensions you use
  most, and those with the most titles in your library, running in the
  background, so opening their titles doesn't wait for them to start. How
  many it keeps depends on the Mac's memory. Extension code that was already
  checked on an earlier start isn't checked again, so starting is quicker.
- **Quicker title pages:** resting the pointer on a card loads that title's
  page and logo, so clicking it opens at once. A title's video links are
  reused for a few minutes when you play it again, or for 90 seconds when
  one of its sources failed.
- **Home fills in shelf by shelf:** the first time a homepage loads, each
  shelf shows as soon as it arrives instead of all of them waiting for the
  slowest.
- **Extension updates wait:** an extension you're using, or used in the last
  15 minutes, is updated once you've stopped using it, instead of mid-play.

### Security

- **Engine:** OkHttp 5.5.1, which stops trusting eight compromised eMudhra
  intermediate certificates. DNS-over-HTTPS still falls back to the Mac's
  resolver only when the chosen resolver can't be reached.

## 1.3.1

### Fixed

- **Library:** sorting by release date now works for the whole library
  without opening each title. CloudStream fills in every saved title's
  release date, runtime and IDs in the background, once, from its provider
  and, in builds with a TMDB key, from TMDB. Titles whose provider is not
  installed are skipped instead of asked again and again, and a failed title
  is tried again later. The sort is now "Release Date": titles of the same
  year are ordered by day, then name. Pages can sort by release date too.
- **Playback:** a start no longer reloads itself. The links a show's page
  already found are ranked together before the first load, and a start
  switches to a better link that arrives later at most once, instead of
  reloading for each one, which sites answered with "too many requests".
- **Playback:** a site that answers "too many requests" is tried once more
  after a short pause, then the player moves to another site instead of
  that site's next mirror, and it no longer counts against the source.
- **Playback:** a source you pick that won't open no longer waits half a
  minute for a new search. The player tries that source's other links, then
  goes straight back to what was playing, and your pick no longer counts
  against the source.
- **Streams:** a link whose extension chose its own browser identity keeps
  it, instead of being sent as Safari with a site pass meant for another
  browser.
- **Diagnostics:** a failed source in the app log now shows the source's
  name, a code for its site that changes with each launch, and whether it
  played through the engine, so repeated refusals can be traced.
- **Source choice:** what the app learns from your playback no longer
  outranks your source order or the quality you chose. It is kept for each
  source and quality apart, so a fast 720p start no longer pushes that
  source's 4K link down, and it only decides between links that are
  otherwise equal. A site refusing a link no longer counts against the
  source. What was learned before this version is cleared once.
- **Speed:** opening a show's page and leaving it within two seconds no
  longer starts a search for its links, so a quick look around no longer
  holds up the page you stay on.
- **Speed:** the two extensions used most recently stay ready for 20 minutes
  instead of 5, so coming back to them skips their roughly 9 second start.
- **Speed:** the engine remembers each site's address for a minute and a
  failed lookup for 15 seconds, instead of asking again for every
  connection.
- **Engine:** reports the app's version instead of 1.2.0.
- **Engine:** quitting or restarting gives the engine time to close its
  extensions cleanly instead of force-stopping it after 1.5 seconds.

### Changed

- **Diagnostics:** the app log records where each extension's start time
  goes and why a site's address could not be found, to guide further speed
  work.

## 1.3.0

### Fixed

- **Site checks:** the app's hidden Cloudflare check page now identifies as
  Safari, the browser it really is, instead of as the extension's Chrome, a
  mismatch Cloudflare can hold at the check, and it keeps running while hidden.
  The site and the video stream then get that same browser with its pass,
  extensions cannot change which browser the page claims to be, and requests
  to one site that are checked at the same time share one check instead of
  three or four.
- **Playback:** large 4K streams no longer jump between sources when the
  connection itself is too slow for them. The player learns how fast each
  source downloads while it is downloading flat out, forgets those speeds
  when the Mac changes network or wakes from sleep, and keeps a larger
  buffer (up to 1.5 GB, an eighth of memory) when the connection is close to
  the stream's bitrate. When playback keeps starving it first tries another
  source, then plays a lower quality of the same stream and says so, also
  when the stream is the only one. An HLS stream with no lower quality
  listed is asked for a lower variant of itself, at the same place.
- **Playback:** the wait after a stall on a slow connection is sized to the
  connection, so it no longer counts as a long stall that leaves the source.
  Changing the audio or subtitle track no longer counts as buffering either.
- **Playback:** a start whose only mirror sends nothing fetches fresh links
  after 10 seconds instead of after the whole 45 second load deadline, and a
  start with no working link ends at the deadline.
- **Playback:** a source picked in Quality & Sources that the site refuses
  is fetched again once, and if it still fails the source that was playing
  comes back where it was, instead of moving on to sources nobody chose.
  A playing source the site starts refusing also gets fresh links first.
- **Extensions:** a page an extension loads to find a video reports what it
  found in time, instead of just after the engine stopped waiting for it.
- **Security:** the trailer extractors the engine runs itself can no longer
  connect to this Mac or the local network, on any redirect.

### Changed

- **Memory:** fewer extensions run at once on Macs with less memory: 4
  (plus 2 while all are busy) under 12 GB and 6 (plus 3) under 24 GB, so a
  wide search no longer holds 3 to 4 GB on an 8 GB Mac.
- **Diagnostics:** the logs now record plays that end before their first
  frame, how long each extension took to start and when the player began
  opening the stream, so they show whether the wait before the picture is
  the app's or the network's.

## 1.2.0

Fixes from the December 2026 audit ([master audit](docs/Master-Audit-2026-12.md)).
Several undo regressions introduced in 1.1.1.

### Fixed

- **Links:** extensions find links again on sites that pack their scripts
  or use JW Player setups with quoted keys, and a timeout in one place no
  longer ends the whole link search. The extension API's AES, HLS key IV
  and sync-redirect helpers behave as upstream CloudStream again, and an
  address with a line break keeps its scheme and host, as on Android.
- **Playback:**
  - A slow source that keeps playing is no longer swapped for a worse one:
    sources switch only when playback starves.
  - A stream that breaks off mid-file reconnects where it stopped instead
    of ending.
  - When every mirror fails, and on Try Again after a long pause, the app
    fetches fresh links.
  - Links with spaces or brackets in their address play.
  - Playback starts at once on a usable first link; a better one that
    arrives within 3 seconds replaces it before the first frame.
  - Closing the player while a stream is opening no longer stalls the app.
  - A source whose stream hasn't opened after 10 seconds gives way to the
    next one, instead of holding the start for 45 seconds.
  - A link that expired before it was used is replaced with fresh links at
    once, instead of trying the other links fetched at the same time.
  - Offline, Play says so at once instead of blaming the sources, and just
    after the Mac wakes a failed source is tried once more.
  - A rare crash as the player's video closed is fixed.
- **Episodes:** the next episode is prepared late enough to still be valid
  and its preparation is reused, and extensions are no longer restarted
  after almost every use.
- **Extensions and engine:** cancelling a request no longer stops the
  extension; identical link requests share one resolution; a search starts
  at most four extensions at once; a possible deadlock in provider lookup
  is gone; streams on IPv6 addresses play through the relay again; stream
  checks no longer use up link loading's rate limit; an extension's
  connection no longer loses the end of a reply; less noise in the log.
- **Network:** answers from encrypted DNS are kept instead of being retried
  with the system resolver, and filtering resolvers are marked in the
  picker; a site that no longer exists is reported as such and checked less
  often; TLS failures record their cause for diagnostics.
- **Data:**
  - Automatic backups no longer fail after a downloaded file is deleted.
  - Restoring an old backup no longer merges two providers' titles that
    share a name.
  - Profiles locked because the Keychain couldn't be read no longer stay
    locked for good.
  - The source priority list remembers when each source was last used, and
    sources can be removed; a removal applies at once.
  - Library titles whose provider is gone are listed in one place, to
    search other providers or remove.
- **App:** quitting or deleting CloudStream no longer hangs when the engine
  can't be stopped, and a failed engine connection recovers without a
  relaunch.
- **Challenges:** when a site's anti-bot check can't be passed, the
  extension's request ends after one attempt (18 seconds on a site that
  hasn't passed one yet, 30 on one that has) instead of waiting 90 seconds
  and trying the same check twice more. A site whose check failed is
  skipped for 5 minutes, up to three sites' checks run at once, and a
  check nobody waits for any more is stopped.
- **Links:** a `cloudstreamapp://` link runs in the open window instead of
  opening a new, empty one.
- **Audio tracks:** split-audio track names keep their commas and
  semicolons, as in 1.1.0.
- **Memory:** on Retina screens, posters are counted at their real size, so
  the artwork cache keeps as many as intended instead of a quarter.
- **Launch:** the provider homepage's extension is started early only when
  Home shows Discover.
- **Engine log:** a worker that disconnects mid-handshake no longer prints
  an error.

### Changed

- **Speed:** posters load from small thumbnails on disk (a 1 GB cache by
  default); Home and info pages show their saved copy at once and refresh
  in the background; each extension keeps its own HTTP cache.
- **Faster starts:** when a show's page opens, the links for the episode
  its Play button would play are found ahead of time and the show's
  extension stays running, and an episode that is being prepared starts
  from the links already in.
- **A quieter player:** while a video loads, the player shows only a
  spinner. Source switches, fresh links and reconnects happen without a
  note on screen, and a source that keeps buffering is left for the next
  one without asking (Settings ▸ Playback can turn that off). When a video
  can't play, the card says so in one line and offers **Try Again**, which
  tries a source that hasn't failed yet first, and **Close**. The details
  are in the log.
- **Learned sources:** the player learns which sources work for each show
  and tries those first. The Quality & Sources picker marks a source
  "Usually works" or "Often fails" and can reset what was learned for a
  title; Settings ▸ Playback turns learning off.
- **Settings ▸ Storage:** each cache's size, limit and Clear, and the sizes
  of downloads and the library.
- **Diagnostics:** the app log records mirror failures, source switches,
  early stream ends, link refreshes and prefetches, without addresses or
  titles. The logs, the Diagnostics viewer and Export Logs no longer name
  the websites you stream from, and an extension's last error lines are
  kept when it exits.
- **Download:** the disk image is smaller (about 80 MB, was 95 MB).

### Security

- **Engine:** Ktor 3.5.3 and Netty 4.2.22, which fix the advisories
  published for the engine's HTTP server since 1.1.1. dex2jar 2.4.39,
  which translates extensions more accurately.
- **Media:** FFmpeg 9.0.3, fribidi 1.0.18 and HarfBuzz 14.6.0, which fix
  out-of-bounds reads and writes on malformed video, subtitles and fonts.

## 1.1.1

Hardening and stability release addressing 68 defects identified during a comprehensive two-pass adversarial QA audit across the player, persistence, engine daemon, scraper library, and client UI lifecycle.

### Fixed

- **Client & Lifecycle**:
  - Drain daemon supervisor stop completions unconditionally on shutdown timeout to eliminate uninstaller and quit deadlocks.
  - Fix high CPU busy-spin by partitioning IPC signals into dedicated asynchronous streams and pacing media state polling.
  - Drain stale restart events in player controller and pace Metal display link presentation to prevent frame judder.
  - Safely synchronize Metal OpenGL contexts under render locks during display reconfiguration.
- **Persistence & Security**:
  - Remap and deduplicate library page entries during identity migration to prevent unique constraint crashes.
  - Implement SQLite WAL busy timeout and retry backoff to prevent locking errors under concurrent writes.
  - Enforce fail-closed Keychain locking and preserve snapshot integrity during profile restoration.
- **Engine & IPC**:
  - Provide non-null Android mock Resources and Assets in extension sandbox to prevent runtime crashes.
  - Correctly delegate ContextWrapper storage to base context and handle opaque URIs and surrogate pairs in URL parser.
  - Fix worker process pipe file descriptor leaks and eliminate SOCKS5 egress socket hangs on upstream disconnect.
- **Scraper Library**:
  - Hex-decode HLS AES-128 IVs accurately and support explicit IVs in CryptoJS decryptor.
  - Cap JsList sparse allocation to avoid out-of-memory spikes and cancel sibling coroutines on errors in parallel collections.
  - Thread-safe synchronization on AtomicList with dedicated locks.

## 1.1.0

The first release with in-app updates. Copies of 1.0.0 have no updater, so
install 1.1.0 by hand once; later versions arrive through the app.

### Added

- **In-app updates** from GitHub Releases ([ADR-0007](docs/adr/0007-update-banner.md)):
  an Update Available row in the sidebar, CloudStream ▸ Check for Updates…,
  and Settings ▸ General ▸ Software Update. Nothing downloads until you choose
  Download. Every update is checked against the release's SHA-256 and its code
  signature (same bundle identifier, exact version, newer, runnable on this
  macOS) before an atomic swap with rollback.
- **Live channels** ([ADR-0022](docs/adr/0022-live-playback.md)): live identity,
  a cached-range timeline, Go Live, bounded reconnects with fresh links and
  live history.
- **Timeline thumbnail previews** while hovering or scrubbing the player
  (can be turned off in Settings ▸ Playback).
- **Library layouts**: By Artwork and Gallery; artwork-shaped cards (2:3, 16:9,
  1:1); card context menus on Home and Library; History grouped by Today and
  Yesterday.
- **Menu bar commands**: Lock CloudStream (⌃⌘L), Reload Page (⌘R), Play,
  Add to/Remove from Favorites (⌘D), Disable All Extensions, Search Other
  Providers.
- **Delete CloudStream** in Settings ▸ General ([ADR-0023](docs/adr/0023-delete-cloudstream.md)):
  removes everything CloudStream keeps on this Mac (library, profiles,
  extensions, settings, caches, logs, Keychain items, Spotlight entries) and
  moves the app to the Trash. It offers a backup first, and asks you to type
  `DELETE` and confirm with your Mac's password or Touch ID. Downloaded videos
  are kept unless you choose otherwise.
- Background release-year lookup for library titles that lack one.
- Profile icon picker and an avatar profile button in the sidebar.

### Changed

- Sidebar redrawn natively with Apple TV proportions and the new colour theme;
  native List selection restored.
- Details hero uses landscape artwork when that is all a title has; the title
  waits briefly for its logo instead of flashing.
- Player: Dolby Vision ranking, one failover for unseekable streams, exact
  audio-track memory, 4K render size.
- Engine & IPC v7: relay call ownership, rolling manifests, fresh links, and
  the provider's session cookies and User-Agent on stream links.
- Downloads: one header row, confirmed Cancel All, fuller row menus.

### Security

- Extension WebKit content is confined to public addresses through its own
  SOCKS5 egress proxy; loopback answers loopback Host names only; local
  artwork, subtitle and connectivity-test hosts are refused (security audit
  2026-11, findings H1, L1, L2).
- The engine and workers also trust the CA roots the Mac's keychain trusts,
  falling back to the JDK roots. Extensions that opt in with `@UnsafeSSL` skip
  verification as on Android; app, repository and DoH traffic stay verified.
- CI third-party actions are pinned to commit SHAs (L3).
- Portable builds use a checksum-pinned, signature-checked Temurin 17 runtime.

### Fixed

- **Extensions built with Jetpack Compose install again.** Their plugin class
  reads the Compose stability field `$stable` of its host superclass, which the
  macOS library never declared, so loading failed with "This extension calls a
  function the Mac version of CloudStream does not provide." The translator
  now reads a missing host `$stable` as 0 (stable).
- **Large extensions no longer run out of memory while installing.** Methods
  dense with try blocks can need over 1 GB to translate. Methods whose
  statements × try blocks would exceed the worker's memory are now stubbed like
  other oversized methods: the extension loads, and only the features that use
  those methods report that they are too large to translate.
- Egress proxy tunnels no longer leak slots when an upstream dies.
- Preparing an update no longer hangs on `hdiutil`'s helper process.
- Duration and progress labels no longer crash on NaN or infinite values.
- Staging folders are cleaned up off the main thread.
- Workers resynchronise on stray stdout instead of exiting.

## 1.0.0

First public release.

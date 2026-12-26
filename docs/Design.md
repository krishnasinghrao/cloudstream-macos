# Design Specification: CloudStream macOS (Apple TV macOS Native Integration)

## 1. Design Vision & Philosophy

**CloudStream macOS** is an end-to-end integration of **CloudStream’s aggregation engine** into the **Apple TV macOS native application design system**. 

Every window, view, component, and interaction strictly adheres to Apple’s **macOS Human Interface Guidelines (HIG)** and mirrors the cinematic ergonomics of the macOS Apple TV app (macOS Sonoma / Sequoia / Tahoe):

* **The Obsidian Dark Canvas (`#111214`):** An ambient, deep dark background where interface chrome dissolves into the background, prioritizing high-resolution widescreen backdrops and poster artwork.
* **Frosted Glass Vibrancy (`.ultraThinMaterial`):** Apple's native `NSVisualEffectView` materials that sample desktop wallpaper and window contents behind the sidebar and player controls.
* **Apple TV Content Hierarchy:** 
  - **16:9 Landscape Cards** for *Continue Watching* and *Episodes* with integrated progress scrubbers and time remaining.
  - **2:3 Portrait Cards** for provider shelves and library browsing with smooth continuous squircle corners (`style: .continuous`).
* **Signature Apple TV Action Pills:** High-contrast solid white primary play buttons (`#FFFFFF` with `#000000` text) paired with frosted translucent secondary capsules.
* **CloudStream Core Fidelity:** 100% functional retention of CloudStream's scraper provider selection, `WatchType` status tracking, mirror/server resolution, and subtitle/audio stream customization.

---

## 2. Window Anatomy & Structural Layout

```
+---------------------------------------------------------------------------------------------------------+
| [●][●][●]                                                                     [Provider: Sample ▾]      |
+-------------------+-------------------------------------------------------------------------------------+
| SIDEBAR (240pt)   | MAIN WORKSPACE CANVAS                                                               |
|                   |                                                                                     |
| 🔍 Search         |  Continue Watching >                                                                |
| 􀎞 Home (Active)   |  +--------------------+  +--------------------+  +--------------------+             |
|                   |  | [16:9 Backdrop] 􀎞  |  | [16:9 Backdrop] 􀎞  |  | [16:9 Backdrop] 􀎞  |             |
| LIBRARY           |  | S1, E2 • Ted Lasso |  | S2, E1 • Silo      |  | 2h 26m • F1 Movie  |             |
| 􀐫 Recently Added  |  | ▶ ───●──── 18m left|  | ▶ ───────● 12m left|  | ▶ ──────── 1h 45m  |             |
| 􀑈 Movies          |  +--------------------+  +--------------------+  +--------------------+             |
| 􀌖 TV Shows        |                                                                                     |
| 􀈂 Downloaded      |  Popular on Sample >                                                                |
|                   |  +--------+  +--------+  +--------+  +--------+  +--------+  +--------+             |
| ----------------- |  | [2:3]  |  | [2:3]  |  | [2:3]  |  | [2:3]  |  | [2:3]  |  | [2:3]  |             |
| 􀣋 Settings        |  | Title  |  | Title  |  | Title  |  | Title  |  | Title  |  | Title  |             |
| 􀀁 Engine: Ready   |  | Comedy |  | Sci-Fi |  | Drama  |  | Action |  | Anime  |  | Horror |             |
+-------------------+-------------------------------------------------------------------------------------+
```

### 2.1 Window Configuration
* **Dimensions:** Default `1280pt × 800pt`, Minimum `1024pt × 640pt`, Fullscreen support (`F` or `Cmd+Ctrl+F`).
* **Titlebar Configuration:**
  - Style: `.windowToolbarStyle(.unified)`
  - Titlebar Background: 100% Transparent (`.titlebarAppearsTransparent(true)`).
  - Leading Chrome: Standard macOS traffic lights (Close, Minimize, Zoom) inset `16pt` horizontally and `16pt` vertically.
  - Trailing Toolbar Accessory: Minimalist glass Provider Switcher dropdown (`[ Provider: Sample ▾ ]`).
* **Window Background:** Deep obsidian neutral `#111214`.

---

## 3. The Apple TV Sidebar Specification

Built as a native SwiftUI `NavigationSplitView` sidebar (`List(selection:)` + `.listStyle(.sidebar)`). The system draws its glass, selection and badges; the app does not paint any of them. It gives the icons their colour (`SidebarLabelStyle`: accent, white on an accent selection, grey in an inactive window): macOS 15 and 27 mix a plain icon with the glass behind it, and macOS 27 was seen to draw nothing when it composites the list by itself first. It is pinned open (`SidebarPin`) with no toggle, 230–300 pt wide. `sidebarColumn()` is the one place that sets it up, with the width as its last modifier: `toolbar(removing:)` around `navigationSplitViewColumnWidth` hides the width from the split view, which then falls back to 140 pt on every layout.

### 3.1 Sidebar Navigation Sections
1. **Top Navigation Group:**
   - **`Search` (`magnifyingglass`):** Instant search destination with keyboard shortcut `Cmd+F` / `Cmd+K`.
   - **`Home` (`house.fill`):** The primary media hub featuring Continue Watching and active provider feeds.
2. **Library Group Header (`LIBRARY`):** `11pt` Bold uppercase, tracking `+0.4pt`, tint `tvTextTertiary`.
3. **Library Navigation Items (Apple TV Standard):**
   - **`Recently Added` (`clock.arrow.circlepath`):** Chronological feed of newly bookmarked and tracked titles.
   - **`Movies` (`film.fill`):** Filtered library view for films.
   - **`TV Shows` (`tv.fill`):** Filtered library view for episodic series.
   - **`Downloaded` (`arrow.down.circle.fill`):** Offline media library and active download queue.
4. **Sidebar Footer:**
   - **`Settings` (`gearshape.fill`):** App preferences, extensions, accounts, and storage.
   - **`Engine Status Indicator`:** Mini glowing dot (`8pt`) `#34C759` (Connected) with label `"Daemon: Ready"`.

### 3.2 Row Selection Styling
* Selection, hover and keyboard focus come from the native sidebar list: rows are `Label`s tagged with their destination, counts are `.badge(_:)`, and ↑/↓ and type-select move the selection.
* Every selection change goes through `WindowSession.navigateTo`, as the Go menu does: pushed details unwind and the library filter clears.

---

## 4. Screen-by-Screen UI Specifications

### 4.1 Home Screen (`Home`)

Few rows, each with a purpose ([ADR-0027](adr/0027-on-device-recommendations.md)). In order:

1. **Hero:** up to five suggestions from the user's library, one at a time, as a backdrop that runs edge to edge, up behind a clear toolbar: no card, corners or border. It takes the artwork's own 16:9 shape at the page's width, is never under 400 pt, and always leaves 130 pt for the next row; where that makes it wider than about 2:1, the picture keeps its shape on the trailing side and melts into a blurred copy of itself. It has the title page's own parts: backdrop or lone poster, logo (at most 300 × 76 pt) or title, facts with the reason after them (on its own line when both don't fit), two lines of plot (at most 420 pt wide), a wide white Play pill (at least 194 pt) and the translucent More pill. A click anywhere else on it opens the title's page. Home's margin is 40 pt, for the hero's text and every row; the arrows stand in the middle of it, half way up. It turns by itself once through, every 9 s, and never while pointed at, in the background, off screen, with VoiceOver or Reduce Motion. Arrows and dots turn it by hand. When Home opens, the hero's place shows a plain surface and the hero fades in once, with its picture and known logo decoded, after 2 s at the latest (`HomeHeroSlot`). White text always stands on a dark surface, also while a picture loads.
2. **Continue Watching:** posters with progress; hidden when nothing is in progress and there are suggestions.
3. **Library row:** a watch status, Favorites or a page, chosen from the menu in its heading. Directly below the hero when nothing is in progress.
4. **Suggestion rows:** at most three (Picked for You and two themes). The same `PosterCard` shelf as every other row (168 pt posters, `.title3` semibold heading). The reason is the subtitle where the heading doesn't already say it.
5. **Discover:** the selected provider's homepage; two shelves and **Show All** when there are suggestions, whole otherwise.

A library with nothing in it shows one hint in place of 2 to 4. The arrangement holds for the day; a title that was turned down, finished or no longer fits its reason leaves it.

**Artwork heroes in light and dark** (`ArtworkHero`, Home and title pages): white text on shaded artwork in both. In dark appearance the artwork dissolves into the page. In light it is shaded the same way and ends in a clean edge, because a fade into a white page leaves white text on white. In full screen, and before macOS 26 in light appearance, the toolbar keeps its background and the hero starts below it. The same holds while the window shows its tab bar, and the screen then has a title too, because the tab takes its name from it.

---

### 4.2 Search & Browse Screen (`Search`)

Directly mirroring the Apple TV Search experience (Screenshot 1):

```
+---------------------------------------------------------------------------------------------------------+
|                                    [ 🔍 Shows, Movies, and More          ]                              |
|                                                                                                         |
| Recently Searched                                                                                 Clear |
| +-------------------------+  +-------------------------+  +-------------------------+                   |
| |[16:9]  Pluribus         |  |[16:9]  F1 The Movie     |  |[16:9]  E.T.             |                   |
| |        TV Show          |  |        Movie            |  |        Movie            |                   |
| +-------------------------+  +-------------------------+  +-------------------------+                   |
|                                                                                                         |
| Browse Categories                                                                                       |
| +--------+  +--------+  +--------+  +--------+  +--------+  +--------+                                  |
| | [2:3]  |  | [2:3]  |  | [2:3]  |  | [2:3]  |  | [2:3]  |  | [2:3]  |                                  |
| | Action |  | Anime  |  | Drama  |  | Sci-Fi |  | Comedy |  | Asian  |                                  |
| | [Grad] |  | [Grad] |  | [Grad] |  | [Grad] |  | [Grad] |  | Drama  |                                  |
| +--------+  +--------+  +--------+  +--------+  +--------+  +--------+                                  |
+---------------------------------------------------------------------------------------------------------+
```

1. **Top Search Capsule:**
   - Centered in the Search view header: `380pt × 34pt`, `cornerRadius: 17pt`.
   - Fill: `Color.white.opacity(0.08)`, stroke: `1pt` `Color.white.opacity(0.12)`.
   - Placeholder: `"Shows, Movies, and More"`.
2. **"Recently Searched" Section (Screenshot 1):**
   - Header with trailing blue `"Clear"` button.
   - Horizontal capsule cards (`220pt × 56pt`):
     - Left: 16:9 preview thumbnail (`cornerRadius: 6pt`).
     - Right: Title (`13pt Bold`) and media type (`11pt Regular tvTextSecondary`).
3. **"Browse Categories" Grid (Screenshot 1):**
   - 2:3 vertical cards with rich, dual-tone blurred ambient gradients.
   - White category title positioned at bottom-left in `16pt Bold` (e.g. *Action*, *Anime*, *Bollywood*, *Sci-Fi*, *Documentaries*).
4. **Live Search Results Grid:**
   - Streams in results progressively across active CloudStream providers.
   - 2:3 poster cards with provider origin pill in top corner.

---

### 4.3 Media Details View (The Apple TV Hero Layout)

When any title is selected, it presents a cinematic full-window view (replacing `ResultFragment`):

```
+---------------------------------------------------------------------------------------------------------+
| [← Back]                                                            [􀈂 Share] [􀉣 Open in Browser]      |
|                                                                                                         |
|  Ted Lasso                                                                                              |
|  2020 • TV-MA • 3 Seasons • 4K • HDR • 8.8/10 IMDb • Comedy, Drama • Provider: Sample                   |
|                                                                                                         |
|  [ ▶ Play S1, E1 ]   [ 􀈑 In Library ▾ ]   [ 􀈂 Download Season ]   [ 􀍠 Server: Mirror 1 ▾ ]              |
|                                                                                                         |
|  American college football coach Ted Lasso heads to London to manage AFC Richmond, a struggling        |
|  English Premier League soccer team...                                                                  |
|                                                                                                         |
| ------------------------------------------------------------------------------------------------------- |
|  Episodes                             [ Season 1 ▾ ] [ Dub / Sub: Subbed ▾ ]  [ Sort: 1-N ▾ ]          |
|                                                                                                         |
|  +--------------------+  Episode 1: Pilot                                                [ ▶ Play ]     |
|  | [16:9 Thumbnail]   |  Ted Lasso, a small-time American football coach, is hired to   [ 􀈂 1080p ▾ ]  |
|  | 30m • Watched      |  coach a professional soccer team in England...                 [ 􀍠 Mirror ▾ ] |
|  +--------------------+                                                                                 |
+---------------------------------------------------------------------------------------------------------+
```

#### The Apple TV Action Bar:
1. **Primary Play Pill (Apple TV Signature):**
   - Solid pure white capsule: `Color.white`.
   - Text & Icon: Solid black `#000000` in `SF Pro Text 14pt Semibold`.
   - Label: `"▶ Play S1, E1"` or `"▶ Resume"`.
   - Hover: `scaleEffect(1.03)` with bright specular glow.
2. **Library Status Capsule (`WatchType` Dropdown):**
   - Frosted translucent capsule: `Color.white.opacity(0.12)`.
   - Text & Icon: Pure white `#FFFFFF`.
   - Label: Displays current status (`"􀈑 Watching ▾"`, `"􀈑 Plan to Watch ▾"`, etc.).
   - Click opens Apple-style menu with the 5 CloudStream `WatchType` states.
3. **Download Season Capsule:**
   - Frosted translucent capsule with `arrow.down.circle.fill`.
4. **Mirror / Source Selector:**
   - Lets user switch between video hosts before playback.
5. **Episodes Shelf / List:**
   - Horizontal season picker tabs: `[ Season 1 ] [ Season 2 ] [ Season 3 ]`.
   - 16:9 widescreen episode cards with thumbnail, progress indicator, episode title, runtime, synopsis, and quick Play/Download actions.

---

### 4.4 Video Player Viewport (`libmpv` in Apple TV Player Skin)

Full-window video playback powered by `CAMetalLayer` with Apple TV’s signature floating glass HUD:

```
+---------------------------------------------------------------------------------------------------------+
| [← Back]  Ted Lasso — S1:E4 "The Anchor"                                                                |
|                                                                                                         |
|                                      [VIDEO PLAYBACK CANVAS]                                            |
|                                                                                                         |
|                                                                                                         |
|                     +-------------------------------------------------------------+                     |
|                     | [ 􀊉 10 ]     [  ▶ / ⏸  ]     [ 􀊈 10 ]                       |                     |
|                     | 08:42 ───────────────●──────────────────────────── -21:18   |                     |
|                     | [􀑈 Next Ep] [􀊂 Subtitles ▾] [􀊠 Audio ▾] [􀍠 1080p ▾] [􀑊 PiP]|                     |
|                     +-------------------------------------------------------------+                     |
+---------------------------------------------------------------------------------------------------------+
```

* **Floating Glass Capsule HUD:** Centered `32pt` above the bottom edge (`640pt × 68pt`, `.ultraThinMaterial`, `cornerRadius: 34pt`).
* **Transport Controls:**
  - `gobackward.10` (Rewind 10s)
  - Circular Play/Pause button (`play.fill` / `pause.fill`)
  - `goforward.10` (Fast forward 10s)
* **High-Precision Scrubber Bar:** Native Apple TV slider with elapsed time (`08:42`) and remaining time (`-21:18`).
* **CloudStream Popover Menus:**
  - **Subtitles (`captions.bubble.fill`):** Track selector (.srt, .vtt), subtitle delay offset (`-2.5s` to `+2.5s`), font size, color, background outline.
  - **Audio (`speaker.wave.2.fill`):** Track selector (stereo, 5.1 surround).
  - **Server / Quality (`slider.horizontal.3`):** Switch hosters or stream qualities (4K, 1080p, 720p).
  - **Next Episode (`forward.end.fill`):** Quick jump to next episode.
  - **Picture-in-Picture (`pip.fill`):** Native macOS PiP window.

---

### 4.5 Library Screen (`Library`)

Organizes the user's saved titles with CloudStream's `WatchType` filter tabs:

* **Top Filter Capsule Bar:**
  - `[ All (42) ] [ Watching (8) ] [ Plan to Watch (16) ] [ Completed (14) ] [ On Hold (3) ] [ Dropped (1) ]`
  - Pill-style segmented control in `.ultraThinMaterial`.
* **Grid Layout:** 2:3 portrait cards in a responsive macOS grid (4 to 6 columns).
* **Card Details:** Poster artwork, episode progress badge (e.g. `"S2 • E6 / 10"`), and subtle status pill.

---

### 4.6 Downloaded Screen (`Downloads`)

* **Segmented Control:** `[ Downloaded Titles (12) ]  [ Active Queue (2) ]`
* **Active Queue View:**
  - Table showing Thumbnail, Title, Speed (`"16.2 MB/s"`), Progress Bar (`64%`), ETA (`"1m 20s"`).
  - Actions: Pause, Resume, Cancel, Reveal in Finder (`folder.fill`).
* **Storage Footprint Bar:** Native storage gauge displaying Free Space vs. CloudStream Offline Media.

---

## 5. Color Tokens & Materials (Apple TV Design System)

```swift
extension Color {
    // Canvas & Dark Obsidian Surfaces
    static let tvCanvas = Color(red: 0.067, green: 0.071, blue: 0.078)      // #111214
    static let tvSurfaceDark = Color(red: 0.094, green: 0.102, blue: 0.110)  // #181A1C
    static let tvCardSurface = Color(red: 0.133, green: 0.141, blue: 0.153)  // #222427
    
    // Apple Blue & Primary Action
    static let tvAccentBlue = Color(red: 0.039, green: 0.518, blue: 1.000)   // #0A84FF
    static let tvActionWhite = Color.white                                   // #FFFFFF
    static let tvActionBlack = Color.black                                   // #000000
    
    // Text Hierarchy
    static let tvTextPrimary = Color.white                                   // #FFFFFF
    static let tvTextSecondary = Color(red: 0.627, green: 0.627, blue: 0.647) // #A0A0A5
    static let tvTextTertiary = Color(red: 0.447, green: 0.447, blue: 0.471)  // #727278
    
    // Glass & Specular Overlays
    static let tvGlassPill = Color.white.opacity(0.12)
    static let tvGlassBorder = Color.white.opacity(0.14)
    static let tvSpecularGlow = Color.white.opacity(0.16)
}
```

---

## 6. Keyboard Shortcuts Matrix

| Action | Primary Shortcut | Secondary Shortcut |
| :--- | :--- | :--- |
| **Play / Pause** | `Space` | `K` |
| **Seek -10s / +10s** | `Left Arrow` / `Right Arrow` | `J` / `L` |
| **Next Episode** | `Shift + N` | — |
| **Toggle Fullscreen** | `F` | `Cmd + Ctrl + F` |
| **Mute / Unmute** | `M` | `Cmd + Down Arrow` |
| **Subtitles Menu** | `S` | — |
| **Audio Track Menu** | `A` | — |
| **Focus Search** | `Cmd + F` | `Cmd + K` |
| **Bookmark / Watch Status** | `Cmd + B` | — |
| **Close / Back** | `Esc` | `Cmd + W` |

---

## 7. Modern SwiftUI 6 Primitives (macOS 15+ Sequoia)

This project leverages Apple’s latest SwiftUI capabilities to achieve flawless desktop ergonomics:

### 7.1 Unclipped Fluid Shelves (`.scrollClipDisabled`)
To ensure that card hover scaling (`1.04x`) never clips against the top or bottom of the horizontal scroll viewport:
```swift
ScrollView(.horizontal, showsIndicators: false) {
    LazyHStack(spacing: 16) {
        ForEach(continueWatchingItems) { item in
            ContinueWatchingCard(item: item)
        }
    }
    .padding(.horizontal, 24)
}
.scrollTargetBehavior(.viewAligned)
.scrollClipDisabled() // Allows squircle cards to pop gracefully on hover
```

### 7.2 Ambient Atmosphere with `MeshGradient`
The "Browse Categories" grid tiles utilize Apple's native `MeshGradient` for ultra-smooth multi-point ambient backdrops:
```swift
struct AmbientCategoryCard: View {
    let title: String
    
    var body: some View {
        ZStack(alignment: .bottomLeading) {
            MeshGradient(
                width: 3, height: 3,
                points: [
                    [0.0, 0.0], [0.5, 0.0], [1.0, 0.0],
                    [0.0, 0.5], [0.5, 0.5], [1.0, 0.5],
                    [0.0, 1.0], [0.5, 1.0], [1.0, 1.0]
                ],
                colors: [
                    .purple, .indigo, .blue,
                    .blue.opacity(0.8), .indigo, .purple.opacity(0.6),
                    .black, .indigo.opacity(0.4), .blue
                ]
            )
            .clipShape(.rect(cornerRadius: 14, style: .continuous))
            
            Text(title)
                .font(.system(size: 16, weight: .bold))
                .foregroundStyle(.white)
                .padding(14)
        }
        .frame(width: 160, height: 240)
    }
}
```

### 7.3 Native Micro-Interactions (`.symbolEffect`)
Interactive buttons use SF Symbols animation effects:
```swift
Button(action: togglePlay) {
    Image(systemName: isPlaying ? "pause.fill" : "play.fill")
        .symbolEffect(.bounce, value: isPlaying)
}
.buttonStyle(.plain)
```
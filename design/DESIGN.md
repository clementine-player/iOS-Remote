# Clementine Remote for iOS: design

Clementine Remote for iOS controls the Clementine music player on a computer, over the local
network. It does everything the Android app ([Clementine-Android]) does, laid out as the Android
redesign has it (the "Clementine Remote redesign" canvas), in Clementine's design system, drawn with
iOS's own controls and patterns.

[Clementine-Android]: https://github.com/clementine-player/Android-Remote

- **Platform:** iOS 26 and later, iPhone and iPad, with an Apple Watch app (watchOS 26 and later).
  Swift 6, SwiftUI, Observation.
- **Look:** Clementine's colours (orange and plum, with Material 3 roles generated from them), light
  and dark following the system, or as chosen in Settings. SF Pro type at the design system's
  sizes. SF Symbols, with the Android app's own player glyphs where SF Symbols has no match.

## Contents

1. [Screens and navigation](#screens-and-navigation)
2. [Screen by screen](#screen-by-screen)
3. [Visual language](#visual-language)
4. [Behaviour](#behaviour)
5. [Architecture](#architecture)
6. [Platform differences from Android](#platform-differences-from-android)
7. [Settings](#settings)

## Screens and navigation

```
                    ┌──────────────┐
  launch ─────────▶ │   Connect    │  (shown whenever not connected)
                    └──────┬───────┘
                           │ connected
                           ▼
 ┌──────────────────────────────────────────────────────────────┐
 │ TabView                                                      │
 │  Queue │ Library │ Internet │ Search │ Downloads             │
 │                                                              │
 │  every tab: toolbar ConnectionChip ──▶ Connection sheet      │
 │                                          ├─ Settings (push)  │
 │                                          └─ Disconnect       │
 │                                                              │
 │  tabViewBottomAccessory: MiniPlayer ──▶ Player (full screen) │
 │                                          └─ Details / Lyrics │
 │                                             sheet            │
 └──────────────────────────────────────────────────────────────┘
```

In testing builds, Downloads is On this phone, which the app also shows without connecting (see
[On this phone](#on-this-phone-tab-5-testing-builds)).

| Android (today) | Redesign | iOS |
|---|---|---|
| Drawer: Search, Player, Playlists, Library, Downloads, Settings, Quit | Bottom navigation: Queue, Library, Internet, Search, Downloads | `TabView` with five `Tab`s (Internet only when Clementine can be browsed) |
| Player tab with pages Player, Song details, Clementine | Mini player above the navigation, full-screen player sheet | `.tabViewBottomAccessory` mini player; `.fullScreenCover` player with a zoom transition from it |
| Song details page | Details and lyrics bottom sheet | `.sheet` with medium and large detents; Details / Lyrics segmented control |
| Connection page, Settings and Quit in the drawer | Connection chip at the top right, opening the connection sheet; on iPad, beside the tabs, only its icon | Toolbar button on every tab root; `.sheet` |
| Playlist spinner | Large app bar with the playlist name, chips to switch playlists | Large navigation title, horizontally scrolling chips |
| Library with its own back handling | Drill down with back navigation | `NavigationStack` pushes |
| Contextual action bar for multiple selection | Selection bar | `List` edit mode, actions in the bottom toolbar, which takes the place of the tab bar and mini player |
| Toasts | Toasts | A small capsule toast at the top of the screen, also posted as a VoiceOver announcement |
| Menu items in the app bar | Overflow menu | Toolbar `Menu` (ellipsis) |

On iPad, and in landscape on large iPhones, the tab view becomes a sidebar-adaptable tab view, the
player lays the artwork beside the song, and sheets are presented as forms.

On a foldable (iPhone Duo) half-open like a book or set down like a laptop, the player and the
Connect screen lay out on either side of the fold, so nothing sits across it (see each screen).
The fold is the `.division` reserved region (`GeometryProxy.reservedRegions`, iOS 27.1), active
regions only; open flat or closed there's none, and they look as on any other phone. A pane in
Split View that the fold doesn't cross has no fold either.

## Screen by screen

### Connect

Shown at launch and whenever the app is not connected. From the redesign's Connect board.

- **Hero:** the brand gradient (plum → orange, left to right) behind the Clementine mark (capped at
  120 pt in portrait, down to 96 pt on short screens; up to 168 pt in landscape and folded layouts)
  and "Clementine Remote" in 36 pt bold white. A settings button (gear, white) at the top right.
  The gradient runs under the status bar.
- **On your network:** the main section on the page. A 22 pt bold heading with a refresh button
  ("Search again"). Below it a rounded (20 pt) card (`surface-container` in light,
  `surface-container-high` in dark) with one large row per Clementine found by Bonjour
  (`_clementine._tcp`): a 48 pt `primary-container` circle with a computer glyph in
  `on-primary-container`, the service name (18 pt semibold), a detail line (14 pt: a `primary` lock
  and "Paired · 192.168.1.20" when paired, or just "192.168.1.20", adding " · port N" when the port
  isn't 5500), and a trailing chevron. Paired status matches the server's Zeroconf `sid` tag
  against paired server ids, falling back to address and port only when no tag is published.
  While none are found: a `primary` spinner, "Looking for Clementine…" and help text. When Local
  Network access is refused: a `primary` crossed-out Wi-Fi glyph, "Local Network is off", help
  text, and a filled **Open Settings** button.
- **Not listed?:** a quieter 14 pt medium heading over a 12 pt `surface-container-low` card with
  two matching small rows (40 pt `secondary-container` circle, 16 pt title, 14 pt detail, chevron):
  - **Scan the code** ("Shown on your computer"): opens the full-screen camera scanner.
  - **Enter the address** ("Such as 192.168.1.20"): opens the **Enter the address** bottom sheet
    with Cancel, a 24 pt bold title, a focused URL address field (prefilled with the last address,
    Go key), a full-width filled **Connect** button, and a **Used before** card of up to 5 earlier
    addresses (filtered as you type, without hiding a prefilled address before editing).
- **While connecting or pairing:** progress shows directly on the row of the computer concerned
  (matched by address and port, or a temporary row at the top of the card if it isn't listed yet,
  merged without duplicates once discovery finds it). Its detail line becomes "Connecting…",
  "Downloading data…" or "Pairing…", and its chevron is replaced by a `primary` spinner and a
  separate **Cancel** text button. Other rows and the refresh button are disabled at 45% opacity;
  Settings and "On this phone" stay enabled and undimmed.
- **Pair with *name* sheet:** a bottom sheet with Cancel, "Pair with *name*" (or "Pair with *name*
  again"), instructions ("Open Tools → Preferences → Network Remote on that computer, and look
  under Pair a device.", preceded by "Clementine on *name* only connects to paired devices." when
  opened because Clementine refused an unpaired device), and a card with **Scan the code** and
  **Type the words** (which opens the eight-word entry sheet). Opened directly when Clementine only
  allows paired devices, from **Pair again** in the "identity has changed" and "Removed from…"
  security alerts, and from **Pair** in the connection sheet. Cancelling the camera or word sheet
  returns to this chooser when opened from it.
- **Footer:** "Needs Clementine 1.3 or later, with Tools → Preferences → Network Remote turned on."
- **Alerts:** the auth code prompt (numeric field; an invalid code keeps it open), couldn't connect
  (with the reason: not on Wi-Fi, not a private address, Local Network off, or check the address),
  Clementine too old, scanned pairing code confirmation ("Pair with Clementine at …?" / "Replace
  this device's pairing…?" with Cancel default), and the "identity has changed" and "Removed from…"
  security warnings.
- Landscape: the hero fills the left half, the rest scrolls on the right.
- Half-open like a book (a vertical fold): the hero fills the leading side of the fold, the rest
  scrolls on the trailing side.
- Set down like a laptop (a horizontal fold): the hero fills the space above the fold, with the
  mark as large as fits there (48 to 168 pt); the rest scrolls below it.

### Queue (tab 1)

From the Queue board. The playlists Clementine has open.

- Large title: the playlist's name. Subtitle: "13 songs · 50 min" (`… h … min` above an hour).
- Toolbar: ConnectionChip, and a menu with New playlist, Download playlist, Close playlist, Clear
  playlist (asks first).
- `.searchable` filters the playlist by title, artist and album.
- Chips, one per playlist, then a "+" chip for a new playlist. The selected chip is filled
  `secondary-container` with a check.
- New playlist asks for a name; Clementine creates the playlist, and the queue shows it.
- Rows (media list items): a 48 pt rounded (8 pt) `surface-container-highest` tile with a note glyph,
  the title (one line), "artist · album", and the length at the end. The song playing has an
  equaliser glyph and its title in `primary`, medium weight.
- Tap plays the song (and makes its playlist the active one). Swipe to remove. "Select" enters edit
  mode: Play, Download, Remove in the bottom toolbar.
- While Clementine sends the playlists' songs, a determinate progress bar at the top.
- Opening the queue, or changing song, scrolls the playing song into view, three rows down.
- Empty: a note glyph and "This playlist is empty".

### Player (full screen)

From the Now playing board. Opened from the mini player; swipe down or the chevron to close.

- Top row: chevron-down (close), "Playing from" / the playlist's name, centred, and a menu (Stop,
  Download…).
- Artwork: square, full width with 24 pt gutters, 28 pt corners, on `surface-container-highest`.
  A song without a cover shows a `music.note` in `on-surface-variant`, 40% of the size, as the
  Android remote does; with nothing playing, the Clementine mark inset 32 pt. Tapping it shows the
  lyrics. Covers crossfade over 0.75 s.
- Song info, start-aligned: title (28 pt), artist in `primary` (16 pt medium), album in
  `on-surface-variant`, then "genre · year". One line each. A Love button (heart) beside it when
  Last.fm buttons are on.
- Seek bar: the position follows the finger while dragging and is sent on release. Times below
  (`m:ss`, monospaced digits); "Stream" before the position for streams; the length is hidden and
  the bar disabled when the length is unknown. Always left to right.
- Transport: shuffle · previous · play/pause · next · repeat, spaced evenly, always left to right.
  - Play/pause: 96 × 72 pt, `primary-container` fill, 36 pt `on-primary-container` glyph, 28 pt
    corners tightening to 16 pt while pressed. Long press: "Stop after this song".
  - Previous and next: 56 pt targets, 32 pt glyphs.
  - Shuffle and repeat: 48 pt, `on-surface-variant` when off, `primary` when on; each tap moves to
    the next mode and a toast names it ("Shuffle albums", "Repeat track"). Repeat track uses the
    repeat-one glyph.
- Volume: Clementine's volume (not the phone's) between speaker glyphs. The phone's volume buttons
  move it too. While Clementine plays on this phone, it's the phone's volume (an `MPVolumeView`),
  and the buttons change the phone's volume as usual.
- Bottom row: Lyrics and details, Queue (closes the player and shows the Queue tab), the output
  button when Clementine can play elsewhere (see [Remote streaming](#remote-streaming)), Download.
- Download asks what to download: this song, its album, or the playlist. Streams can't be
  downloaded.
- Landscape and iPad: artwork on the left; song, seek bar and controls beside it.
- Half-open like a book (a vertical fold): the artwork on the leading side of the fold; the top
  row, song, seek bar, controls, volume and bottom row on the trailing side.
- Set down like a laptop (a horizontal fold): the top row at the top, the artwork between it and
  the fold, and everything else below the fold, scrolling if it doesn't fit.
- Landscape (and on iPad, or a foldable open flat): the artwork is as large as the height allows,
  as long as the song and controls keep a column at least 360 pt wide; the row is centred
  vertically.

### Details and lyrics sheet

From the Song details sheet board. Medium and large detents, grabber, 28 pt corners.

- Header: title (22 pt), "artist · album".
- Segmented control: Details / Lyrics.
- Details: rows of label (96 pt column, `on-surface-variant`) and value, with hairline separators:
  Album, Genre, Year, Track, Disc, Length, Play count, Size, File. Empty values are left out.
  Tapping the cover thumbnail shows the cover full size.
- Rating: five stars in `primary`, filled, half or empty from Clementine's rating. Tapping star *n*
  rates the song *n* stars and shows "Rated *n* stars". When Last.fm buttons are on: Love.
- Lyrics: asks Clementine for them the first time, with a spinner; shows the longest lyrics any
  provider found, with the provider's name, or "No lyrics found".

### Library (tab 2)

From the Library and Album boards. Clementine's library, copied to the phone.

- Large title "Library", subtitle "*n* items". Toolbar: ConnectionChip; a menu with Grouping (the
  seven groupings), Sort (ascending / descending) and Update library.
- `.searchable` (at the top level) searches the whole library as you type, matching as the
  Search tab does, and shows the results as it does, in sections (see Search). An artist or album
  found opens to its songs, with Play, Add to playlist and Download.
- Rows: artists (round `secondary-container` tile with their photo from Clementine when available,
  falling back to a person glyph), albums and years (disc glyph), genres (note glyph), each with
  "*n* items"; songs as media rows with "artist / album". The song playing is marked as in the
  queue, here and in search results. Clementine sends the images of visible artists (and the next
  few) first, then gently fills the rest of the library in the background when idle, keeping them
  cached on the phone. From a Clementine too old for that, artists show the person glyph.
- Tapping a group pushes the level below. Its header: title, "*n* items", and **Play** (filled),
  **Add to playlist** (tonal) and **Download** (tonal, its icon only) buttons for everything in it.
- Tapping a song does what **When I tap a song** in Settings says:
  - **Play from here** (the default): plays the song and those after it in the list, on a playlist
    of the phone's own, replacing what was on it. The playlist is called "Phone", and is created
    the first time, or again once it's closed. The app remembers each Clementine's by its id and
    name, and empties no other: a closed playlist's id can be given to the next one created, and
    another phone's may have the same name. A Clementine before 1.4 can't create one, so the songs
    go on the playlist playing.
  - **Play from here in the current playlist**: adds the song and those after it to the playlist
    playing, and plays it.
  - **Add to the current playlist**: adds the song to the playlist playing, and plays it if
    Clementine isn't playing, as double-clicking a song in Clementine does by default.
- **Play** plays everything in the group from the first song: on the phone's playlist, or added to
  the playlist playing when the setting is one of the two that use it.
- An artist is the last level: opening one shows all their songs on one page, under a header for
  each of the level between, their albums (or years, grouped by Artist / Year). The songs are
  compact, so a long album fits on the screen: rows 40 pt high that touch, titles in 14 pt, a
  track number (or a small note) in place of the tile, and a second line only for what the headers
  don't say: another artist on the album, or a year's songs' albums. An album's header has its cover
  (48 pt), and no placeholder without one. Clementine sends the covers of the albums on screen, and
  of the few below, and the phone keeps them to show at once the next time. From a Clementine too
  old for that, only albums with songs on the phone, downloaded or kept, have one. A header stays
  at the top while its songs scroll, and its menu has what the album's own page would: the ways to add it, **Download** and **Keep on
  this phone**. In select mode it selects all its songs. Various artists still opens to its albums:
  they have little to do with each other, and there can be very many. Genres and albums open level
  by level.
- **Add to playlist** adds to the playlist playing when tapped. Touched and held, it's a menu of
  every playlist, the one playing first, and **New playlist…**, which asks for a name, creates
  the playlist and adds to it. Search's Add to playlist works the same way.
- Select mode: Add to playlist, Download.
- Opening the tab downloads the library if it isn't on the phone, and otherwise once each time the
  app connects, to keep it up to date. Pull to refresh downloads it again.
- While downloading: a determinate bar and "Downloading the library…", then an indeterminate bar and
  "Preparing the library…". The library already on the phone, if any, can be browsed meanwhile.
- If downloading fails with no library on the phone: a disc glyph, "Couldn't download the library",
  why, and "Pull down to try again." Opening the tab again tries again too. With a library on the
  phone, a toast says so instead.
- The library is kept per Clementine: connecting to another Clementine deletes it.

### Internet (tab 3)

Clementine's internet services, browsed as its Internet sidebar shows them. Only there when the
Clementine connected to can be browsed (1.4.1-242 or later); the Android remote has the same screens.

- Large title "Internet": the services (SomaFM, Radio Browser, Jamendo, Subsonic, Plex, your radio
  streams…), each with its own icon on a round `secondary-container` tile. Toolbar: ConnectionChip.
- Tapping a node with children pushes the level below, titled with it. Rows have the node's title,
  and its subtitle (a track's artist) as the second line; nodes without their own icon have one for
  their kind (see Icons).
- Tapping a track or stream plays it if Clementine isn't playing, or else adds it to the playlist,
  as tapping a song in the library does. Touched and held, anything that can go on the playlist
  (albums and playlists too) has **Play now**, **Play next**, **Add to playlist** and **Replace
  playlist**. An opened node that can go on the playlist has a header: its title, "*n* items", and
  **Play** (filled) and **Add to playlist** buttons.
- "Loading…" with a spinner until the first answer, or while a service is still loading with
  nothing to show; an indeterminate bar at the top while it loads more. A service that has to be
  set up first: "Set up in Clementine", with Clementine's message saying where. An empty node:
  "Nothing here". Pull to refresh asks again.
- After adding: "Added to the playlist", or "Playing next"; nothing for Play now and Replace
  playlist, which the player shows. "Clementine can't add that to the playlist" and "That's no
  longer in Clementine" when it didn't work.

### Search (tab 4)

From the Search board. Searches everything Clementine can search (library and internet services).

- A search field at the top (`.searchable`, always shown), "Search Clementine". Submitting sends the
  search; a progress bar and "Searching for “…”" until Clementine finishes.
- Results are in sections by what matched, as music apps show them, filling in as providers
  answer. The Library tab's search shows the library's results the same way. Clementine doesn't say why a song matched, so the app works it out as Clementine's
  library search matches: each word must start a word of some field (ignoring case and accents).
  - **Top Result:** the best match, if an artist, album, song or station matched on its own:
    exactly, then by its start, then by its words. As good, an artist beats an album beats a song.
    Its second line says what it is ("Song · Radiohead").
  - **Songs:** titles that matched, or title, artist and album between them ("beatles help").
  - **Artists:** album artists (else artists) that matched; "*n* albums".
  - **Albums:** album names that matched, or name and artist between them, so an artist's albums
    are listed too; each with its artist.
  - **Stations:** internet radio (results that aren't files and have no album), with the provider's icon.
  - **Other matches:** songs that matched some other way, such as by genre, so none is lost.
- The first four of each section, the best first, with **See All** for the rest. Tapping a song or
  station does what When I tap a song says (see Library), but with that one only, as the matches
  after it have nothing to do with it. An artist opens to their songs under their albums, and an
  album to its songs, with Play, Add to playlist and select mode as in the library; there, a song plays with those
  after it. See All has select mode too.
- "No results" and a first-run "Search your library and Clementine's internet services" message.

### Downloads (tab 5)

From the Downloads board.

- Large title "Downloads", subtitle "*x* free on this phone".
- **Downloading:** a row per job ("Album Suite bergamasque", "(2/4) Claude Debussy - Prélude" or
  "Transcoding (1/3)"), with a thin progress bar and "3.2 MiB / 18 MiB (1.1 MiB/s)". Cancel button.
- **Finished:** finished jobs, with their result ("Download complete", "Canceled",
  "Insufficient space", …). Tapping one lists its songs; tapping a song plays it in the app. Swipe to
  remove from the list (the files stay).
- When downloads only run on Wi-Fi, a card says so with a **Change** button to the setting.
- **On this phone:** every song saved in the downloads folder, downloaded now or before, by folder
  and file name (so by artist and album, with the folder settings' defaults). Each is named after
  its file, with its folders as the second line: reading the tags would mean opening every file.
  Tapping one plays it in the app. Read when the tab shows, when the app comes back to the front,
  and each time a download finishes.
- With nothing downloading, downloaded or on the phone: "No downloads", and where to download from.
- Files are saved in the app's Documents folder under `Clementine/`, visible in the Files app.

### On this phone (tab 5, testing builds)

From the "On this phone (offline playback)" canvas. In debug and TestFlight builds
(`TestingFeatures.enabled`), the Downloads tab becomes On this phone: music kept on the phone, kept
up to date from Clementine, and played on the phone when Clementine isn't there. The Android remote
has the same screens and wording.

- Large title "On this phone", subtitle the space used ("6.2 GB of 8 GB · 41 GB free") or, while
  syncing, "Syncing · *n* songs to go". Toolbar: ConnectionChip, an add button (Keep on this phone)
  and a menu. The tab keeps its place and its `arrow.down.circle` icon.
- **Banner**, while Clementine can't be reached: a `surface-container-high` card with the computer
  glyph, "Clementine isn't reachable", "Playing what's on this phone", and **Connect**.
- **Browse:** the songs on the phone, navigated as the Library is: artists, then their songs
  under their albums, with the same rows, headers and "*n* items" counts, and **Play** and
  **Shuffle** for the artist and in each album's menu. Songs without tags take their artist and album from
  their folders (`Artist/Album/`).
- **Syncing:** a row per rule with work to do. While it runs: "12 of 40 songs · 180 MB of 310 MB",
  a progress bar, and pause and stop buttons (swipe actions too). Queued: "Next · 6 songs, 48 MB".
  A row never just says it's waiting: it gives the reason, then what's left, and a button when one
  fixes it: "Waiting for Wi‑Fi", "Waiting to charge", "Waiting for Clementine", "Over your 8 GB
  budget · needs 1.1 GB" (**Change**), "Downloads are off in Clementine", "Plex needs setting up on
  the computer". Songs that failed are counted under their rule with the reason ("Plex won't let
  this song be downloaded").
- **Kept on this phone:** one row per rule: what it keeps, how it's updated ("Every week", "Every
  time you connect", "After listening", "Kept as it is") and its size or when it last synced.
  Tapping one pushes its songs, in order, with Play and Shuffle, and a menu: Sync now, Change how it
  syncs…, Remove from this phone… (asks first: its songs go unless something else kept has them).
  Songs not on the phone yet are dimmed, with why. Songs downloaded before syncing existed are one
  row, "Earlier downloads", kept as they are.
- **Storage:** a bar of the space used, "6.2 GB used of 8 GB · 41 GB free on this phone", and
  **Change**, which opens the setting.
- **Empty:** a phone glyph, "Nothing on this phone yet", "Keep music on this phone to play it when
  Clementine isn't around. It stays up to date by itself.", then suggestions with **Keep** buttons:
  Added in the last 30 days, the playlist playing, the most played albums.
- **Keep on this phone** (in the menus that offer Download: songs, albums, artists, playlists,
  smart playlists, Internet folders, and the add button): a `.sheet` with medium and large detents,
  a `Form`: what's kept, **Update it** (Never: keep the songs it has now; Every time I connect;
  Every day; Every week; After I've listened: when 80% of it has played on this phone), **Keep at
  most** (All of it, a number of songs, a size), Quality (as in Settings unless changed), then "About
  40 songs, 310 MB. 1.8 GB left of your 8 GB." and **Keep on this phone**.
- A first sync over 500 MB asks first ("Sync 1.2 GB now?": Not now, Sync). One that doesn't fit
  says "Not enough room", with Cancel, Keep fewer songs and Change budget. Both are `.alert`s.
- When Clementine has downloads turned off, or can't sync, every Keep on this phone action is
  hidden; what's kept stays playable.
- Synced files go to `Documents/Clementine/Synced/`, visible in the Files app.

### Playing on the phone (testing builds)

The app plays from one of two places: Clementine, or this phone.

- Playing anything from On this phone plays it on the phone, with its own queue. The Queue tab
  shows the queue of wherever the app plays from: on the phone, the songs started there, with Up
  next.
- The player's top row names where it plays from: "On this phone" in `primary` with the `iphone`
  glyph, over what's playing ("Newest tracks"); or "Clementine on studio-pc" over the playlist.
  Tapping it opens **Play from**. On the phone the player has no Love, output, Download, Stop after
  this song, or lyrics, and the volume is the phone's (`MPVolumeView`).
- The mini player shows the `iphone` button where the output button sits while it plays on the
  phone; tapping it opens Play from.
- **Play from:** a `.sheet` at the medium detent: "Clementine on studio-pc" (with its state:
  "Paused · Clair de lune", or "Isn't reachable") and "On this phone" ("Playing · So What"), a check
  on the current one, and "Switching pauses the one you leave." Switching doesn't start the other.
- While Clementine can't be reached, the Library still browses its copy on the phone: songs kept on
  the phone play there; the rest are dimmed, "Needs Clementine". Search and Internet show the
  banner with Connect.
- Lock screen: Now Playing and the remote commands, as when Clementine plays here (see
  [Remote streaming](#remote-streaming)): title, "artist — album", cover and position. No Live
  Activity.
- **Getting there without Clementine:** if Clementine can't be reached at launch and the phone has
  music on it, the app opens to On this phone with the banner. On the Connect screen, with music on
  the phone, an "Or play what's on this phone" section under "Not listed?" has one small row, "On
  this phone" ("117 songs"; while connecting, "Stops connecting · 117 songs"); tapping it opens On
  this phone without connecting. The "Could not reach host" alert gets a **Play on this phone**
  button. A Home Screen quick action, **Play on this phone**, opens On this phone without
  connecting automatically.

### Connection sheet

From the Connection sheet board. Opened from the ConnectionChip.

- A 56 pt round tile with the computer glyph, "Clementine on *host*", and "Connected" in `primary`
  with a check.
- Whether the connection is encrypted, in its own section: `lock.fill` in `primary`, **Encrypted**
  and "Paired with *host*. Nothing else on your network can read or change what's sent." The
  ConnectionChip shows a small `lock.fill` after the host's name too. The section also says when it
  isn't: `lock.open`, **Not encrypted**, and
  either a **Pair** button (Clementine offers encryption: disconnects and opens the pairing sheet
  for that Clementine) or a line asking to update Clementine. The same in the Android client.
- Facts: Address ("192.168.1.20 · port 5500"), Clementine version, Connected for (hh:mm:ss, live),
  Data (sent / received and the average rate, live).
- Actions: Settings, Disconnect (disconnects and shows Connect).

### Mini player

`.tabViewBottomAccessory`, shown while connected. Title and artist, a small cover (8 pt corners), the
output button when Clementine can play elsewhere, a small play/pause and next. The small cover
shows a music note for a song without one, as the player does. A thin `primary` progress line when the accessory is expanded. Tapping it
opens the player. With nothing playing it reads "No song playing".

### Settings

A grouped `Form`, pushed from the Connection sheet or opened from the Connect screen. See
[Settings](#settings).

## Visual language

The tokens are the design system's (`Clementine` design system, `tokens.json`), identical to
`ClementineTheme.kt` on Android. They live in the asset catalogue as named colours with light and
dark appearances, and are reached through `Color.clementine.*`.

### Colour

| Role | Light | Dark | Used for |
|---|---|---|---|
| `clementine-orange` | #db6835 | same | identity: the gradient, the mark |
| `clementine-orange-ui` | #c05422 | same | fills that carry white text |
| `clementine-plum` | #af597d | same | the gradient's start |
| `primary` | #9f3c09 | #ffb598 | accents: artist line, active toggles, seek bar, tint |
| `on-primary` | #ffffff | #591c00 | text on `primary` |
| `primary-fill` | #9f3c09 | #c05422 | filled buttons the system labels white: Connect, Done, Play |
| `primary-container` | #c05422 | #e46f3b | play/pause |
| `on-primary-container` | #fffbff | #431300 | play/pause glyph |
| `secondary-container` | #fdb69a | #6e3c27 | selected chips and rows, icon tiles |
| `on-secondary-container` | #79452f | #eea88d | |
| `surface` | #fff8f6 | #1b110d | every screen's background |
| `surface-container-low` | #fff1ec | #241915 | sheets, grouped cards |
| `surface-container` | #ffe9e2 | #281d19 | tab bar |
| `surface-container-high` | #f9e4dc | #332723 | search field, ConnectionChip |
| `surface-container-highest` | #f3ded7 | #3f322d | artwork and thumbnail grounds |
| `on-surface` | #241915 | #f3ded7 | primary text |
| `on-surface-variant` | #57423a | #dec0b6 | secondary text, inactive icons |
| `outline` | #8a7269 | #a58b81 | chip outlines |
| `outline-variant` | #dec0b6 | #57423a | separators |
| `error` | #ba1a1a | #ffb4ab | errors, with a word or glyph |
| `error-container` | #ffdad6 | #93000a | offline ConnectionChip |

Rules, from the design system:

- White text only on `clementine-orange-ui`, never on `clementine-orange`. Filled buttons, whose
  labels the system draws white, take `primary-fill`, not `primary`: dark `primary` is too pale for
  white (1.7:1).
- The brand gradient (plum → orange, left to right) only on the Connect hero. Only the mark and
  large bold type sit on it.
- Chrome is tonal: navigation bars on `surface`, the tab bar on `surface-container`. Orange carries
  meaning: play/pause, progress, the current song, selection.
- The app's tint is `primary`.

### Type

SF Pro (the system font) at the design system's sizes, scaled with Dynamic Type:

| Style | Size / line | Used for |
|---|---|---|
| display | 36 / 44 bold | "Clementine Remote" on the hero |
| headline-medium | 28 / 36 | song title on the player |
| headline-small | 24 / 32 | album header |
| title-large | 22 / 28 | sheet titles |
| title-medium | 16 / 24 medium | artist |
| body-large | 16 / 24 | list titles, values |
| body-medium | 14 / 20 | meta lines |
| label-large | 14 / 20 medium | section titles, buttons |
| label-medium | 12 / 16 medium | times, "genre · year" (monospaced digits) |

One line per fact, truncated at the end; song titles never wrap.

### Shape, space, motion

- Spacing on a 4 pt grid: 4, 8, 12, 16, 24, 32. Player gutters 24, gaps 16.
- Corners: 28 (artwork, play/pause, sheets), 16 (mini player), 12 (grouped cards), 8 (thumbnails,
  chips); capsules for buttons, search and the seek track.
- Flat: no shadows beyond what iOS's own materials draw.
- Touch targets at least 44 pt (48 where the design says so).
- Motion: covers crossfade over 0.75 s; play/pause corners tighten while pressed (~0.2 s); the seek
  thumb follows the finger. Nothing moves by itself.

### Icons

SF Symbols, filled, in the colour of their control:

| Use | Symbol |
|---|---|
| Play / pause | `play.fill` / `pause.fill` |
| Previous / next | `backward.end.fill` / `forward.end.fill` |
| Shuffle / repeat / repeat track | `shuffle` / `repeat` / `repeat.1` |
| Queue / Library / Internet / Search / Downloads | `list.bullet` / `square.stack` / `globe` / `magnifyingglass` / `arrow.down.circle` |
| Internet folder / track / stream / smart playlist | `folder` / `music.note` / `dot.radiowaves.left.and.right` / `wand.and.stars` |
| Play next / Replace playlist | `text.line.first.and.arrowtriangle.forward` / `arrow.triangle.2.circlepath` |
| Computer (host) | `desktopcomputer` |
| Playing | `waveform` (animated only when Reduce Motion is off) |
| Song / album / artist | `music.note` / `opticaldisc` / `person.fill` |
| Love / ban | `heart` / `hand.thumbsdown` |
| Lyrics | `quote.bubble` |
| Stars | `star.fill` / `star.leadinghalf.filled` / `star` |

The Clementine mark (from the desktop repo's `data/icon.svg`) is the app icon, the Connect hero and
the cover when nothing's playing. A song without a cover has a music note instead: Clementine sends
its "no cover" picture (a jewel case, not square) for such a song, which the app recognises by its
empty `art_automatic` and `art_manual` (or an `art_manual` of `(unset)`) and doesn't show, as the
Android remote does.

### Copy

Plain, short, sentence case, as the design system says: "Connect", "Add to playlist", "No song
playing", "Clementine on studio-pc". Mode feedback names the new mode. Where a string says what an
Android string says, it has the same English, so that Transifex's translation memory offers the
Android string's translations for it.

## Behaviour

### Connecting

- One TCP connection to Clementine (default port 5500). Each message is a big-endian 32-bit length
  and a `pb.remote.Message` (proto2, version 21). Messages over 50 MB, or from a Clementine older than
  version 21, end the connection.
- The first message is `CONNECT` with the auth code, `send_playlist_songs = true` and
  `downloader = false`. Clementine answers with `INFO` ("Downloading data…"), the current song,
  playlists and state, then `FIRST_DATA_SENT_COMPLETE`, when the app shows the tabs.
- `DISCONNECT` with *Wrong auth code* asks for the code and tries again. *Not authenticated* means
  Clementine only allows paired devices: the app says so, and offers to pair.
- Clementine sends `KEEP_ALIVE` regularly. Nothing for 25 s means the connection is lost: the app
  reconnects (`send_playlist_songs = false`) up to 5 times, then shows "Connection lost" and returns
  to the Connect screen. A failed send also reconnects once.
- The address, auth code and addresses used before are saved, and the name of the Clementine
  connected to if it was picked from the network. With "Connect automatically" on (the default),
  the Connect screen connects to the saved address at launch, which is quickest when it hasn't
  changed. If Clementine can't be reached there and it was picked from the network, the screen
  says nothing and waits for it to show up there by name, then connects to its new address; if
  it shows up at a new address sooner, it connects there without waiting for the old one to time
  out. This happens once per launch, and stops once something else is connected to, the settings
  are opened or connecting is canceled: disconnecting doesn't reconnect.
- In the background iOS suspends the app, and the connection with it. When the app is sent to the
  background it keeps the connection for as long as iOS allows, then disconnects quietly; on return
  it reconnects without asking for the playlists again. Downloads in progress ask iOS for extra
  background time.

### Player state

`RemoteSession` holds what Clementine last said: the song, state, position, volume, shuffle and
repeat modes, playlists and their songs, the active playlist, lyrics and version. Some changes show
at once rather than waiting for Clementine to confirm them: seeking, rating, and cycling shuffle and
repeat (the next mode is set locally, then sent whole).

- Shuffle cycles Off → All → Inside album → Albums. Repeat cycles Off → Track → Album → Playlist.
- A song can be loved once.
- Lyrics: `GET_LYRICS` the first time; the longest provider's lyrics win.

### Volume buttons

The phone's volume buttons change Clementine's volume, not the phone's, while the app is in front.
The app keeps an ambient audio session active (it plays nothing and doesn't interrupt other audio),
watches the session's output volume, and after each press puts the phone's volume back where it was
through a hidden `MPVolumeView`, so presses keep registering even at 0 % and 100 %. Each press moves
Clementine's volume by the "Volume step" setting and shows "Volume 60%". The system volume HUD is
hidden while the app is active.

### Remote streaming

Clementine 1.4 with *Allow playing on remote devices* on can play on its remotes instead of its
computer, as the Android remote does. The
protocol is Clementine's: `RENDER_*` messages to a renderer, `RENDERER_*` back, `OUTPUTS` to every
remote.

- **Offering the phone:** unless the "Let Clementine play on this phone" setting is off, the
  connect request carries the phone's renderer capabilities: a UUID kept in `renderer_id`, the
  device's name, the formats AVFoundation plays (MP3, AAC/MP4, FLAC, WAV, AIFF; Clementine converts
  Ogg to MP3), and gapless and Range support. Clementine without streaming ignores it.
- **Choosing an output:** when Clementine's info lists `SERVER_FEATURE_RENDERING`, the app asks
  for its outputs. With more than one, an output button (devices glyph, or the active device's
  glyph in `primary` when not the computer) shows in the mini player and the player. It opens a
  "Play on" sheet: Clementine's computer ("Clementine on studio-pc"), "iPhone (this phone)", and
  other remotes as speakers, with a checkmark on the active one and "Switching…" while playback
  moves. Picking one sends `SET_OUTPUT`.
- **Playing here:** `Renderer` (ClementineKit) plays what Clementine sends with `AVPlayback`, an
  `AVQueuePlayer`, and reports its state, with the position every second while playing. Clementine
  stays in charge of what plays: the phone preloads the next track when told, and says when one
  ends or fails (network failures as transient, so Clementine reloads).
- **In the background:** the app has the `audio` background mode. While Clementine plays here the
  connection stays open in the background; once it stops, the app lets it go as usual. iOS pauses
  playback for calls, and Clementine shows it paused.
- **Lock screen:** while playing here, Now Playing shows the song and its cover, and its buttons
  and position bar (for songs with a length) control Clementine. The cover comes with Clementine's
  current song, so it's only shown once that's the song playing here.
- **Security:** the tracks come over plain HTTP from Clementine's computer, allowed by
  `NSAllowsLocalNetworking` and `NSAllowsArbitraryLoadsForMedia`.

### Playlists

- On opening the Queue, the app asks for the songs of every playlist it doesn't have yet
  (`REQUEST_PLAYLIST_SONGS`), showing how many have arrived.
- Play: `CHANGE_SONG` (playlist id, song index); that playlist becomes the active one.
- Remove: `REMOVE_SONGS` with the songs' indices. Clear playlist removes every song. Close playlist:
  `CLOSE_PLAYLIST`.
- Adding from the library: `INSERT_URLS` with URLs, into the playlist picked (the active one
  unless another is picked). Adding from search: `INSERT_URLS` with the songs' metadata.
- New playlist: `UPDATE_PLAYLIST` with `create_new_playlist` and the name (Clementine 1.4 and
  later; the Android app's protocol doesn't have it, so the app's copy adds it). Clementine
  creates the playlist, switches to it and sends `PLAYLISTS`; the new id there is the new
  playlist. Adding to a new playlist creates it this way first, then adds to its id: Clementine's
  own `new_playlist_name` in `INSERT_URLS` adds songs with metadata to the old playlist. If no new
  playlist arrives within 5 s, the app says creating playlists needs Clementine 1.4.

### Library

- Downloaded over a second connection (`downloader = true`) with `GET_LIBRARY`: SQLite database file
  in `LIBRARY_CHUNK`s, written to Application Support.
- Then: delete unavailable songs, create the `songs_fts` FTS3 table and the artist, album and title
  indices, as Android does.
- Browsing runs the same queries as Android's `DynamicSongQuery`: each level groups by one field of
  the grouping, songs are ordered by album, disc and track, and each group's "*n* items" counts the
  distinct values below it. An artist's songs are read at once, and split by the level between.
  Filtering matches `songs_fts MATCH "text*"`.
- Groupings: Artist; Artist / Album (default); Album artist / Album; Artist / Year; Album;
  Genre / Album; Genre / Artist / Album. Sorting: ascending (default) or descending.

### Internet

The protocol is Clementine's (clementine-player/Clementine#7530), which the Android remote speaks too.

- Clementine that can be browsed lists `SERVER_FEATURE_BROWSE` in its info; only then is the tab
  shown. If it goes while shown, the app goes to the Queue.
- `REQUEST_BROWSE` with a node id lists that node's children, or the services without one, 500 at
  most from an offset. Clementine answers `BROWSE`: the page, the number of children in all, and a
  state: ready, loading (more follows), needs setup (with a message to show) or gone (the level
  goes back up). It sends the node again whenever its children change, for as long as it's the
  node last asked for, so a level is asked for again whenever it's shown (going back up, or coming
  back to the tab).
- Reaching the last row asks for the next page, if there are more; a page replaces the rows from
  its offset, and the list is cut to the number there are.
- Node ids last as long as the connection: a new connection's `INFO` forgets them all, and the tab
  goes back to the services.
- `REQUEST_BROWSE_ADD` puts nodes on Clementine's current playlist, as a drag from its sidebar does:
  append, play now, play next or replace. `BROWSE_ADD_RESULT` says whether it worked; if a node has
  gone, the level is asked for again.

### Search

- `GLOBAL_SEARCH` with the query. `GLOBAL_SEARCH_STATUS` *started* gives the search's id; results
  (`GLOBAL_SEARCH_RESULT`) for that id go into an in-memory SQLite table, with each provider's icon;
  *finished* shows them. Grouped by provider, then the library grouping.

### Downloads

- Each job is its own connection (`downloader = true`) sending `DOWNLOAD_SONGS`: the current song,
  its album, a playlist, or a list of URLs.
- For each song Clementine first offers it (chunk 0, with the song's metadata and size); the app
  accepts unless the file exists and either replacing is off or the saved file is the size offered
  (`SONG_OFFER_RESPONSE`): the offer tells nothing else to compare, so downloading a playlist again
  only downloads the songs that are new or changed. Then chunks until
  `chunk_number == chunk_count`. `DOWNLOAD_TOTAL_SIZE` gives the total, `TRANSCODING_FILES` the
  transcoding progress, and `DOWNLOAD_QUEUE_EMPTY` ends the job. `DISCONNECT` means downloads are
  turned off in Clementine.
- Files go to `Documents/Clementine/[playlist/][artist/[album/]]filename`, depending on the
  settings, with the characters the Android app keeps out of file names removed (except "-", which
  is harmless). A partly written file is deleted.
- Results: complete, canceled, insufficient space, can't save, connection error, forbidden, Wi-Fi
  only.
- A local notification says when downloads finish while the app is in the background. The app
  asks for permission to notify when the first download starts.

### Shortcuts

App Intents replace the Android app's Tasker plugin: Connect, Disconnect, Play, Pause, Play/pause,
Next, Stop. They appear in Shortcuts, Siri and automations. When the app isn't connected, an intent
opens a short connection, sends its command and disconnects.

### Widget

The app shares the last Clementine and song with the widget and the intents through the app group
`group.org.clementine-player.remote`.

A home screen widget (WidgetKit) with the last song seen and play/pause and next buttons (App
Intents, as above). It can't update live while the app is suspended; it shows what the app last saw.

### Apple Watch

iOS only for now: the Android remote has no Wear OS app yet. It ships inside the phone app, as
the watch only talks to an app that has it, and installs on a paired watch as other watch apps
do. The phone's side (`WatchLink`) does nothing while the watch app isn't installed. Its strings
are in the app's String Catalog, translated with the phone's.

A watch app with one screen, Now Playing:

- The cover fills the screen, under the clock, darkened at the top for the clock and towards the
  bottom for what's over it. A song without a cover has a music note (56 pt, `on-surface-variant`
  on `surface-container-highest`), as the phone does; with nothing playing, the Clementine mark.
  The phone sends the cover at 320 px, about the screen's size.
- Over the bottom of the cover: the title in white and the artist in `primary`, one line each and
  inset 8 pt more than the rest, clear of the screen's rounded edge, a
  progress bar while the length is known, then the buttons, down to the bottom of the screen. No
  title bar: the Clementine's name isn't worth the room.
- Previous, play/pause and next, always left to right. Play/pause is a 76 × 60 pt
  `primary-container` button with an `on-primary-container` glyph, as on the phone's player.
- The Digital Crown sets Clementine's volume, as it sets the volume in the watch's own Now Playing.
  While it changes, and for 1.5 s after, a meter beside the crown (`digitalCrownAccessory`) shows
  it: a speaker over a 44 pt level in `primary`. There's no volume bar on screen. The volume is
  sent once the crown pauses for a moment (150 ms). With VoiceOver, swiping up and down changes it
  by 5%.
- Love (a heart at the top right) when Last.fm buttons are on.
- With the wrist down (Always On, `isLuminanceReduced`), the cover, the progress bar and Love fade
  to black over 0.4 s. The title, the artist and the buttons stay where they were, dimmed.
- Not connected: the mark, "Not connected" and a Connect button that connects the phone to the
  Clementine it connected to last; "Can't reach your iPhone" when the phone's out of reach;
  "Connecting…" while it connects.

The watch has its own assets, `WatchApp/Assets.xcassets`: the icon, the mark, and the colours it
uses, each in its dark value only, as watchOS is always dark and ignores the dark appearance. They
need changing with the app's if the palette changes.

**How it reaches Clementine.** watchOS only lets an app open sockets while it streams audio
(TN3135), so the watch can't connect to Clementine itself. The phone does it for the watch, over
WatchConnectivity (`WatchLink` in the app, `PhoneLink` on the watch, the messages in
`ClementineWatch`):

- The phone sends what's playing (`WatchNowPlaying`, as JSON: the song, play state, position and
  when it was taken, volume, Love, and the cover made 320 px JPEG) as the application context, and
  as a message too when the watch app is running. It sends it again when something changes, but
  not for the position moving on as expected: the watch counts on from it.
- The watch sends commands (`WatchCommand`) as message data. The phone replies with what's playing
  300 ms later, once Clementine has said what changed.
- A message from the watch wakes the phone app in the background if need be. If the app's
  connection is suspended it reconnects; if it isn't connected, it connects to the Clementine it
  connected to last. It keeps the connection for 30 s after the watch last asked for anything, in
  a background task, then lets it go as it does when sent to the background.
- While on screen, the watch asks for news every 15 s (`refresh`), which keeps the phone connected.

The watch only ever talks to Clementine through the phone. Talking to it directly over the watch's
Wi‑Fi would need Clementine to answer plain HTTP, which watchOS allows; that was considered and
left out.

## Architecture

```
ClementineRemote.xcodeproj           (generated from project.yml by XcodeGen)
├─ App/                              SwiftUI app
│  ├─ ClementineRemoteApp.swift      scene, dependencies
│  ├─ Theme/                         colours, type, shapes, reusable views
│  ├─ Connect/  Queue/  Player/  Library/  Internet/  Search/  Downloads/  Connection/  Settings/
│  ├─ Streaming/                     AVPlayback (AVQueuePlayer), NowPlaying (lock screen)
│  └─ Resources/                     Assets.xcassets, Localizable.xcstrings
├─ Widget/                           widget extension
├─ WatchApp/                         Apple Watch app (shares App/Theme/Theme.swift; its own assets)
└─ Packages/ClementineKit/           Swift package: everything testable without UI
   ├─ Protocol/      generated remotecontrolmessages.pb.swift, framing, message builders
   ├─ Connection/    MessageStream (NWConnection, framing), ClementineConnection (actor:
   │                 connect, keep-alive, reconnects, byte counts)
   ├─ Discovery/     ServiceBrowser (NWBrowser, resolution to IPv4)
   ├─ Model/         Song, Playlist, modes, LyricsProvider
   ├─ Session/       RemoteSession (@MainActor @Observable): state and commands
   ├─ Browse/        SQLite wrapper, SongQuery, SongBrowser, LibraryStore, SearchStore
   ├─ Covers/        LibraryCovers: covers of the library's albums, asked for as they're shown
   ├─ Internet/      InternetBrowser: Clementine's internet services, level by level
   ├─ Downloads/     DownloadManager, SongDownloader, DownloadStorage
   ├─ Settings/      Settings keys and defaults
   └─ Streaming/     Renderer: plays what Clementine sends, through a Playback
   ClementineWatch   (a second library, Foundation only) what the phone and the watch tell each other
```

- **Only dependency:** swift-protobuf. SQLite is the system library, through a small wrapper.
- **Protocol file:** `Packages/ClementineKit/Proto/remotecontrolmessages.proto`, the Android app's
  copy. `scripts/generate-proto.sh` regenerates the Swift.
- **Concurrency:** network I/O in actors; UI state on the main actor; the SQLite work in a
  background actor.
- **Testing:** Swift Testing in the package: framing and parsing, message builders, the connection
  against an in-process fake Clementine, song offers and chunking, `SongQuery` on a sample library,
  and the session's state changes, the renderer against a fake player, and the internet browser's
  paging and updates. UI tests cover
  connecting and the tabs against the fake server.
  On pull requests, a UI test also screenshots every screen, light and dark, against a real
  Clementine, and posts them on the pull request (`.github/workflows/screenshots.yml`).

## Platform differences from Android

| Android | iOS |
|---|---|
| Foreground service keeps the connection in the background | Connection kept while iOS allows, then reconnected on return |
| Media notification and lock screen controls | Lock screen controls while Clementine plays on the phone |
| Lower volume during calls | Not provided |
| Volume keys control Clementine | Kept (see [Volume buttons](#volume-buttons)) |
| Wake lock | Not applicable |
| Keep screen on | `isIdleTimerDisabled` while connected and the setting is on |
| Download directory setting, MediaStore | The app's Documents folder, shown in Files |
| Open downloaded songs in another app | Play them in the app, or share them |
| Tasker plugin | App Intents (Shortcuts) |
| Home screen widget | WidgetKit widget |
| Dynamic (wallpaper) colour | Not applicable: Clementine's colours always |
| Unused "show track number" setting | Dropped |

## Settings

| Section | Setting | Default | Android key |
|---|---|---|---|
| | Appearance: System, Light or Dark | System | none (`pref_appearance`) |
| Player | Volume buttons control Clementine | on | `pref_volumekey` |
| | Volume step | 10 % (1–20 %) | `pref_volume_inc` |
| | Show Last.fm buttons | on | `pref_show_lastfm` |
| Library | When I tap a song: Play from here; Play from here in the current playlist; Add to the current playlist (see [Library](#library-tab-2)) | Play from here | `pref_song_tap` |
| | Grouping | Artist / Album | `pref_library_grouping` |
| | Sorting | Ascending | `pref_library_sorting` |
| Downloads | Only on Wi-Fi | off | `pref_dl_wifi_only` |
| | Replace existing files | off | `pref_dl_override` |
| | Playlist folder | off | `pref_dl_pl_save_own_dir` |
| | Artist folder | on | `pref_dl_artist_dir` |
| | Album folder (needs artist folder) | on | `pref_dl_album_dir` |
| On this phone (testing builds) | Download over: Wi‑Fi only; Wi‑Fi and mobile data; Any network. Replaces Only on Wi-Fi | Wi‑Fi only | `pref_dl_network` |
| | Only while charging (background syncs) | on | |
| | Space for synced music, with the space used and free | the smaller of 8 GB and 10% of free space | |
| | Quality: original files when the phone plays them, otherwise Opus at 160 kbps; or always Opus | original | |
| Connection | Connect automatically | on | `pref_autoconnect` |
| | Let Clementine play on this phone | on | `pref_renderer` |
| | Port | 5500 | `pref_port` |
| Advanced | Keep the screen on | off | `pref_keep_screen_on` |
| About | Version, Clementine's website, the source code, credits, licences | | |

Saved state: last address (`save_clementine_ip`), its network name (`last_server_name`), addresses
used (`known_ips`), last auth code (`last_auth_code`), the Clementine the library came from
(`library_ip`), this install's renderer id (`renderer_id`), each Clementine's playlist for this
phone (`phone_playlists`).

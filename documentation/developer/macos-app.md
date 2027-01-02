# The macOS app, for developers

This page explains how the app in `platforms/macos` is built and how its parts work together. It is written
from the source code and the scripts. Read [the architecture page](../architecture.md) first for the shared
core, and [the platform page](../platforms/macos.md) for the short list of commands.

Paths in the tables are relative to `platforms/macos/MySynologyPhotos/` unless the text says otherwise.

## 1. Structure

The app is a SwiftUI shell. The photo grid, the map, the zoomable picture and the video player are AppKit
views inside it. Everything that talks to the NAS or reads the local index is in the Rust core. Swift reaches
it through generated bindings.

```mermaid
flowchart TD
    subgraph Screens["Screens (SwiftUI and AppKit)"]
        App["MySynologyPhotosApp"] --> Root["RootView"]
        Root --> Login["LoginView"]
        Root --> Lib["LibraryView"]
        Lib --> Side["SidebarView"]
        Lib --> Grid["PhotoGridView and PhotoGridController"]
        Lib --> Detail["DetailViewerHost"]
        Lib --> Editor["PhotoEditorView"]
        Lib --> Other["Map, tiles, Recently Deleted"]
    end
    subgraph State["State and logic"]
        Env["AppEnvironment"]
        Auth["AuthStateMachine"]
        Data["WindowedDataSource"]
        Crawl["CrawlProgressModel"]
        Del["DeleteController"]
        Caches["ThumbnailCache, OriginalImageCache, TempFileCache"]
    end
    subgraph Bridge["Bridge"]
        Client["PhotosCoreClient (actor)"]
        Gen["Generated/PhotosCore.swift and models.swift"]
    end
    Core["Rust core: libphotoscore.a in PhotosCore.xcframework"]
    Root --> Env
    Env --> Auth
    Env --> Data
    Env --> Crawl
    Env --> Caches
    Lib --> Del
    Grid --> Data
    Grid --> Caches
    Detail --> Caches
    Data --> Client
    Crawl --> Client
    Del --> Client
    Caches --> Client
    Auth --> Gen
    Client --> Gen
    Gen --> Core
```

The main objects:

| Object | Role |
|---|---|
| `AppEnvironment` | Made once at launch. Owns the client, the sign in state, the data source, the caches and the models that live as long as the app |
| `LibraryView` | The centre of the app. It decides what is on screen, runs search, filter, sync, delete and undo, and connects the callbacks of the grid. When you do not know where something happens, look here |
| `PhotosCoreClient` | The door to the core. Its methods only pass the call on |
| `PhotosCoreProtocol` | The interface of the core, from the generated file. The tests replace it with `FakePhotosCore` |
| `WindowedDataSource` | The rows of the grid. It holds only the pages that were needed |
| `PhotoGridController` | The `NSCollectionView`: layout, keys, selection, context menu, drag |

## 2. Files

### Top level

| File | What it does | Main types |
|---|---|---|
| `MySynologyPhotosApp.swift` | Entry point. Makes the folders, opens the core, restores the last session, declares the windows and the menu bar | `MySynologyPhotosApp`, `AppPaths`, `LaunchOutcome`, `StoreFailedView` |
| `RootView.swift` | Login or library, and the whole library screen with its rules | `RootRouter`, `LibraryStartup`, `SearchSession`, `AutoSyncGate`, `OpenEditors`, `AppEnvironment`, `RootView`, `LibraryContentRoute`, `LibraryView`, `CrawlFailedView` |

### CoreBridge and Auth

| File | What it does | Main types |
|---|---|---|
| `CoreBridge/PhotosCoreClient.swift` | Calls into the core. Notices a session that the NAS refuses, and counts the writes to the local index, so `WindowedDataSource` can tell whether its list is still the one it counted | `PhotosCoreClient`, `SessionWatch`, `IndexWatch` |
| `CoreBridge/CoreError+Swift.swift` | The text the user sees for each core error, and whether a retry makes sense | extension of `CoreError` |
| `Auth/AuthStateMachine.swift` | Sign in, restore, sign out states, and who is signed in where | `NasAccount`, `AuthPhase`, `AuthStateMachine` |
| `Auth/LoginView.swift` | The sign in form and the certificate question | `LoginHost`, `LoginFormModel`, `LoginView`, `CertApprovalView` |
| `Auth/CertApprovalViewModel.swift` | Asks once whether a certificate is trusted, then keeps it. Asks again when the server shows another one (`askIfChanged`) | `CertTrustPhase`, `CertApprovalViewModel` |
| `Auth/KeychainSID.swift` | Everything stored for the sign in | `StoredSession`, `KeychainService`, `KeychainSID`, `KeychainDeviceToken`, `KeychainCertPin` |
| `Auth/LoginPreferences.swift` | Fills the form at the next start | `LoginPreferences`, `LoginPreferencesStore` |

### Session, Reachability, Menu, Settings, About

| File | What it does | Main types |
|---|---|---|
| `Session/CrawlProgressModel.swift` | Runs the import and the sync, one at a time because the core refuses a second one. Progress and failure belong to one space and one account | `CrawlProgressModel` |
| `Session/SignOutController.swift` | The steps of a sign out, in order | `SignOutController` |
| `Session/SpaceToggle.swift` | Personal or shared space | `SpaceSelection` |
| `Reachability/PathMonitor.swift` | Network state and choice of host. The app does not use it yet, only its tests do | `PathMonitor`, `HostSelector`, `PreferredHost` |
| `Menu/LibraryCommands.swift` | Menu bar items and their shortcuts | `LibraryCommandActions`, `LibraryCommandAvailability`, `LibraryCommands` |
| `Settings/CacheSettingsStore.swift`, `Settings/CacheSettingsView.swift` | Cache limits with their bounds, and the settings window with theme, licenses and the note about a trusted device | `CacheSizeDefaults`, `CacheSettingsStore`, `CacheSettingsModel`, `CacheSettingsView` |
| `About/AboutInfo.swift`, `About/AboutView.swift` | The About window and its versions | `AboutInfo`, `AboutView` |

### Sidebar, Discovery, Map, Trash

| File | What it does | Main types |
|---|---|---|
| `Sidebar/SidebarItem.swift` | The rows: order, title, icon | `SidebarItem`, `SidebarSections` |
| `Sidebar/SidebarSelection.swift` | What each row opens | `SidebarSelectionRoute`, `DiscoveryKind` |
| `Sidebar/SidebarView.swift` | Draws the rows | `SidebarView` |
| `Discovery/DiscoveryTile.swift` | One tile for a person, place, subject, tag or album | `DiscoveryTile` |
| `Discovery/DiscoveryTilesModel.swift` | Loads all tiles, 500 per request, holds titles and empty texts | `DiscoveryTilesRoute`, `DiscoveryTilesModel` |
| `Discovery/DiscoveryTileGridView.swift` | Draws the tiles with `LazyVGrid` | `DiscoveryTileGridView` |
| `Discovery/DiscoveryCoverCache.swift` | Covers of the tiles, in memory | `DiscoveryCoverCache` |
| `Map/MapModel.swift` | Photos with a usable position | `PhotoAnnotationData`, `MapModel` |
| `Map/PhotoMapView.swift` | `MKMapView` with clusters | `PhotoPointAnnotation`, `PhotoMapView` |
| `Map/MapDestinationView.swift` | The map screen with its loading, empty and failed states. Loads again after a sync | `MapDestinationView`, `MapEmptyView` |
| `Trash/RecentlyDeletedModel.swift` | The recycle bin: list, restore, delete for good, one at a time | `RecentlyDeletedModel` |
| `Trash/RecentlyDeletedView.swift` | Its screen and its confirmation | `RecentlyDeletedView`, `RecycleItemCell`, `EmptyRecycleBinConfirmModifier` |

### Albums and Actions

| File | What it does | Main types |
|---|---|---|
| `Albums/CollectionsController.swift` | Creates and deletes albums, adds and removes photos, sets favorites. Tells which lists have to load again | `CollectionsController` |
| `Albums/AlbumDialogs.swift` | Choose an album, name a new one, confirm the delete of one | `AlbumPickerView` |
| `Actions/PhotoActions.swift` | Which actions fit the photos on screen, for the menu bar, the context menu and the toolbar | `PhotoActions`, `PhotoActionAvailability`, `PhotoActionItems` |
| `Actions/SaveCopyController.swift`, `Actions/CopyFile.swift` | Save a Copy: downloads the originals into a folder, never over a file that is there | `SaveCopyController`, `CopyFile` |
| `Actions/ActionStatus.swift`, `Actions/ActionStatusView.swift` | One change at a time, its progress, its result | `ActionStatus`, `ActionStatusView`, `CopyFolderPanel` |

### Search and Filter

| File | What it does | Main types |
|---|---|---|
| `Search/SearchFilterModel.swift` | Date range of a search, and what DSM offers | `SearchFilterModel` |
| `Search/SearchFilterBarView.swift` | Button and popover | `SearchFilterBarView` |
| `Filter/FilterQuery.swift` | One filter as a value. A person or a place makes it a server filter | `FilterQuery` |
| `Filter/QuickFilterModel.swift` | What is chosen in the popover. Also turns a picked day into its first and last second | `QuickFilterModel`, `CaptureDay` |
| `Filter/QuickFilterBarView.swift` | Button and popover | `QuickFilterBarView` |

### Grid

| File | What it does | Main types |
|---|---|---|
| `Grid/WindowedDataSource.swift` | Rows by position, loaded in pages of 200 | `AssetItemID`, `WindowedDataSource` |
| `Grid/PhotoGridController.swift` | The grid itself | `KeyHandlingCollectionView`, `PhotoGridController` |
| `Grid/PhotoGridView.swift` | Puts the controller into SwiftUI | `PhotoGridView` |
| `Grid/PhotoCellView.swift` | One cell: picture, selection ring and check mark, length of a video | `PhotoCellView` |
| `Grid/PhotoSelectionModel.swift` | Click, Command click, Shift click, select all | `PhotoSelectionModel` |
| `Grid/GridDateSections.swift` | Days of the library and conversion between a row and its place in a day | `GridSectionID`, `GridDateSections`, `DateSectionFormatter` |
| `Grid/GridKeyAction.swift` | Which key does what | `GridKeyAction`, `GridKeyMapper`, `KeyCode` |
| `Grid/GridNavigation.swift` | Which photo an arrow key reaches | `GridNavigation` |
| `Grid/GridZoomModel.swift`, `Grid/ZoomSliderView.swift` | Thumbnail size, 60 to 320 points, kept for the next start. Its slider, and a pinch on the grid | `GridZoomModel`, `ZoomSliderView` |
| `Grid/GridAccessibility.swift` | Texts for VoiceOver | `GridAccessibility` |
| `Grid/DateSectionHeaderView.swift`, `Grid/DateScrubberView.swift` | Header of a day, and the month shown while scrolling. A drag along it jumps to that time | `DateSectionHeaderView`, `DateScrubberView` |
| `Grid/DeleteController.swift` | Delete, its confirmation, undo | `DeleteController`, `DeleteConfirmModifier` |
| `Grid/PhotoDragExport.swift` | Drag of originals to the Finder, from the cache when they are there. The grid starts a drag only when all its photos are loaded, otherwise it says so and points to Save a Copy | `PhotoDragExport`, `PhotoExportPromiseDelegate`, `DragExportFailures` |
| `Grid/ImportProgressView.swift` | Progress banner. `PhotoGridScreen`, the view that shows it, is not used by the app | `ImportProgressView`, `PhotoGridScreen` |
| `Grid/EmptyLibraryView.swift` | Shown for an empty library | `EmptyLibraryView` |

### Detail and Thumbnails

| File | What it does | Main types |
|---|---|---|
| `Detail/DetailQuickLookView.swift` | The viewer: picture, zoom, bar, info panel, keys. The name is historical, it draws the picture itself and does not use Apple's QuickLook | `DetailViewerHost`, `DetailQuickLookView`, `DetailImageLoader`, `ZoomableImageScrollView`, `AssetInfoPanelView`, `QuickLookFilename`, `TempFileCache` |
| `Detail/DetailVideoPlayerView.swift` | Video with `AVPlayerView` | `DetailVideoPlayerView`, `VideoTempFilename`, `VideoPlaybackAssetBuilder`, `VideoPlayerContainerView` |
| `Detail/DetailKeyAction.swift` | Keys of the viewer | `DetailKeyAction`, `DetailKeyMapper` |
| `Detail/DetailPagingModel.swift`, `Detail/DetailZoomModel.swift` | Previous and next, zoom limits of 1 to 8 times | `DetailPagingModel`, `DetailZoomModel` |
| `Detail/AssetInfoFormatter.swift` | Texts of the info panel | `AssetInfoFields` |
| `Detail/PhotoEditorModel.swift` | State of the editor, saving, name of the new file. The question before Quit, Sign Out or another sidebar row drops edits | `PhotoEditorModel`, `EditorQuitGuard` |
| `Detail/PhotoEditorView.swift` | The editor and its crop frame | `PhotoEditorView` |
| `Detail/CropRotateTransform.swift` | Arithmetic and drawing for crop, rotate and flip, and the crop shapes | `CropAspect`, `CropRotateMath`, `PhotoTransformRenderer` |
| `Thumbnails/ThumbnailCache.swift` | Decoded thumbnails in memory | `ThumbKey`, `ThumbnailCache` |
| `Thumbnails/OriginalImageCache.swift` | Originals on disk and decoded pictures in memory | `OriginalDiskName`, `OriginalImageCache` |
| `Thumbnails/ImageDownsample.swift` | Decodes a picture at a smaller size | `ImageDownsample` |

### Generated code

`platforms/macos/Generated/` holds `PhotosCore.swift`, `models.swift`, two C headers and `module.modulemap`.
They come from the Rust code. Do not edit them.

## 3. How the parts work together

### Start and sign in

```mermaid
sequenceDiagram
    participant App as MySynologyPhotosApp
    participant KC as Keychain and pin files
    participant Auth as AuthStateMachine
    participant Form as LoginFormModel
    participant Core as Rust core
    App->>Core: open index and cache folders
    App->>KC: loadAccountToRestore, the last one that signed in first
    alt a session is stored
        App->>Auth: restore with the stored certificate
        Auth->>Core: restoreSession
        Core-->>Auth: valid or expired. When the NAS is away the session stays and the form has Try Again
    else no session
        Form->>Form: accept an https address only
        Form->>KC: load the certificate of this host
        opt no certificate yet
            Form->>Core: fetchCertificate
            Form->>Form: show fingerprint, wait for approval
        end
        Form->>Auth: attemptLogin
        Auth->>Core: login
        Core-->>Auth: session, or a code is needed
        Auth->>KC: save session and device token with Remember me, else remove both
    end
```

Each time the library appears, `LibraryStartup` drops the rows, the filters and the covers, because they may
be another account's. `sessionWatch.epoch` changes at every sign in and sign out: a longer action compares it
after each wait and stops when it changed.

`RootRouter` shows the library only in the state `valid`. Every other state shows the sign in form. If the
index cannot be opened, `StoreFailedView` is shown instead, and only a new start tries again.

### Sync to grid

```mermaid
sequenceDiagram
    participant Lib as LibraryView
    participant Crawl as CrawlProgressModel
    participant Data as WindowedDataSource
    participant Grid as PhotoGridController
    participant Core as Rust core
    Lib->>Crawl: startCrawl through LibraryStartup
    Crawl->>Core: crawlSpace
    Core-->>Crawl: progress, from another thread
    Core-->>Crawl: complete
    Lib->>Data: refreshCount
    Data->>Core: assetCount and dateHistogram
    Lib->>Data: loadWindow for the first page
    Data->>Core: fetchAssets
    Lib->>Grid: applySnapshot
```

The grid appears when the core says the import is complete, never earlier. Later, `autoSyncTick` runs a
lighter sync (`reconcileDelta`) when the app becomes active and every 150 seconds, at least 20 seconds apart,
and only while the library grid is on screen. The Refresh button does the same without waiting.

After a sync `WindowedDataSource.reload(keeping:moved:)` reads the new rows first and then swaps them in one
step, so the grid does not blink. It follows the selected photos and the open one by id to their new places.
If the index changes while it reads, it changes nothing and reads again, three times at most. Then the grid is
loaded from the start and the selection is cleared, with a notice.

Select All also takes photos that were never loaded. `identifySelection` reads their ids in the background, and
from then on a sync follows them like the others, however many photos it adds. A sync that ends before that
clears the selection, with the same notice.

Every switch of source raises `generation`. An answer that belongs to an older one is dropped.

A `WindowedDataSource` has one source at a time: a space, a collection, a search, a local filter, a server
filter or a fixed list (a cluster of the map). The space and the local filter know their exact number of rows.
The others are read from the NAS page by page: a full page means there may be more, a short page is the end.

`SearchSession` hands out a number for every search, and only the newest may show its result. Typing waits 300
milliseconds. Search and Quick Filter exclude each other.

### Scrolling and thumbnails

```mermaid
sequenceDiagram
    participant Grid as PhotoGridController
    participant Data as WindowedDataSource
    participant Cell as PhotoCellView
    participant Cache as ThumbnailCache
    participant Core as Rust core
    Grid->>Data: rows that come next
    Data-->>Grid: page loaded, placeholders replaced
    Grid->>Cell: configure with asset
    Cell->>Cache: peekMemory
    alt in memory
        Cache-->>Cell: picture at once
    else not in memory
        Cell->>Cache: image
        Cache->>Core: thumbnail, from its disk cache or the NAS
        Core-->>Cache: bytes
        Cache-->>Cell: decoded picture
        Cell->>Cell: drop it when the cell shows another photo now
    end
```

A row that is not loaded has a placeholder with a negative id, so the scroll bar is right from the start. If
the wanted size fails, the cache asks for the preview size.

Two ids matter. `id` is the item, used for delete. `unitId` is the file, used for thumbnails and downloads. A
mix up gives an error from the NAS.

### Viewer and video

A double click, Return or Space opens `DetailViewerHost` on top of the grid. The grid stays alive below it.
Pictures go to `DetailQuickLookView`, videos to `DetailVideoPlayerView`. Both look into `OriginalImageCache`
first, and download the original through the core only when it is not there. Meanwhile a picture shows its
thumbnail.

A picture is decoded for the size of the screen. The large version is decoded only when the user zooms in.
Requests for the same picture in the same size share one decode, because each step of the zoom asks and a full
size takes hundreds of MB.

A video is downloaded completely before it plays (Retry after a failure), because no working streaming call was
found on the NAS. Its copy gets a video extension, because AVFoundation needs one.

The viewer takes the keys when it opens, and the grid takes them back when it closes, but never from a text that
is being edited: a Backspace in the search field would ask to delete a photo. Space closes a photo, and while
it is still held down the grid ignores it, or the photo would open again.

### Delete and undo

```mermaid
sequenceDiagram
    participant Lib as LibraryView
    participant Del as DeleteController
    participant Core as Rust core
    Lib->>Del: requestDelete, which resolves the selection
    Del->>Del: stop when a photo is missing or another one
    Del->>Core: recycleBinStatus, every time
    alt the bin is off
        Del-->>Lib: notice, nothing is deleted
    else on or unknown
        Del-->>Lib: confirmation, with a warning when unknown
        Lib->>Del: confirmDelete
        Del->>Core: recycleBinStatus again
        loop parts of 100
            Del->>Core: deleteAssets
        end
        Del-->>Lib: reload the grid, close the viewer if its photo is gone
    end
    Lib->>Del: undoLastDelete
    Del->>Core: recycleBinContents
    Del->>Del: entries whose name and size fit one photo only
    Del->>Core: restoreRecentlyDeleted
    Del-->>Lib: sync and reload
```

A selection is a set of places, and each place remembers the id of the photo the user saw there.
`WindowedDataSource.resolve` loads what is missing and gives all the photos or none. A delete never runs on a
part, or on a photo that moved into a selected place.

After a Select All, some places can have no id yet. Such a place means the same photo only while nobody writes to
the index, and an equal count does not prove that: a sync can remove one photo and add another. So the list keeps
`IndexWatch.mark` from before it was counted. When the mark is another one, or a write is running, `resolve`
gives nothing as long as one selected place has no id. This also holds for a list with a local filter.
Albums, favorites and Save a Copy ask `resolve` too. `AuthStateMachine` calls the core without the client, so a sign
in does not move the mark. Code that compares marks across an `await` compares `sessionWatch.epoch` too.

An album, a search or a people filter is read from the NAS page by page and has no count before its last page.
Select All reads it to the end first (`loadToEnd`). When a page fails it selects nothing and says so, and what
the user clicks meanwhile wins. Such a list cannot be reloaded in place, so the periodic sync leaves it alone.

The setting of the recycle bin is read again after the question, because it can be switched off in DSM
meanwhile. When the NAS does not answer a delete, or not clearly, nobody knows whether it ran: the app says so
and syncs. Only an error code from the NAS counts as a refusal. A delete stops between two parts when the
account changes.

Only the last delete can be undone. An item in the recycle bin has no photo id, so it is found by name and
size, and only when exactly one entry fits. What was in the bin before does not count when its state was
unknown. The core says whether its list of the bin has gaps (more than 5000 files, a folder that is too deep or
cannot be read). From such a list nothing is restored, because the right file can be the missing one. The user is then sent to Recently Deleted. Shared photos have no undo, their bin is
another one.

`RecentlyDeletedModel.confirmEmpty` is the only place that deletes for good, and it always asks first.

### Editor

`PhotoEditorView` loads the original through `OriginalImageCache` and shows a turned and flipped preview.
A flip swaps left and right of the picture as it is turned now, and the crop goes with it. The crop frame is free
or keeps one of the shapes in `CropAspect.all`, and the arrow keys move it. Save calls
`PhotoEditorModel.save`: it draws a new JPEG and calls `saveEditedPhoto` with a name such as
`IMG_1-edited-20260102-030405.jpg`. The core uploads it as a new file. The original is never written. The
copy keeps the colour profile, date, place and camera. Save stays off while nothing was changed, and leaving with
changes asks first. The library syncs after a save, and the new photo can appear a little
later, when the NAS has indexed it.

`OpenEditors` in `AppEnvironment` keeps the open editor of each account, not the library screen, because that
screen goes away when the NAS ends the session.

```mermaid
sequenceDiagram
    participant Auth as AuthStateMachine
    participant Ed as OpenEditors
    participant Form as LoginView
    participant Lib as LibraryView
    Auth->>Auth: sessionLost, the form replaces the library
    Form->>Ed: notice, which photo waits for which user and NAS
    Form->>Auth: attemptLogin
    Auth->>Ed: willSignIn, editors without edits are dropped
    alt the same user at the same address
        Ed-->>Lib: current, the editor is back with its edits
    else somebody else
        Ed-->>Lib: nothing, the edits go on waiting
    end
```

The edits are only in memory. `EditorQuitGuard` asks before Quit drops them, also those of an editor that is not
on screen. Sign Out and another sidebar row ask about the editor on screen (`closeUnlessItAsks`). A save
remembers `sessionWatch.epoch` from before it draws, and `saveEditedPhoto`, which cannot be called without it,
refuses when it changed. So an edit never goes to another account.

## 4. State, threads and storage

### Where state lives

- For the life of the app: `AppEnvironment`, also the open editor (`OpenEditors`).
- For the library screen: `@State` in `LibraryView`, for example the open photo, the sidebar row, the active
  filter, and `DeleteController`.
- For one screen: its own model, for example `MapModel`.
- The menu bar gets its actions from `LibraryView` through a focused scene value. `LibraryCommands` greys out
  an item that has no action.

### Threads

- Models are `@MainActor @Observable`. They change only on the main thread, and SwiftUI redraws by itself.
- `PhotosCoreClient`, `ThumbnailCache`, `OriginalImageCache`, `TempFileCache` and `DiscoveryCoverCache` are
  actors. Calls to them need `await`.
- `ThumbnailCache.peekMemory` is the exception. It is `nonisolated`, so a cell can paint without waiting.
- The core reports progress from its own thread. `CrawlProgressModel.Observer` moves it to the main thread.
- After every `await`, ask whether the result is still wanted. The code does this with a counter
  (`DetailImageLoader`, `SearchSession`) or with the id of the asset (`PhotoCellView`,
  `DetailVideoPlayerView`). Keep to it in new code.
- `project.yml` sets strict concurrency to `minimal` and Swift 5, so the compiler does not find every mistake
  here.

### What is stored where

| What | Where |
|---|---|
| Session, when "remember me" is on | Keychain, `KeychainSID`, this Mac only, not synced |
| Device token, so no code is needed next time | Keychain, `KeychainDeviceToken`, also only with "remember me". It stays after a sign out. A sign in without "remember me" removes it |
| Approved certificates | Files in `~/Library/Application Support/SynologyNativePhotos/pins`. They are public data, not secrets |
| Index | `~/Library/Application Support/SynologyNativePhotos/db` (SQLite, owned by the core) |
| Thumbnails | `~/Library/Caches/SynologyNativePhotos/cache`, written by the core |
| Originals | The folder `originals` in there, 4 GB by default (256 MB to 64 GB). Least recently used goes first, and for files of earlier starts the oldest download. Each start trims them to the limit. Clear Cache removes them, except one that is being loaded or read |
| Pictures in memory | 1 GB for originals by default (64 MB to 8 GB), 128 MB for thumbnails |
| Copies with a proper file name | The temporary folder, `MySynologyPhotosQuickLook`, up to 24 files |
| Form values, theme and cache limits | `UserDefaults`. Never a password, and never the "skip certificate check" choice |

`SignOutController` works in this order, because the NAS can take long to answer:

1. It raises `sessionWatch.epoch`, so actions that are still running stop.
2. It removes the session from the Keychain, and empties the cache folder and the caches in memory.
3. It signs out in the core, which empties the index and waits for the NAS.
4. It empties the caches again, for photos that arrived during the wait, and returns to the form.

The NAS can refuse the old session during step 3. The form then shows early, and somebody can sign in. In
that case step 4 is left out, so a late end takes nothing from the next person.

The index folder, the certificates and the device token stay.
If the Keychain refuses, the sign in screen says so (`AuthStateMachine.reset(problem:)`).

An original is asked for through `OriginalImageCache`, never from the core directly: the core always writes the
same file for the same photo, and the cache lets one download at a time write it. Its key, `OriginalKey`,
holds the space, because the same number can be another photo in the other space.

Save a Copy passes the size that the NAS reports (`expectedSize`), so a damaged file is downloaded again and not
saved. What it downloads only for the copy is evicted first (`isPassing`), so saving many photos does not push out
what the user looked at. The cache deletes only regular files with a name that the app makes. At a start,
downloads of the core that nobody took over go only when they are older than an hour: a second copy of the app
may be writing a younger one.

An action that the user cancels ends at once in the app, but a request on its way cannot be stopped.
`ActionStatus.finishing` counts those, and the app says that the NAS is still finishing.

A page of the grid that cannot be read sets `WindowedDataSource.pageError`. A bar above the grid shows it, and
its Try Again calls `retryFailedPages`.

A session that the NAS refuses while the app runs leads back to the sign in form: `SessionWatch` tells
`AuthStateMachine.sessionLost`, which removes the session from the Keychain. Unsaved edits wait, see
[Editor](#editor).

A gap to know: no button removes an approved certificate. Its file in `pins` has to go by hand.

## 5. Build

You need a Mac with Apple silicon, Xcode 26 or later, Swift 6.3 or later and Rust. The app needs macOS 26. The
Rust version is in `rust-toolchain.toml`.

1. `scripts/macos/setup.sh` installs Rust and its target, and checks Xcode. `scripts/macos/setup.sh --verify`
   only checks. It does not install `xcodegen`: use `brew install xcodegen`.
2. Open `platforms/macos/MySynologyPhotos.xcodeproj`, choose the scheme `MySynologyPhotos` and build. The core
   is built by itself, see below.
3. After a change to `project.yml`, or when a Swift file was added, renamed or removed:
   `cd platforms/macos && xcodegen generate`. Commit both the spec and the project.

### What happens in a build

The order is: Rust library, bindings, xcframework, target `PhotosCore`, target `MySynologyPhotos`, installer.

- **Bindings.** `make bindings` builds the static library for `aarch64-apple-darwin`, reads the exported
  functions from it and writes the Swift files. The core and its `models` crate each have their own C module,
  so the two module maps are joined into one `module.modulemap`. The generated files are in git. Commit them
  with the Rust change.
- **xcframework.** `make xcframework` runs the bindings step and packs library and headers. The result is not
  in git.
- **On every Xcode build** the target `PhotosCore` runs `scripts/macos/xcodegen/ensure-xcframework.sh`. It
  asks `xcframework-staleness.sh` whether anything in `core/`, the Cargo files, the toolchain file or the
  `Makefile` is newer than the library, and runs `make xcframework` if so.
- **Licenses.** `scripts/macos/licenses.sh` puts the license texts of the core's libraries into the app before
  it is signed. It stops the build when a library has no text.
- **Commit hash.** `scripts/macos/xcodegen/generate-git-version.sh` writes
  `build/macos/Generated/GitVersion.swift` for the About window.

### Versions

`MARKETING_VERSION` and `CURRENT_PROJECT_VERSION` in `project.yml`. Both are there twice, for the framework
and for the app. Raise all four for a release. The app's `MARKETING_VERSION` names the installer, and the tag must
equal it: nothing checks that. The version of the core is in its Cargo files, and
`CoreBridgeSmokeTests` expects it. The minimum macOS is `MACOSX_DEPLOYMENT_TARGET` in `project.yml` and again
in the `Makefile`. Keep the two equal.

### Signing

Signing is automatic with an "Apple Development" identity. The team id is in `project.yml` (for all targets,
and again for the app), and as a default in `scripts/macos/package/dmg.sh` and
`scripts/macos/package/dmg-from-app.sh`. If you take over with another Apple account, change all of these. App
and tests must have the same team, or the tests do not load. A stable team also keeps the Keychain from asking
again after every build. `ADHOC_SIGN=1` signs without a team, for tests only.

### Installer

`make dmg` runs `scripts/macos/package/dmg.sh`:

1. creates the Xcode project if it is missing, and builds the core,
2. builds the app in Release,
3. calls `dmg-from-app.sh`, which refuses a tree with uncommitted changes (`DMG_ALLOW_DIRTY=1` allows it) and
   an app signed by another team or with `get-task-allow`, the debug permission that lets other programs attach
   to it. `CODE_SIGN_INJECT_BASE_ENTITLEMENTS: NO` in `project.yml` keeps it out of Release builds,
   A Release build strips the debug entries (`STRIP_STYLE` in `project.yml`) and the `Makefile` renames the paths
   in the core, so the app does not name folders of the build machine.
4. writes `build/macos/dist/MySynologyPhotos-<version>.dmg`. The short commit hash is added to the name when
   the commit has no tag.

The scheme `Installer` in Xcode packs with the same script. The app is not notarized, so macOS
blocks the first start on another Mac until the user chooses Open Anyway, see [Install](../platforms/macos.md#install). For notarization you need a "Developer ID Application" certificate and an
extra step that does not exist yet.

`make clean` removes `target` and the whole `build` folder, also the results of the other platforms.

## 6. Tests

| Command | What it runs |
|---|---|
| `scripts/test.sh macos` | the unit tests |
| `ADHOC_SIGN=1 scripts/test.sh macos` | the same without a signing identity |
| `scripts/ci/ci.sh macos` | the same as a gate: a skipped test counts as a failure |
| `scripts/macos/ffi-smoke.sh` | a small Swift program against the real core, without a NAS |
| `scripts/ci/ci.sh core` | format, lint and tests of the core, and the tests of the scripts |

One file, or one test, from the root of the repo:

```bash
xcodebuild test -project platforms/macos/MySynologyPhotos.xcodeproj \
  -scheme MySynologyPhotos -destination 'platform=macOS' \
  -only-testing:MySynologyPhotosTests/DeleteControllerTests
```

The name after the slash is the type, not the file. Add the function for one test. Most tests use Swift
Testing, where the function name ends in `()`, so put the argument in quotes. In Xcode, click the diamond
beside the test.

The tests are in `platforms/macos/MySynologyPhotosTests/`. They use `FakePhotosCore`, so they need no NAS.
Under a test the Keychain entries have a name with the number of the process, and are removed at its end, so
an entry of a build with another signature cannot stop a run with a question. The certificates, the
index, the caches and the settings are temporary too (`AppPaths.forThisRun`, `UserDefaults.app`), so a test cannot
touch a real sign in. Use `UserDefaults.app` in new code, never `.standard`. To test a whole screen, see
`HostedLibrary` in `RootRouterTests` and `ViewerHarness` in `DetailKeyActionTests`. They cannot read text on
screen, because SwiftUI builds no accessibility tree inside a unit test. Only unit tests get the temporary folders: a
UI test that launches the app would open the real ones.

Three rules for new tests:

- Give `PhotoExportPromiseDelegate` an `onFailure`. Its default shows a real alert, which stops all later tests.
- Wait with `waitUntil` (in `ActionStatusTests.swift`). Never with `for ... where`: it does not stop when the
  condition is met, but asks again for every step that is left.
- With a video, wait for `readyToPlay`. `AVPlayer.rate` is 1 before the file is found good or bad.

| Files | What they cover |
|---|---|
| `AuthStateMachineTests`, `LoginViewModelTests`, `KeychainSIDTests` | sign in, code, certificate, remember me, storage |
| `RootRouterTests` | start, automatic sync, search order, what the library shows. `ViewWiringGuardTests` in it reads the source text of three views, so a renamed call there fails it |
| `CrawlProgressModelTests`, `SpaceToggleTests`, `SignOutControllerTests`, `PathMonitorTests` | import and sync, spaces, sign out, host choice |
| `WindowedDataSourceTests` | paging, sources, totals, errors |
| `PhotoGridControllerTests`, `PhotoGridSectioningTests`, `PhotoSelectionModelTests` | grid, days, selection, context menu |
| `GridKeyActionTests`, `GridZoomModelTests`, `GridDateSectionsTests`, `DateSectionFormatterTests`, `GridAccessibilityTests` | keys, sizes, dates, VoiceOver |
| `DeleteControllerTests`, `DeleteConfirmGateTests`, `RecentlyDeletedModelTests` | delete, undo, recycle bin, wording of the questions |
| `ThumbnailCacheTests`, `OriginalImageCacheTests`, `TempCacheTests`, `ImageDownsampleTests`, `CacheSettingsStoreTests` | caches and their limits |
| `DetailVideoPlayerViewTests` | video, and also `DetailImageLoader` for pictures |
| `DetailKeyActionTests`, `DetailPagingModelTests`, `DetailZoomModelTests`, `AssetInfoFormatterTests`, `PhotoDragExportTests` | the rest of the viewer, drag to the Finder |
| `PhotoEditorModelTests`, `CropRotateTransformTests` | editor |
| `DiscoveryTileTests`, `DiscoveryTilesModelTests`, `DiscoveryCoverCacheTests`, `MapModelTests`, `SidebarItemTests` | tiles, map, sidebar |
| `SearchFilterModelTests`, `QuickFilterModelTests` | filters |
| `CollectionsControllerTests`, `SaveCopyTests`, `ActionStatusTests` | albums and favorites, Save a Copy, one change at a time and its messages |
| `LibraryCommandsTests`, `AboutInfoTests` | menu bar, About window |
| `CoreBridgeSmokeTests`, `PhotosCoreClientTests`, `FakePhotosCoreTests` | the bridge, and the fake itself |

`AssetTestFixture.swift` has a short initialiser for test photos.

`MySynologyPhotosUITests` has one small test that only checks that the types of the core can be used. No
automatic test clicks through the real app. After a change to a screen, try it by hand.

## 7. Where do I change X

| Change | Where |
|---|---|
| A key in the grid | `GridKeyMapper` in `Grid/GridKeyAction.swift`, then `perform` in `Grid/PhotoGridController.swift` |
| A key in the viewer | `DetailKeyMapper` in `Detail/DetailKeyAction.swift`, then `handleKey` in `DetailViewerHost` |
| A menu bar item | `Menu/LibraryCommands.swift`, and the action in `LibraryView` |
| The context menu of a photo | `contextMenuItems` and `contextMenu` in `Grid/PhotoGridController.swift` |
| What can be done with photos, and when | `PhotoActionAvailability` in `Actions/PhotoActions.swift`, then `photoActions` in `RootView.swift` |
| Albums and favorites | `Albums/CollectionsController.swift` |
| A sidebar row | `Sidebar/SidebarItem.swift` and `Sidebar/SidebarSelection.swift`, then the routing in `LibraryView` |
| Smallest, largest and first thumbnail size | `Grid/GridZoomModel.swift` |
| How dates are written in the grid | `DateSectionFormatter` in `Grid/GridDateSections.swift` |
| How often the app syncs | `AutoSyncGate` in `RootView.swift` |
| A button in the toolbar | `libraryToolbar` in `RootView.swift` |
| The bar or the info panel of the viewer | `DetailViewerHost` and `AssetInfoPanelView` in `Detail/DetailQuickLookView.swift`, texts in `Detail/AssetInfoFormatter.swift` |
| The text of an error | `CoreBridge/CoreError+Swift.swift` |
| The question before a delete | `confirmMessage` in `Grid/DeleteController.swift`. Its tests check the wording |
| Cache limits | `CacheSizeDefaults` in `Settings/CacheSettingsStore.swift` |
| A new filter | `FilterQuery`, `QuickFilterModel` and `QuickFilterBarView`, then `setFilter` in `WindowedDataSource` and the core |
| Which file types keep their extension when they leave the app | `extensions` in `Actions/CopyFile.swift` |
| The name of an edited photo | `editedFilename` in `Detail/PhotoEditorModel.swift` |
| A new call to the NAS | Rust first: `core/synology-api`, then `core/photoscore`. Then `make xcframework`, a method in `PhotosCoreClient` (through `writingIndex` if it changes the local index) and in `FakePhotosCore`. The bindings of the other apps change too |
| The API versions in the About window | `knownApiVersions` in `About/AboutInfo.swift`, together with `documentation/synology-api-versions.md` |
| App name, identifier, version, minimum macOS | `platforms/macos/project.yml`, then `xcodegen generate` |

## 8. Compared with the Windows and Linux apps

| | macOS | Windows and Linux |
|---|---|---|
| Language and screens | Swift, SwiftUI and AppKit | C#, WinUI 3 on Windows, Avalonia on Linux |
| Logic above the core | In this app | Shared by the two in `platforms/windows/src/MySynologyPhotos.Core` |
| Library from Rust | Static, inside the app | `photoscore.dll`, `libphotoscore.so` |
| Map | Apple Maps with streets, so Apple's map service is asked for the area shown | Drawn on the PC, without streets and without a map service |
| Certificate | Every new host is shown once for approval. There is also a "skip certificate check" choice, off at every start | Shown for approval only when the PC does not know it, no such choice |
| Secrets | Keychain. Certificates in files | Windows Credential Manager, or the keyring of the Linux desktop. Certificates too |
| Trying it without a NAS | Not possible | A Debug build started with `demo` shows a made up library |
| Tests of the real window | None | `scripts/windows/test-ui.ps1`, `scripts/linux/test.sh window` |
| Installer | dmg, not notarized | Setup program with a self signed certificate, or a deb and an rpm package without a signature |

A fix in the Swift logic does not reach the other two apps, and the other way round. Look for the same mistake
there. A fix in `core/` reaches all three, so it must be right for all three. See
[Windows](../platforms/windows.md) and [Linux](../platforms/linux.md).

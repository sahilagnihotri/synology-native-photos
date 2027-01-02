# The Windows and Linux apps, for developers

This guide explains the C# side: how the projects fit together, what each file
does, how the main flows run and where to make common changes. How to install,
build and package is in [windows.md](../platforms/windows.md) and
[linux.md](../platforms/linux.md). The whole system, with the Rust core and the
Mac app, is in [architecture.md](../architecture.md).

Paths in tables are short. These are the full folders:

| Short name | Folder |
|---|---|
| Interop | `platforms/windows/src/MySynologyPhotos.Interop` |
| Core | `platforms/windows/src/MySynologyPhotos.Core` |
| Windows app | `platforms/windows/src/MySynologyPhotos.App` |
| Linux app | `platforms/linux/src/MySynologyPhotos.Linux` |

"The core" in lower case is the Rust library `photoscore` in `core/`. "Core" is
the C# project `MySynologyPhotos.Core`.

## 1. Projects and what is shared

```mermaid
flowchart TD
    Rust["core/photoscore (Rust)<br/>photoscore.dll or libphotoscore.so"]
    Interop["MySynologyPhotos.Interop<br/>generated C# bindings"]
    Core["MySynologyPhotos.Core<br/>models and rules, no UI"]
    Win["MySynologyPhotos.App<br/>WinUI 3, Windows only"]
    Lin["MySynologyPhotos.Linux<br/>Avalonia, Linux only"]
    Files["Files of the Windows app that Linux compiles too:<br/>Services.cs, ThumbnailService.cs,<br/>Demo/DemoLibrary.cs (Debug only)"]
    T1["MySynologyPhotos.Tests<br/>runs on both systems"]
    T2["MySynologyPhotos.Linux.Tests"]
    T3["MySynologyPhotos.Linux.ScreenTests"]

    Interop -->|loads| Rust
    Core --> Interop
    Win --> Core
    Lin --> Core
    Win --- Files
    Lin -. compiles .-> Files
    T1 --> Core
    T2 --> Core
    T2 -. "compiles the folder Platform" .-> Lin
    T3 --> Lin
```

| Project | Target | Notes |
|---|---|---|
| `MySynologyPhotos.Interop` | `net10.0` | One generated file, `Generated/PhotosCore.g.cs`, which is tracked. Copies the native library next to the program. When the library is missing, the target `CheckCoreDll` stops the build and names the script to run. |
| `MySynologyPhotos.Core` | `net10.0-windows10.0.26100.0` on Windows, `net10.0` on Linux | On Windows the symbol `WINDOWS` is defined. On Linux `Auth/CredentialManagerStore.cs` and `Editing/ImageEditor.cs` are left out, because they use Windows. |
| `MySynologyPhotos.App` | Windows, `win-x64` | The program is `MySynologyPhotos.exe`. No MSIX package. Brings .NET and the Windows App SDK with it. Uses Win2D for the map. |
| `MySynologyPhotos.Linux` | `net10.0`, `linux-x64` | The program is `MySynologyPhotos`. Brings .NET with it. libsecret, libheif and libvlc come from the system. |

Both apps use the namespace `MySynologyPhotos.Desktop`. That is why the shared
files compile in both without changes. Differences inside them are in
`#if WINDOWS` blocks.

The Linux app also takes `Assets/world.bin` and `Assets/AppIcon.png` from the
Windows app.

`platforms/windows/Directory.Build.props` holds the settings of all projects:
nullable checks, warnings as errors, x64, and the output folder
(`build/windows/dotnet` or `build/linux/dotnet`). The file of the same name in
`platforms/linux` only imports it. There is no `Directory.Build.targets`.

Libraries: CommunityToolkit.Mvvm in Core, for classes that tell the screen about
changes (`ObservableObject`, `[ObservableProperty]`). The versions are in the
project files.

## 2. MySynologyPhotos.Core

Everything that can be decided without a screen is here, so that both apps have
the same rules and the rules can be tested.

### Files

| File | Classes | Job |
|---|---|---|
| `PhotosClient.cs` | `PhotosClient`, `CoreErrors` | The only way to the core. Runs each call on a worker thread. `CoreErrors.UserMessage` turns an error into the text for the user. |
| `AppSettings.cs` | `AppSettings`, `AppPaths` | Settings as a JSON file, and the folders of the app. Never holds a secret. |
| `Words.cs` | `Words` | Names that differ per system, such as the name of the secret store. |
| `Auth/SecretStore.cs` | `ISecretStore`, `AccountSecrets` | Interface of a secret store. `AccountSecrets` knows which secrets exist: session, device token, certificate. |
| `Auth/CredentialManagerStore.cs` | `CredentialManagerStore` | Windows Credential Manager. Splits long values, reads back what it wrote. |
| `Auth/SignInModel.cs` | `SignInModel`, `SignInStage` | Sign in, certificate question, two factor code, remembered session, sign out. |
| `Library/SyncModel.cs` | `SyncModel` | Brings the local index up to date. One object per space. |
| `Library/PhotoSource.cs` | `PhotoQuery`, `FilterQuery`, `PhotoSource` | What is shown, and the list behind the grid, loaded in pages of 200. |
| `Library/OneAtATime.cs` | `OneAtATime` | Lets one delete, undo or change run at a time, and forgets one that still hangs after a sign out. |
| `Library/Selection.cs` | `Selection` | Which photos are selected, and the rules for click, Ctrl and Shift. |
| `Library/GridLayout.cs` | `GridLayout`, `CellRect`, `Header`, `GridMove` | Arithmetic of the grid: where each photo and each day title lies. |
| `Library/OriginalsStore.cs` | `OriginalsStore` | Downloads originals, keeps them up to a size limit, hands out copies. |
| `Library/SafeCopy.cs` | `SafeCopy` | Writes the copies that the user keeps, see [Saving a copy](#saving-a-copy). |
| `Library/LocalFiles.cs` | `LocalFiles` | Deletes local files of the app without failing when one is in use. |
| `Library/Tile.cs` | `Tile`, `TileKind` | Lists of albums, people, places, subjects and tags. |
| `Library/Collections.cs` | `Collections`, `Change` | Changes to albums and favorites, and the text to show after one. Refuses shared photos, and albums that are smart or shared. |
| `Library/AssetInfo.cs` | `AssetInfo` | Texts of the info panel: date, size, duration. |
| `Editing/Crop.cs` | `Crop`, `EditedCopy` | Crop arithmetic, and the name of an edited copy. |
| `Editing/ImageEditor.cs` | `ImageEditor` | Turns and crops with the Windows image library. Linux has its own class with the same name. |
| `Map/MapModel.cs` | `MapModel`, `Projection`, `MapPhoto`, `MapCluster` | Positions on the map and groups of near photos. |
| `Map/World.cs` | `World` | Reads the outlines and city names in `world.bin`. |
| `Trash/DeleteModel.cs` | `DeleteModel`, `DeleteCheck`, `DeleteRequest`, `DeleteResult`, `UndoResult`, `RecycleBin` | The everyday delete and its undo. |
| `Trash/RecentlyDeletedModel.cs` | `RecentlyDeletedModel` | The list Recently Deleted: restore, and delete for good. |

### The important classes

`Services` and `ThumbnailService` are in the Windows app folder, but both apps
compile them, so they are in this picture.

```mermaid
classDiagram
    class PhotosClient {
        SessionLost event
        Remote(call)
        Local(read)
        Account(call)
        Aside(call)
    }
    class SignInModel {
        Stage
        SubmitAsync()
        ApproveCertificateAsync()
        RestoreAsync()
        SessionLost()
        SignOutAsync()
    }
    class SyncModel {
        Completed event
        SyncAsync()
        SyncIfDueAsync(interval)
    }
    class PhotoSource {
        Query, Generation
        ShowAsync(query)
        ReloadAsync(gone)
        CountText, IsCountFinal
        EnsureAsync(first, last)
        LoadToEndAsync()
        LoadAtAsync(index, isWanted)
        ResolveAsync(indices, generation)
    }
    class DeleteModel {
        CheckAsync(space, assets)
        ConfirmAsync(request)
        UndoAsync()
    }
    class Collections {
        AlbumsAsync()
        CreateAsync(account, name, assets)
        AddAsync(account, album, assets)
        SetFavoriteAsync(account, assets, favorite)
    }
    class OriginalsStore {
        GetAsync(space, asset)
        CopyToOpenAsync(space, asset)
        CopyToDragAsync(space, assets)
    }
    class ISecretStore {
        <<interface>>
        Read(name)
        Write(name, value)
        Delete(name)
    }
    Services *-- SignInModel
    Services *-- SyncModel
    Services *-- DeleteModel
    Services *-- RecentlyDeletedModel
    Services *-- Collections
    Services *-- ThumbnailService
    Services *-- OriginalsStore
    SignInModel --> AccountSecrets
    AccountSecrets --> ISecretStore
    ISecretStore <|.. CredentialManagerStore : Windows
    ISecretStore <|.. KeyringStore : Linux
    SignInModel --> PhotosClient
    SyncModel --> PhotosClient
    DeleteModel --> PhotosClient
    RecentlyDeletedModel --> PhotosClient
    Collections --> PhotosClient
    ThumbnailService --> PhotosClient
    OriginalsStore --> PhotosClient
    PhotoSource --> PhotosClient
    PhotoSource --> PhotoQuery
    PhotoGrid --> PhotoSource
    PhotoGrid --> Selection
    PhotoGrid --> GridLayout
    PhotoGrid --> ThumbnailService
```

### The four ways to call the core

| Method of `PhotosClient` | Use it for | What is special |
|---|---|---|
| `Remote` | Every call that goes to the NAS | A refused session raises `SessionLost`, and the error still reaches the caller. |
| `Local` | Reads of the index on this PC | Works while a sync runs. A read that finds the index busy is still tried again for about three seconds, which older cores needed. |
| `Account` | Sign in, sign out, restore a session | A refusal here never raises `SessionLost`. |
| `Aside` | Ending an old session that is not the live one | Its result says nothing about the live session. |

### Kinds of `PhotoQuery`

| Kind | Where the photos come from |
|---|---|
| `Library` | The index, all photos of a space with day titles |
| `Filtered` | The index, or the NAS when a person or a place is chosen (`FilterQuery.UsesServer`) |
| `Collection` | The NAS: an album, person, place, subject, tag or the favorites |
| `Search` | The NAS |
| `Fixed` | A list given by the caller, for example the photos of a map marker |

## 3. The two apps side by side

The Windows pages are partly XAML and partly code. The Linux app has no XAML,
all screens are built in code. The structure and the names are kept the same on
purpose, so a change in one is easy to find in the other.

| Part | Windows file | Linux file | What differs and why |
|---|---|---|---|
| Start | `Program.cs` | `Program.cs` | Windows uses `AppInstance` for one app at a time, and a mutex that the installer checks. Linux uses `Platform/SingleInstance.cs`, and first calls `PrivateFiles.Protect` so that new files are only for the user. |
| App object | `App.xaml`, `App.xaml.cs` | `App.cs` | Windows always has a secret store. Linux checks `KeyringStore.IsAvailable` and keeps the secrets only in memory when there is no keyring. |
| Failed start | `StartErrorWindow.cs` | in `App.cs` | Same job. |
| Main window | `MainWindow.xaml`, `MainWindow.xaml.cs` | `MainWindow.cs` | Avalonia has no `NavigationView`, so Linux uses a `ListBox`. Questions are a `ContentDialog` on Windows, and are drawn inside the window on Linux. Linux also has Ctrl+F for search. |
| Messages | `InfoBar` of WinUI | `NoticeBar.cs` | Avalonia has no `InfoBar`. |
| Helpers for controls | styles in `App.xaml` | `Ui.cs` | Colours per theme, icons, buttons, key helpers. |
| Actions on photos | `PhotoActions.cs` | `PhotoActions.cs` | Same rules. A drag hands over a `DataPackage` on Windows (`Offer`), a `DataTransfer` on Linux (`OfferAsync`). The save windows are those of the system. |
| Sign in | `Pages/SignInPage.xaml(.cs)` | `Pages/SignInPage.cs` | Same model, same steps. |
| Library | `Pages/LibraryPage.xaml(.cs)` | `Pages/LibraryPage.cs` | Same filters and buttons. |
| Grid | `Grid/PhotoGrid.cs`, `Grid/PhotoCell.cs` | the same names | Both create only the cells near the window. Windows scrolls years with `AnnotatedScrollBar`, Linux with its own `Grid/YearBar.cs`. |
| Viewer | `Pages/ViewerPage.xaml(.cs)` | `Pages/ViewerPage.cs`, `Pages/PhotoView.cs` | Windows zooms with a `ScrollViewer`. Linux has `PhotoView` for zoom and pan. |
| Video | `MediaPlayerElement` in the viewer | `Pages/VideoPlayer.cs` | Linux uses the VLC library of the system and draws the frames itself, because a VLC window inside the app does not work on Wayland. It looks at the content of the file first and accepts only real videos. |
| Editor | `Pages/EditorPage.cs` | `Pages/EditorPage.cs` | Same steps. The picture work is in `Editing/ImageEditor.cs` of Core on Windows, in `Platform/ImageEditor.cs` on Linux. |
| Album dialogs | `AlbumDialog.cs` | `AlbumForm.cs` | Choose an album or name a new one. |
| Albums, people, places, subjects, tags | `Pages/TilesPage.cs` | `Pages/TilesPage.cs` | `GridView` on Windows, `WrapPanel` on Linux. |
| Map | `Pages/MapPage.cs` | `Pages/MapPage.cs` | Win2D on Windows, the drawing of Avalonia on Linux. Same `MapModel` and `World`. |
| Recently Deleted | `Pages/RecentlyDeletedPage.cs` | `Pages/RecentlyDeletedPage.cs` | `GridView` on Windows. Linux needs `Grid/FixedWrapPanel.cs`, which creates only visible items. |
| Settings | `Pages/SettingsPage.cs` | `Pages/SettingsPage.cs` | Same settings. |
| Secrets | `Auth/CredentialManagerStore.cs` in Core | `Platform/KeyringStore.cs` | Credential Manager, or the keyring of the desktop through libsecret. |
| Decoding pictures | Windows | `Platform/Pictures.cs`, `PictureFile.cs`, `Heif.cs`, `Exif.cs` | The drawing library on Linux cannot read HEIC, so libheif does. `Exif` reads and writes date and camera. |
| Demo library | `Demo/DemoLibrary.cs` | the same file | Debug builds only. |
| Installer | `platforms/windows/installer/setup.iss` | `platforms/linux/package/` | Inno Setup for one user, or a `.deb` and a `.rpm`. |

`platforms/linux/package` has these files: `control.in` (name and description),
`depends` and `recommends` (packages the app needs or can use, with the reason),
`mysynologyphotos.desktop` (menu entry), `metainfo.xml.in` (software center),
`mysynologyphotos.svg` (the icon, drawn in every size from here),
`mysynologyphotos.1.in` (man page), `copyright`, `lintian-overrides`, and
`licenses`. For Fedora: `mysynologyphotos.spec.in`, `rpm-requires` and
`rpm-recommends`.

## 4. How the main flows run

`MainWindow` connects everything. It makes the pages, listens to the models and
decides what is on screen. The diagrams fit both apps.

### Start and sign in

```mermaid
sequenceDiagram
    actor User
    participant W as MainWindow
    participant M as SignInModel
    participant S as AccountSecrets
    participant C as PhotosClient
    participant N as Core and NAS

    W->>M: RestoreAsync
    M->>S: LoadSession, LoadCertificate
    alt a session is remembered
        M->>C: Account(RestoreSession)
        C->>N: check the session
        N-->>M: Valid, Stage = SignedIn
    else no session
        W-->>User: sign in page
        User->>M: SubmitAsync
        M->>S: LoadCertificate(host)
        opt no approved certificate yet
            M->>C: Account(FetchCertificate)
            M-->>User: Stage = NeedsCertificate, shows the fingerprint
            User->>M: ApproveCertificateAsync
            M->>S: SaveCertificate
        end
        M->>C: Account(Login)
        opt two factor code needed
            N-->>M: CoreException.OtpRequired
            M-->>User: asks for the code
            User->>M: SubmitAsync with the code
        end
        M->>S: SaveSession, SaveDeviceToken
        M-->>W: Stage = SignedIn
    end
    W->>W: ShowStage opens the library
```

- Only `https` addresses are accepted. Neither name nor password is sent before
  the certificate is approved. After that the connection is tied to it.
- When the certificate of the NAS changes, the user is asked again with a warning.
- Without "Keep me signed in" the session and the device token are not stored.
- When the NAS is away at start, the session stays and `CanRetry` shows a button
  to try again.

### From sync to the grid

```mermaid
sequenceDiagram
    participant W as MainWindow
    participant Y as SyncModel
    participant C as PhotosClient
    participant N as Core and NAS
    participant P as PhotoSource
    participant G as PhotoGrid

    W->>Y: SyncAsync, or SyncIfDueAsync from a timer
    Y->>C: Local(CrawlProgress)
    alt the first import is not complete
        Y->>C: Remote(CrawlSpace)
        N-->>Y: progress
    else
        Y->>C: Remote(ReconcileDelta)
    end
    Y-->>W: Completed
    W->>W: Reload now if idle, else later
    W->>P: ReloadAsync
    P->>C: Local(AssetCount and DateHistogram)
    P-->>G: Restarted, LayoutChanged
    G->>G: new GridLayout, Visible gives the range
    G->>P: EnsureAsync(first, last)
    P->>C: Local(FetchAssets)
    P-->>G: ItemsLoaded
    G->>G: cells ask ThumbnailService.LoadAsync
```

- The grid reads from the index on the PC, not from the NAS, so it stays fast.
- A reload moves photos to other places. It waits while photos are selected, the
  viewer is open or a delete is running (`IsIdle` in `MainWindow`).
- `PhotoSource.Generation` goes up with every new list. A page that arrives for
  an old generation is dropped.
- The NAS gives no total for albums, favorites and searches. Such a list shows
  one place more than it has loaded, until a page comes that is not full.
  `LoadToEndAsync` finds the real end first, which Ctrl+A needs. `LoadAtAsync` is
  for the viewer: the last step wins when an earlier photo is still loading.
- Show `PhotoSource.CountText`, not `Count`. It claims only what is known: "499
  items", "about 499 items" or "200+ items". Give `ReloadAsync` the ids of photos
  that are known to have left the list, or null when it is not known which.
- A question that needs the NAS first goes through `PhotoActions.BeforeAskingAsync`.
  It shows progress with Cancel after 300 ms, and gives null after Cancel or a sign
  out. Nothing may be changed before the question is answered.
- `DeleteAsync` and `SaveCopiesAsync` take a function that loads the photos, not
  the photos. So the loading has progress and Cancel too, and a sign out while it
  runs is noticed.
- Saving copies runs beside the one change that may run. Each message of work in
  progress therefore has an owner, and ending one leaves the other on screen:
  `ShowWorking` and `EndWorking` on Windows, `ShowRunning` and `EndRunning` on
  Linux.
- The photos of a map marker are a fixed list. After each sync `MapModel.GoneAsync`
  says which of them are gone from the index, and those leave the list. A photo that
  only lost its place leaves it too. While photos are selected or the viewer is open
  this waits. It runs after every sync, because the sync that follows a delete can
  have started before it.
- The two spaces never sync at the same time. They share one `SemaphoreSlim`,
  made in `Services`.

### Opening a photo

```mermaid
sequenceDiagram
    participant G as PhotoGrid
    participant W as MainWindow
    participant V as ViewerPage
    participant T as ThumbnailService
    participant C as PhotosClient
    participant O as OriginalsStore

    G->>W: open the photo at this index
    W->>V: new ViewerPage, ShowOverlay
    V->>T: Cached, small picture at once
    V->>C: Remote(Thumbnail, size Xl)
    C-->>V: large preview
    V->>V: wait 250 ms
    V->>O: GetAsync
    O->>C: Remote(DownloadOriginal), only when not kept yet
    O-->>V: path of the original
    V->>V: show the picture or play the video
```

- The wait avoids downloads while the user goes quickly through many photos.
- After each `await` the viewer compares its version number. If the user went to
  another photo meanwhile, the old result is ignored.
- When the original cannot be decoded, the preview stays.
- `Stop` ends everything when the viewer closes.

### Delete with question and undo

```mermaid
sequenceDiagram
    actor User
    participant A as PhotoActions
    participant D as DeleteModel
    participant C as PhotosClient
    participant W as MainWindow

    User->>A: DeleteAsync(space, photos)
    A->>A: load the photos, they stay fixed from here
    A->>D: CheckAsync
    D->>C: Remote(RecycleBinStatus)
    alt bin is off, or the check failed
        D-->>A: DeleteCheck.Refuse
        A-->>User: explanation, nothing is deleted
    else
        D-->>A: DeleteCheck.Ask with a DeleteRequest
        A-->>User: question
        User->>A: Delete
        A->>D: ConfirmAsync(request)
        D->>C: Remote(RecycleBinStatus) again
        loop parts of 100
            D->>C: Remote(DeleteAssets)
        end
        D-->>A: DeleteResult: a problem or none, and the photos that are gone
        A-->>User: message with Undo
        A-->>W: LibraryChanged
    end
    opt Undo
        User->>A: Undo
        A->>D: UndoAsync
        D->>C: Remote(RecycleBinContents)
        D->>D: Match by name and size
        D->>C: Remote(RestoreRecentlyDeleted)
        A-->>W: Undone, then a sync
    end
```

- A `DeleteRequest` can only come from `CheckAsync` and works once. No code can
  delete without the check.
- The question warns when the state of the bin is not known. This is always so
  for the Shared Space, which also has no undo.
- `Match` restores a file only when name and size fit exactly one entry. It never
  guesses. It gets nothing when the core says that the list of the bin has gaps.
- When the state of the bin is not known, the files in it are read before the
  delete, and the undo leaves those alone.
- A part that fails stops the delete. The parts before it can be undone. Without
  an answer from the NAS the message says that photos may be gone, and a sync
  finds out (`DeleteResult.IsUnclear`).
- Deleting for good exists only in Recently Deleted: `RequestEmpty`, question,
  `ConfirmEmptyAsync`.

### Edit and save

```mermaid
sequenceDiagram
    actor User
    participant V as ViewerPage
    participant O as OriginalsStore
    participant E as EditorPage
    participant I as ImageEditor
    participant C as PhotosClient
    participant A as PhotoActions

    User->>V: Edit
    V->>O: GetAsync, the original
    V->>E: new EditorPage, PrepareAsync
    E->>I: RenderAsync, small preview
    User->>E: turn, crop, save
    E->>I: RenderAsync, full size JPEG
    E->>C: Remote(SaveEditedPhoto) with a new name
    E-->>V: Closed(true)
    V->>A: CopySavedAsync, message and sync
```

- The original is never changed. `EditedCopy.FileName` makes a new name, and the
  core puts the copy in the folder Edited.
- When the original cannot be decoded, there is no editing. A preview is never
  saved as if it were the original.
- While `IsSaving` is true the window does not close. With unsaved changes
  (`IsChanged`) it asks first.

### Saving a copy

`PhotoActions.SaveCopiesAsync` gets each original from `OriginalsStore` and hands
it to `SafeCopy`:

- The copy is written to `.<random>.part` in the folder of the user, flushed to
  the disk, and only then gets its name. So a file with the right name is complete.
- `AsNew` never replaces a file: the second one becomes "name (2)". `To` replaces
  one only when the save window asked the user about it.
- An app that is killed meanwhile can leave the `.part` file, or an empty file
  that had taken the name already (NET-5 in `TODO.md`).

A drag takes at most 100 items (`DragLimit` in `PhotoActions.cs`).

### Session lost

```mermaid
sequenceDiagram
    participant X as any page or model
    participant C as PhotosClient
    participant W as MainWindow
    participant M as SignInModel

    X->>C: Remote(...)
    C-->>C: CoreException.Auth, on a worker thread
    C->>W: SessionLost
    W->>M: SessionLost, moved to the UI thread
    M->>M: removes the stored session
    M-->>W: Stage changes
    W->>W: ShowStage
    W->>W: stops timers, closes viewer and question
    W->>W: Forget on sync, trash, delete, originals. Clear on thumbnails
    C-->>X: the error, which X handles as usual
```

- `PhotosClient` counts sign ins. A late refusal of the old session does not end
  the new one.
- Sign out takes the same way through `ShowStage`. Nothing of the old account may
  stay on screen or in memory.
- `SignOutAsync` removes the stored session before it waits for the NAS. A lost
  session can show the sign in page during that wait. When somebody has begun to
  sign in there (`_attempts`), the late end changes nothing on the page.
- When an edit was open, a message says whether it may have been saved.

## 5. Threads, lifetime and storage

### Threads

- `PhotosClient` runs all calls on worker threads. Do not call `IPhotosCore`
  directly from a page. The one exception is `PhotoscoreMethods.CoreVersion` in
  Settings, which only returns a text.
- `PhotoSource`, `Selection`, `ThumbnailService` and all pages belong to the UI
  thread. They have no locks.
- `SessionLost` comes from a worker thread. `MainWindow` moves it over with
  `DispatcherQueue.TryEnqueue` on Windows and `Dispatcher.UIThread.Post` on Linux.
- `SyncModel` gets progress from the core on another thread and posts it to the
  thread that started the sync.
- `OriginalsStore` works on worker threads and can be called from any thread.
- Rendering a picture for saving is slow. It runs in `Task.Run`.
- `KeyringStore` has its own thread and a time limit, because a keyring can wait
  for the user or hang.

### Lifetime

- `Services` is made once at start and lives until the end. So do `PhotosClient`
  and the models.
- `LibraryPage`, its `PhotoSource` and `SignInPage` live as long as the window. The other pages
  are made new each time.
- After every `await` in a page, check that the result is still wanted: the
  photo, the list or the account may have changed. The existing code uses
  `_version`, `_stopped`, `Generation` and `DeleteModel.Account` for this.
- Every class that keeps something of the account has `Forget` or `Clear`, and
  `ShowStage` calls it. A new class of this kind needs the same.
- Grid cells are used again for other photos. A cell must drop its old picture
  when it gets a new photo.

### Where things are kept

| What | Windows | Linux |
|---|---|---|
| Session, device token, approved certificate | Credential Manager, entries `MySynologyPhotos/...` | Keyring of the desktop. Without one, only in memory. |
| Folder of the app | `%LOCALAPPDATA%\MySynologyPhotos` | `~/.local/share/MySynologyPhotos`, private to the user |
| Settings | `settings.json` in it | the same |
| Index | `db` | the same |
| Thumbnails on disk | `cache`, managed by the core | the same |
| Originals | `cache/originals`, up to the limit in Settings | the same |
| Copies for other programs | `cache/opened`, removed at the next start | the same |
| Last unexpected error | `last-error.txt`, only the latest one | the same |
| One app at a time | nothing on disk | lock file and socket in the runtime folder of the user |

Sign out removes the session, the index, the thumbnails and the originals. The device token and the
approved certificate stay. The argument `forget` removes everything. The Windows
uninstaller starts the app with it after a question. On Linux the user runs
`mysynologyphotos forget`.

## 6. Tests

| Project | Covers | Main files |
|---|---|---|
| `platforms/windows/tests/MySynologyPhotos.Tests` | Core, on Windows and Linux | `SignInTests.cs`, `LibraryTests.cs` (grid, list, sync, selection, filters, map, settings), `DeleteTests.cs`, `EditingTests.cs` (originals and copies), `SafeCopyTests.cs`, `CollectionsTests.cs` (albums and favorites), `OneAtATimeTests.cs`, `RealCoreTests.cs` (the real native library) |
| the same, Windows only | Windows parts of Core | `CredentialManagerTests.cs`, `ImageEditorTests.cs` |
| `platforms/linux/tests/MySynologyPhotos.Linux.Tests` | The files in `Platform` | `KeyringTests.cs`, `PicturesTests.cs`, `ExifTests.cs`, `ImageEditorTests.cs`, `SingleInstanceTests.cs` |
| `platforms/linux/tests/MySynologyPhotos.Linux.ScreenTests` | All Linux screens with mouse and keys, without a display | `ScreenTests.cs`, `SelectAllTests.cs`, `AlbumTests.cs`, `ChangeTests.cs`, `HevcTests.cs`, with helpers in `Screen.cs` and `SlowCore.cs` |

Useful helpers in the first project:

- `FakeCore` in `Fakes.cs` is a core that only does what the test sets up. Every
  other call fails, so no test can reach a NAS.
- `MemorySecrets` and `Make` in the same file: a secret store in memory, and
  short ways to make photos.
- `UiThread.Run` runs a test on one thread, like the UI thread of the app. Tests
  of `PhotoSource` and `SyncModel` need it.

The gate is `pwsh scripts/ci/ci.ps1 all` on Windows and
`scripts/linux/docker.sh scripts/linux/test.sh` for Linux. They also drive the
real programs, with `scripts/windows/test-ui.ps1` and `scripts/linux/test-ui.sh`.
All test commands are listed in [windows.md](../platforms/windows.md) and
[linux.md](../platforms/linux.md).

Tests run in Debug and Release because mistakes at the border to the native
library may show in only one of them. The Linux tests of the keyring need
`scripts/linux/with-keyring.sh`, which makes a keyring for the test. `test.sh`
does this by itself.

### The made up library

`DemoLibrary` is a pretend NAS with 20,000 photos and videos. It needs no network
and uses a folder of its own in the folder for temporary files, never the real
data. It exists only in Debug builds.

Windows:

    pwsh scripts/windows/build-app.ps1 -Configuration Debug
    build\windows\dotnet\bin\MySynologyPhotos.App\debug_win-x64\MySynologyPhotos.exe demo

Linux, on a PC with the build tools:

    scripts/linux/build.sh debug
    build/linux/dotnet/bin/MySynologyPhotos.Linux/debug_linux-x64/MySynologyPhotos demo

Type any address (`demo-nas` will do), name and password. The code is 123456.

| Arguments | What they show |
|---|---|
| `demo` | A first sign in |
| `demo away` | A remembered session, and a NAS that does not answer the first time |
| `demo full-bin` | 3,000 items in Recently Deleted |

It can also be slow or away. While one of these files is in its cache folder:

| File | What happens |
|---|---|
| `hold-pages` | Later pages of a list and of the library do not come |
| `fail-pages` | Later pages of a list fail |
| `hold-changes` | Changes to albums and favorites wait |
| `hold-bin` | The check of the recycle bin waits |
| `new-photo` | The next sync finds one photo more |

`test-ui.ps1` makes these files. The tests of the Linux screens use `SlowCore`
instead.

## 7. Where do I change X

Files in Core and the shared files count for both systems.

| Change | Shared | Windows | Linux |
|---|---|---|---|
| Text of an error from the NAS | `CoreErrors` in `PhotosClient.cs` | | |
| Name of the secret store in messages | `Words.cs` | | |
| A new setting | `AppSettings.cs` | `Pages/SettingsPage.cs` | `Pages/SettingsPage.cs` |
| Sign in steps or rules | `Auth/SignInModel.cs` | `Pages/SignInPage.xaml(.cs)` | `Pages/SignInPage.cs` |
| How often a sync runs | `AutomaticInterval`, `MinimumInterval` in `Library/SyncModel.cs` | timer in `MainWindow.xaml.cs` | timer in `MainWindow.cs` |
| A new filter | `FilterQuery` and `PhotoSource` in `Library/PhotoSource.cs` | `Pages/LibraryPage.xaml(.cs)` | `Pages/LibraryPage.cs` |
| A new page in the navigation | `PhotoQuery` or `TileKind` if it lists photos | `MainWindow.xaml`, `Navigate` in `MainWindow.xaml.cs`, a file in `Pages` | `Navigate` in `MainWindow.cs`, a file in `Pages` |
| Size, gaps and day titles of the grid | `Library/GridLayout.cs` | `Grid/PhotoGrid.cs` | `Grid/PhotoGrid.cs` |
| Look of one photo in the grid | | `Grid/PhotoCell.cs` | `Grid/PhotoCell.cs` |
| Rules for selecting | `Library/Selection.cs` | `Grid/PhotoGrid.cs` for the mouse | `Grid/PhotoGrid.cs` for the mouse |
| A shortcut for the whole window | | `OnShortcut` in `MainWindow.xaml.cs` | `MainWindow.cs` |
| A key in the viewer | | `OnKey` in `Pages/ViewerPage.xaml.cs` | `Pages/ViewerPage.cs` |
| An entry in the photo menu | | `Pages/LibraryPage.xaml.cs`, `PhotoActions.cs` | `Pages/LibraryPage.cs`, `PhotoActions.cs` |
| Question or rule before a delete | `Trash/DeleteModel.cs` | | |
| Albums and favorites | `Library/Collections.cs` | `PhotoActions.cs`, `Pages/TilesPage.cs` | `PhotoActions.cs`, `Pages/TilesPage.cs` |
| Recently Deleted | `Trash/RecentlyDeletedModel.cs` | `Pages/RecentlyDeletedPage.cs` | `Pages/RecentlyDeletedPage.cs` |
| Rows of the info panel | `Library/AssetInfo.cs` | | |
| A new edit, for example brightness | `Editing/Crop.cs` for arithmetic | `Editing/ImageEditor.cs` in Core, `Pages/EditorPage.cs` | `Platform/ImageEditor.cs`, `Pages/EditorPage.cs` |
| Name of an edited copy | `EditedCopy` in `Editing/Crop.cs` | | |
| Support for another picture format | file endings in `Library/OriginalsStore.cs` | comes from Windows | `Platform/PictureFile.cs` |
| Video playback | | `Pages/ViewerPage.xaml(.cs)` | `Pages/VideoPlayer.cs` |
| Thumbnails in memory | `ThumbnailService.cs` | | |
| Outlines or cities on the map | `scripts/windows/build-map-data.mjs` makes `world.bin` | `Pages/MapPage.cs` for drawing | `Pages/MapPage.cs` for drawing |
| Colours | | `App.xaml` | `Ui.cs` |
| Use a new function of the core | `PhotosCore.g.cs` through `build-core.ps1`, then `DemoCore` in `Demo/DemoLibrary.cs` | | |
| A system library the app needs | | project file of the app | `platforms/linux/package/depends` and `scripts/linux/Dockerfile` |
| Version | | `<Version>` in `MySynologyPhotos.App.csproj` | `<Version>` in `MySynologyPhotos.Linux.csproj` |
| Installer or package | | `installer/setup.iss`, `scripts/windows/installer.ps1` | `platforms/linux/package`, `scripts/linux/package.sh` |

### Adding a function of the core, step by step

1. Write and export it in `core/photoscore`, with tests there.
2. Run `scripts/windows/build-core.ps1` on Windows. It builds the library and
   writes `PhotosCore.g.cs` new.
3. Add the function to `DemoCore`. The Debug builds fail until this is done,
   because `DemoCore` implements the whole interface.
4. Call it through `PhotosClient.Remote` or `PhotosClient.Local`.
5. Test it with `FakeCore`, then run the tests of both systems.
6. The Mac app has its own bindings. See [architecture.md](../architecture.md).

### Surprises of the two UI systems

Measured while building the screens. They cost time once.

- **Linux, text boxes:** a dialog that takes the `KeyDown` of a text box stops
  the text, because on X11 Avalonia writes the letter only when nobody took the
  key. The headless tests do not show it, so a test looks at
  `KeyEventArgs.Handled`.
- **Linux, forms in a dialog:** make them a `Decorator`, not a `UserControl`. The
  content of a `UserControl` is in the window only after the next layout, so it
  cannot have the focus at once.
- **Linux, Shift+F10:** Avalonia knows only the menu key on X11. `MainWindow`
  handles Shift+F10 itself.
- **Both, dialogs from a menu:** focus the control the menu was about first.
  Otherwise the dialog gives the keyboard back to a menu item that is gone.
- **Both, a list that loads again:** its cells get other places. A test, and
  also a click handler, must look the photo up again and not keep the cell.
- **Linux, Enter in a list:** the list selects the item first and passes the key
  on. The dialog accepts only what was chosen before the key, or the photos would
  go into an album the user never picked.
- **Windows, menus in tests:** they close when another program takes the focus.
  Always use `Use-Menu` or `Use-More` in `test-ui.ps1`, with the checks of the open
  menu in `-Check`. They open a menu again that closed too early, and choose once.
  The last line of the test says how often that was needed. More than 0 deserves a
  look. Do not type in other windows while the test runs.
- **Windows, messages in tests:** `Assert-Toast` waits, and a covered message comes
  back after 12 seconds. `Find-Text` proves that a message is there now.
- **Windows, scrolling in the grid:** read `Offset` in `PhotoGrid`, not
  `_scroll.VerticalOffset`. After a scroll to the top WinUI reports the old place
  for some frames, and a new list would load its photos there.
- **Linux, the keyboard after opening a list:** `OpenByHand` in `MainWindow` gives
  the grid the keyboard. `OpenFrom` does not, because it also runs when the user
  empties the search box and types on.
- **Linux, a missing video decoder:** VLC reports no error. `VideoPlayer` treats no
  picture after 3 seconds of playing as one.
- **Linux, the size of a video:** VLC names the padded size, with rows that only
  fill up. `VisibleSize` in `VideoPlayer` corrects it.
- **Linux, a message whose button is gone:** the keyboard goes back to the photos
  or the viewer. Otherwise nothing would have it.
- **Windows, opening a menu:** UI Automation opens a context menu with
  `IUIAutomationElement3.ShowContextMenu`, without mouse or keyboard. .NET has no
  method for it, so `test-ui.ps1` calls the COM function itself.
- **Linux, breaking code on purpose in the container:** `docker.sh` copies files
  with their old dates. After you undo a change inside the volume, `touch` the
  file, or the next build keeps the broken program.

## 8. Rules that are easy to break

1. **Shared code must suit both systems.** Core, `Services.cs`,
   `ThumbnailService.cs` and `DemoLibrary.cs` are compiled for Windows and Linux.
   Run both test suites after a change. A fix for one system goes into its app,
   or into `#if WINDOWS`. The same holds for the Rust core, which the Mac app
   uses too.
2. **Keep the two apps equal.** A change to one page usually belongs in the page
   of the same name in the other app.
3. **Never block the UI thread.** No `.Result` and no `.Wait()`. Use `Local` or
   `Remote` for the core and `Task.Run` for files and pictures.
4. **Touch controls and lists only on the UI thread.** Events of `PhotosClient`
   come from other threads.
5. **Check again after `await`.** The user may have signed out or gone on.
6. **Never edit `PhotosCore.g.cs`.** It is generated. Commit it together with the
   change in the core. `build-core.ps1 -CheckBindings` finds an old one, and the
   gate runs that check.
7. **No delete without `DeleteModel` or `RecentlyDeletedModel`.** They hold the
   check and the question. Do not call `DeleteAssets` or `EmptyRecentlyDeleted`
   from a page.
8. **The original is never changed.** Edits become new files. Other programs get
   copies that are read only, never the file in the cache.
9. **An index is not a photo.** The place in the list changes with a reload. Get
   the photos with `PhotoSource.ResolveAsync` before you act on a selection.
10. **No secrets in files.** They go through `ISecretStore`. When it fails, the
    user signs in again. There is no other place to put them.
11. **No user data in logs or messages for developers.** No addresses, names,
    file names or tokens. Only `last-error.txt` is written, and only for
    unexpected errors. Use the demo library for screenshots and reports.
12. **Do not loosen the certificate rule.** No switch to skip the check, and no
    `http`.
13. **Ids for tests are part of the screens.** The UI tests find controls by
    their automation id. When you rename one, change the tests too.
14. **Check user files as if they were hostile.** On Linux the app opens pictures
    and videos with system libraries. Keep the size limits in `PictureFile` and
    the content check in `VideoPlayer`.
15. **Do not change fixed names.** The `AppId` in `setup.iss`, the mutex
    `MySynologyPhotos.Running` and the names of the secrets connect old and new
    versions.

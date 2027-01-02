# The Rust core

This guide is for a developer who takes over `core/`. It explains what is where, how the main flows run, and how to change things safely.
Read [the architecture page](../architecture.md) first for the whole picture. The commands below run from the repo root.

Contents: [crates](#1-crates), [files](#2-files), [flows](#3-main-flows), [database](#4-the-sqlite-index), [FFI](#5-the-ffi-surface), [safety rules](#6-safety-rules), [platform code](#7-platform-specific-code), [API quirks](#8-quirks-of-the-synology-api), [tests](#9-tests-and-debugging).

## 1. Crates

The Cargo workspace manifest is `Cargo.toml` at the repo root. It has five members.

```mermaid
flowchart TD
    Apps["Apps: Swift and C#"] -->|UniFFI| photoscore
    photoscore["photoscore<br/>the facade, PhotosCore"]
    sync["sync-engine<br/>crawl and reconcile"]
    api["synology-api<br/>HTTP client for DSM"]
    db["persistence<br/>SQLite index"]
    models["models<br/>shared types and CoreError"]
    photoscore --> sync
    photoscore --> api
    photoscore --> db
    photoscore --> models
    sync --> api
    sync --> db
    sync --> models
    api --> models
    db --> models
```

- The apps call only `photoscore`. They also see the types of `models`.
- `synology-api` keeps no session state. Every call receives the session id, the token and the API version.
- `persistence` never uses the network.
- `sync-engine` declares a dependency on `synology-api`, but its code reaches the NAS only through its own `PageSource` trait. `photoscore` implements that trait with `ApiPageSource`. This is why sync can be tested without HTTP.

A few words used below:

| Word | Meaning |
| --- | --- |
| DSM | The operating system of the NAS |
| `sid` | The session id, sent as `_sid` |
| SynoToken | A second token of the session, sent as the header `X-SYNO-TOKEN` |
| `id` | The item id. Used to list and delete |
| `unit_id` | A different id of the same photo. Used for thumbnails and downloads |
| `cache_key` | A text from the NAS that changes when the photo changes |
| Space | `Personal` (`SYNO.Foto.*`) or `Shared` (`SYNO.FotoTeam.*`) |

## 2. Files

### models

| File | What it holds |
| --- | --- |
| `core/models/src/lib.rs` | All shared types: `Connection`, `Session`, `Asset`, `Album`, `RecycleItem`, `CrawlProgress`, `DayCount`, `CertInfo`, `CoreError` and more. No I/O. One function with logic: `media_kind_from_filename` |
| `core/models/uniffi.toml` | Settings for the C# generator |

### synology-api

All files are in `core/synology-api/src/`.

| File | What it holds |
| --- | --- |
| `lib.rs` | The list of modules and what the crate exports |
| `transport.rs` | `Transport` (HTTP client, base URL, a gap of at least 150 ms between its requests), `build_client` (certificate rules), `normalize_host`, `fetch_server_cert_der`, `PinnedCertVerifier`, `network_error` |
| `auth.rs` | `login`, `logout` |
| `info.rs` | `probe_capabilities` (which APIs and versions the NAS offers), `pin_version` |
| `envelope.rs` | Decodes the JSON around every answer and maps error codes: `decode_envelope`, `decode_write_success`, `map_error_code`, `map_file_station_error_code`, `map_binary_or_error` |
| `namespace.rs` | API names per space, for example `browse_item_api` |
| `browse.rs` | Lists of photos and albums: `list_items_page` (used by sync), `list_items` (strict), `list_items_filtered` with `CollectionFilter`, `filter_items`, `search`, `search_filtered`, `list_albums`, `list_album_items` |
| `discovery.rs` | `list_people`, `list_places`, `list_tags`, `list_subjects` |
| `search_filter.rs` | `search_facets` |
| `thumbnail.rs` | `fetch_thumbnail` |
| `download.rs` | `download_original`. Writes each part to its target as it arrives |
| `upload.rs` | `upload_file`. Only adds files |
| `delete_item.rs` | `permanent_delete`: removes photos from the library |
| `recycle.rs` | The recycle bin through File Station: `walk_recycle_photos`, `restore_recycle_item`, `delete_recycle_item`, `recycle_thumbnail`, `recycle_bin_status`, `trigger_reindex`, `ensure_recycle_photos_path` |
| `album_write.rs` | `create_album`, `add_items`, `remove_items`, `delete_album`. None of them changes a photo |
| `favorite.rs` | `set_favorite`: a mark in Synology Photos, not in the file |

### persistence

All files are in `core/persistence/src/`. Each adds methods to the one type `Store`.

| File | What it holds |
| --- | --- |
| `lib.rs` | `Store`, `Store::open_at`, `Store::open_in_memory` |
| `schema.rs` | The tables (`BASE_DDL`), the migrations (`STEPS`, `run_migrations`) and `map_sql` |
| `assets.rs` | Photo rows: `upsert_assets`, `fetch_assets`, `filter_assets`, `filter_count`, `located_assets`, `date_histogram`, `delete_assets`, `delete_assets_not_in` |
| `albums.rs` | `upsert_album`, `fetch_albums`. Nothing fills this table yet |
| `sync_state.rs` | `SyncStateRow`, `load_sync_state`, `save_cursor`, `set_crawl_complete`, `crawl_progress` |
| `app_state.rs` | `get_app_state`, `set_app_state`: a small key and value store |
| `account.rs` | `bind_account`, `account_identity`: ties the index to one account |

### sync-engine

All files are in `core/sync-engine/src/`.

| File | What it holds |
| --- | --- |
| `lib.rs` | `PageSource`, `AssetPage`, `ListedPage`, and `PageGuard`, which stops endless paging |
| `crawl.rs` | `Crawler`: the first full read. `ProgressSink` reports progress |
| `delta.rs` | `DeltaReconciler`: finds new, changed and removed photos |

### photoscore

| File | What it holds |
| --- | --- |
| `core/photoscore/src/lib.rs` | `PhotosCore`, `core_version`, `FfiCrawlObserver`, the file caches, and its tests. The exported methods come first, the private helpers after them |
| `core/photoscore/src/recycle_listing.rs` | `RecycleListing`: keeps one walk of the recycle bin for up to 30 seconds, so that paging does not walk it again. Only for display |
| `core/photoscore/src/temp_sweep.rs` | At the start of the core: removes originals that old versions left in the system temp folder, and partial downloads (`.tmp-*`) older than a day from the cache |
| `core/photoscore/src/bin/uniffi-bindgen.rs` | The generator for the Swift bindings |
| `core/photoscore/uniffi.toml` | Names for the generated Swift and C# code |

### State inside PhotosCore

| Field | Purpose |
| --- | --- |
| `store` | The database. `None` while a sync has taken it out |
| `reader` | A second connection to the same database, for all local reads. Always there |
| `live` | The current session (`Live`): connection, session, API versions, account |
| `trash_lock` | Lets one delete, restore or empty run at a time |
| `pending_local_deletes` | Rows still to be removed locally after a delete on the NAS |
| `recycle_listing` | The kept walk of the recycle bin |

If you need two locks, take `store` before `reader`, `store` before `live`, `store` before `pending_local_deletes`, and `live` before `recycle_listing`.
Never hold `store` or `live` across an `.await`.

`Store` cannot be shared between threads. `run_with_store` therefore takes it out, runs the sync on its own thread, and puts it back, also after a panic.
Local reads go through `reader` (`read_index`) and see each page as soon as the sync has written it. SQLite runs in WAL mode, so a reader never waits for the writer.
A second sync during that time fails with `CoreError::Storage` and the text "store busy".

## 3. Main flows

### Sign in

```mermaid
sequenceDiagram
    participant A as App
    participant P as PhotosCore
    participant N as NAS
    A->>P: fetch_certificate(host)
    P->>N: TLS handshake only, no request
    N-->>P: certificate
    P-->>A: CertInfo with fingerprint and subject
    Note over A: The user approves. The app stores the certificate.
    A->>P: login(connection with pinned certificate, name, password)
    P->>N: SYNO.API.Auth login, in the POST body
    N-->>P: error 403, a code is needed
    P-->>A: CoreError OtpRequired
    A->>P: login(..., otp_code)
    P->>N: login with enable_device_token=yes
    N-->>P: sid, SynoToken, device token
    P->>N: SYNO.API.Info query, the API versions
    P->>P: bind the index to this account
    P-->>A: Session
    Note over A: The app stores the session and the device token.
```

- `fetch_certificate` accepts any certificate, because it only reads it. It sends no request and no secret.
- With `Connection.pinned_cert_der` set, `build_client` accepts exactly that certificate and no other. A renewed certificate then looks like a network error. The app has to call `fetch_certificate` again and compare.
- Without a pinned certificate the normal system rules apply. `allow_untrusted_tls` switches the checks off and is for development only.
- The core stores no secrets. The app keeps them in the secret store of its system.
- `Session.device_did` is the device token. Pass it as `device_token` next time and DSM asks for no code. If DSM no longer accepts it, the answer is `OtpRequired` again.
- At the next start the app calls `restore_session`. It reads the API versions, then lists one photo to prove that the session still works. It returns `Valid` or `Expired`. A network error stays an error, so the app can keep the session and try later.
- A code works once. So `login` first waits until no sync of another account holds the index (`wait_for_index`, up to 15 seconds), and only then sends it. The same account can sign in at any time.
- If the NAS does not answer the question about versions within 5 seconds, sign in still works, with the versions written in the code. The question comes before the index changes to the new account. After that change nothing may wait until the new session is in place.
- `bind_index_to_account` compares the address and user name with those of the index. For another account it empties the index and the file caches, with the same steps as a sign out.
- A sign out empties the index too. It writes the file `index-clear-due` beside the database, clears the rows, the crawl position, the queued row removals and both file caches, and then removes the file. If a sync has the store at that moment, or something cannot be removed, the file stays and the clear is finished when the sync ends, at the next sign in or at the next start. Until then no sync starts and nobody signs in.
- That clear overwrites the rows (`secure_delete`) and empties the log, because a plain delete leaves names readable in the database file.
- Call `sign_out` only when the user signs out. For a session that expired it would throw the index away.

### First crawl and later reconciles

```mermaid
sequenceDiagram
    participant A as App
    participant P as PhotosCore
    participant S as sync-engine
    participant N as NAS
    participant D as SQLite
    A->>P: crawl_progress(space)
    alt first crawl is not complete
        A->>P: crawl_space(space, observer)
        loop pages of 200
            S->>N: Browse.Item list from the saved offset
            S->>D: upsert_assets, then save_cursor
            S-->>A: observer.on_progress
        end
        S->>D: set_crawl_complete
    else complete
        A->>P: reconcile_delta(space)
        loop all pages of 200
            S->>N: Browse.Item list
            S->>D: write new and changed rows
        end
        S->>S: is the number of removals plausible?
        S->>D: delete_assets_not_in
    end
    P-->>A: CrawlProgress
```

- A crawl saves its place after each page, so a stopped crawl continues there. Once complete, `crawl_space` does nothing.
- A page with fewer items than asked for is the last one. The code counts what the server sent (`raw_count`), not what could be decoded.
- A photo without a `cache_key` is still being prepared by the NAS. Its id goes into `skipped_ids`. It is not stored yet, but its row is not removed either.
- "Delta" does not mean that less is read. `reconcile_delta` lists the whole library and writes only the differences. Of the local rows it holds only the ids, and reads the rows page by page, because all rows of a large library take over 100 MB.
- A row counts as changed when `server_version` differs. The NAS used for development sends no version, so `is_changed` compares all fields. It never compares with a clock.
- An id that was there at the start of a reconcile and has no row now was deleted by the user meanwhile. A page that the NAS made before that can still list it, so it is skipped and not written back.
- Rows missing on the server are removed locally. `sweep_is_plausible` refuses this when the list is empty. In a space with 100 or more rows it also refuses to drop more than 20 percent, unless the next reconcile sees the same list again.
- Before a sync starts, `run_with_store` checks that the index still belongs to the account of that session.

### Thumbnails and originals

```mermaid
sequenceDiagram
    participant A as App
    participant P as PhotosCore
    participant F as cache_dir
    participant N as NAS
    A->>P: thumbnail(space, unit_id, cache_key, size)
    P->>F: is there a file in thumbs?
    alt yes
        F-->>P: bytes
    else no
        P->>N: SYNO.Foto.Thumbnail get
        N-->>P: image, or an error page
        P->>F: write a temp file, then rename it
    end
    P-->>A: ThumbnailData with path and bytes
    A->>P: download_original(space, unit_id, cache_key)
    P->>N: SYNO.Foto.Download download
    P->>F: write a temp file as it arrives, then rename it
    P-->>A: path of the file
```

- The file name is a hash made by `cache_digest`. No text from the NAS becomes part of a path. A new `cache_key` gives a new name, so an old picture is never shown for a changed photo.
- An ordinary request may take 30 seconds. A download has no limit for the whole file, but fails after 30 seconds without a byte. An upload gets a minute and a second more for every 50 kB.
- A download over plain http without a length and without chunks is refused, because one that was cut off would look complete. The apps use https, where a cut is always an error.
- `delete_assets_not_in` with an empty list removes nothing: a listing that brought nothing must not read as "every photo is gone".
- An error page is never taken for a file. `body_kind` in `envelope.rs` looks at the `Content-Type` and at the first bytes. An empty original is refused too.
- `thumbnail` reads its cache first. `download_original` does **not**: every call downloads again. Keeping originals is the job of the app. For Windows and Linux see `OriginalsStore.cs`.
- The core has no size limit for these folders. It empties both at sign out and when the account changes. A download that ends after the sign out is refused (`keep_in_cache`), so no file of the old account comes back.
- `video_playback_source` downloads the whole video and returns a local path. Streaming does not work, see section 8.

### Delete, undo and restore

```mermaid
sequenceDiagram
    participant A as App
    participant P as PhotosCore
    participant N as NAS
    participant D as SQLite
    Note over A: Ask the user first.
    A->>P: delete_assets(space, ids)
    P->>N: SYNO.Core.User.Home get
    alt recycle bin is off
        P-->>A: CapabilityUnavailable, nothing deleted
    else on, or unknown
        P->>N: Browse.Item delete
        N-->>P: success, the file is now in the recycle bin
        P->>D: remove the rows, or queue that
        P-->>A: Ok
    end
    Note over A: Undo or Restore
    A->>P: fetch_recently_deleted(offset, limit)
    P->>N: File Station list, all folders of the bin
    P-->>A: list of RecycleItem
    A->>P: restore_recently_deleted(paths)
    loop each path
        P->>N: File Station move to the original folder
        P->>N: list until the file has left the bin
    end
    P->>N: SYNO.Foto.Index reindex
    P-->>A: Ok
```

- The database changes only after the NAS confirmed the delete. If a sync holds the database, `reader` removes the rows at once, and `pending_local_deletes` repeats it after the sync, which may have listed the photos before the delete.
- The core has no undo method. The app remembers the last delete, finds the files with `recycle_bin_contents` and calls `restore_recently_deleted`. The bin knows only file names, no photo ids. `complete` is false when the list has gaps (more than 5000 files, a folder that is too deep or cannot be read, a count of the NAS that does not fit), and then the apps restore nothing and keep the undo for another try. See `DeleteModel.cs` (Windows and Linux) and `DeleteController.swift` (macOS).
- A delete, restore or empty that waited for `trash_lock` checks that the same account is still signed in (`ensure_account_is_still`). If not, it does nothing and returns an `Auth` error.
- File Station only queues a move. `wait_until_gone_from_recycle` checks for about 20 seconds whether it happened.
- A restore never overwrites. If the old folder already has a file with that name, it stops.
- A restored photo appears after the NAS has indexed it and a reconcile has run.
- A restore of several files stops at the first error and says how many were done (`with_partial_progress`).
- `empty_recently_deleted` is final. It checks all paths before the first delete, and asks File Station whether each one is a file.

### Saving an edited copy

```mermaid
sequenceDiagram
    participant A as App
    participant P as PhotosCore
    participant N as NAS
    Note over A: The app renders the edit as a new JPEG.
    A->>P: save_edited_photo(filename, jpeg)
    P->>N: File Station upload to the Edited folder, overwrite=false
    alt the name exists
        N-->>P: success, but blSkip is true
        P-->>A: UnexpectedResponse, nothing stored
    else stored
        P->>N: SYNO.Foto.Index reindex
        P-->>A: Ok, also when only the reindex failed
    end
```

The folder is the constant `EDITED_PHOTOS_FOLDER`. The core never sends the name of the original in this flow. The app chooses a name that is not in use.

## 4. The SQLite index

The file is `photos.sqlite` in the `db_dir` given to `PhotosCore::new`. It is a copy of what the NAS knows. If it is lost, a new crawl rebuilds it.

| Table | Purpose |
| --- | --- |
| `assets` | One row per photo or video. Unique by `space` and `server_id` (the item id). Holds `unit_id`, `cache_key`, name, dates, size, EXIF, rating, video data and GPS |
| `albums` | Prepared for later. The apps read albums live from the NAS |
| `sync_state` | One row per space: whether the first crawl is complete, its place, the expected total, and times |
| `app_state` | Values per space and key. Today only `reconcile_pending_sweep`, the fingerprint of a refused list |
| `schema_meta` | `schema_version` for people to read, and `account_identity` |

`space` is 0 for Personal and 1 for Shared. `media_kind` is 0 photo, 1 video, 2 unknown. Times are Unix seconds.
`in_trash` and `trashed_at` belong to an older design. Nothing sets them now, but the reads still filter on `in_trash = 0`.
`idx_assets_space_taken` has the same order as the grid query. Keep the two in step, or every page needs a sort. A test checks this.

### Migrations

The version is in `PRAGMA user_version`. When the database opens, `run_migrations` creates missing tables with `BASE_DDL` and then runs each newer entry of `STEPS`, all in one transaction.

| Version | Change | Full crawl again |
| --- | --- | --- |
| 1 | `unit_id` | yes |
| 2 | `in_trash`, `trashed_at` and their index | no |
| 3 | Rating, description, EXIF and video columns | yes |
| 4 | `latitude`, `longitude` | yes |
| 5 | Clears old trash flags | no |

A database from a newer app is refused and left unchanged.

### Adding a column

1. Add the column to `BASE_DDL`, for new databases.
2. Write a function that adds it to an old database. Copy `add_location_columns_if_missing`: it checks with `PRAGMA table_info` first, because new databases already have the column.
3. Append a `MigrationStep` with the next number. Never change or renumber an old step.
4. Set `requires_recrawl: true` if only the NAS knows the value. Without it, old rows keep the default for ever.
5. Create an index on the new column inside the step, not in `BASE_DDL`. `BASE_DDL` runs first, when an old table does not have the column yet.
6. In `assets.rs` update `upsert_asset`, `ASSET_SELECT_COLUMNS` and `row_to_asset`. The order of the last two must match.
7. Add the field to `Asset` and its `Default` in `models`, and fill it in `asset_from_value` in `browse.rs`. This also changes the bindings, see section 5.
8. Add tests like `migration_v3_to_v4_adds_location_columns_defaulted_and_is_idempotent` and `v3_to_v4_migration_resets_crawl_barrier_for_completed_space`.

A whole new table needs only `CREATE TABLE IF NOT EXISTS` in `BASE_DDL`. If it holds data of one account, also empty it in `bind_account`.

## 5. The FFI surface

UniFFI turns the exported Rust code into Swift and C#. There is no `.udl` file. The attributes in the code are the definition. Names change to the style of the language: `fetch_assets` is `fetchAssets` in Swift and `FetchAssets` in C#.

Methods with `async` need the network. Methods without it read only the database.

| Group | Methods of `PhotosCore` |
| --- | --- |
| Start | `new`, and the free function `core_version` |
| Session | `fetch_certificate`, `login`, `restore_session`, `end_session`, `sign_out`, `probe_capabilities` |
| Sync | `crawl_space`, `reconcile_delta`, `crawl_progress` |
| Local reads | `asset_count`, `fetch_assets`, `located_assets`, `filter_assets`, `filter_count`, `date_histogram`, `fetch_local_albums` |
| Collections, live | `fetch_albums`, `fetch_people`, `fetch_places`, `fetch_subjects`, `fetch_tags`, `fetch_assets_for`, `filter_items_remote` |
| Search, live | `search_assets`, `search_assets_filtered`, `fetch_search_facets` |
| Files | `thumbnail`, `download_original`, `video_playback_source` |
| Albums and favorites | `create_album`, `add_to_album`, `remove_from_album`, `delete_album`, `set_favorite`. Personal space only |
| Edit | `save_edited_photo` |
| Delete and recycle bin | `delete_assets`, `recycle_bin_status`, `fetch_recently_deleted`, `recycle_bin_contents`, `recycle_thumbnail`, `restore_recently_deleted`, `empty_recently_deleted` |

The apps implement one interface for the core: `FfiCrawlObserver`. Its method runs on a thread of the core, so move to the UI thread first.

### Errors

Every failure is a `CoreError`.

| Variant | Meaning | What the app does |
| --- | --- | --- |
| `Auth` | Wrong password, no session, or an ended session | Sign in again |
| `OtpRequired` | DSM wants a code | Ask for it |
| `Network` | No connection, TLS refused, timeout | Offer to retry |
| `Decode` | The answer was not in the expected form | Show an error |
| `UnexpectedResponse` | An unknown error code, or the core refused to go on | Show an error |
| `Storage` | Database or file error, also "store busy" | Retry when busy |
| `CapabilityUnavailable` | The NAS lacks an API, or the recycle bin is off | Say what is missing |
| `WriteRefused` | Not used by any code today | |

### Adding or changing a method

1. Write the NAS call in `synology-api` or the query in `persistence`, with tests.
2. Add the method to the block `#[uniffi::export(async_runtime = "tokio")] impl PhotosCore` in `core/photoscore/src/lib.rs`. A method in the second, plain `impl PhotosCore` block is private.
3. A new type needs `uniffi::Record` or `uniffi::Enum`. Put it in `models`.
4. For the session use `discovery_call_context`, `write_call_context` or `recycle_call_context`. They copy what is needed and release the lock.
5. Add tests in `core_tests`, one of them without a session.
6. Generate **both** sets of bindings, as below, and commit them with the Rust change.
7. Adapt the code that implements the interface by hand, or it will not compile:
   - Swift: `FakePhotosCore.swift` in the tests. Add a pass through method to `PhotosCoreClient.swift`.
   - C#: `DemoCore` in `DemoLibrary.cs`. The app calls through `PhotosClient.cs`, which needs no change. The tests use a proxy, `FakeCore`, which needs none either.

**Swift, on a Mac.** `make bindings` builds the static library and writes `platforms/macos/Generated/`. `make xcframework` does the same and then packs `build/macos/PhotosCore.xcframework`. An Xcode build runs it by itself when the core is newer (`scripts/macos/xcodegen/ensure-xcframework.sh`).

**Swift, without a Mac.** The generator gives the same text on Windows. This was compared with the tracked files:

```bash
cargo build -p photoscore
cargo run -p photoscore --bin uniffi-bindgen -- generate --library target/debug/photoscore.dll --language swift --out-dir build/swift
```

Copy `PhotosCore.swift`, `models.swift`, `PhotosCoreFFI.h` and `modelsFFI.h` to `platforms/macos/Generated/`. Leave `module.modulemap` as it is. Build on a Mac before a release.

**C#, on Windows.** This is one file for the Windows and the Linux app:

```powershell
powershell -File scripts/windows/build-core.ps1
```

It builds `photoscore.dll`, runs `uniffi-bindgen-cs`, merges the types of `models` into the output, and writes `platforms/windows/src/MySynologyPhotos.Interop/Generated/PhotosCore.g.cs`.
With `-CheckBindings` it fails when the tracked file is old. `scripts/ci/ci.ps1` runs that check.

**Linux.** `scripts/linux/build.sh` builds `libphotoscore.so` and the app. It does **not** generate bindings. Do the Windows step first.

Things to know:

- There is no automatic check for old Swift bindings. After a build on a Mac, look at `git status`.
- The generated code compares checksums with the library when it starts. If you see `UniffiContractChecksumException` in C#, the bindings and the library are from different versions of the source.
- UniFFI is version 0.29. The C# generator is pinned in `build-core.ps1` (`$BindgenTag` and `$BindgenCommit`) to a version made for it. Raise the two together.
- A change to the doc comment of an exported function changes its checksum too. Make both sets of bindings again, or use a plain `//` comment inside the function.
- Never edit generated files by hand.

## 6. Safety rules

| Rule | Where it is enforced |
| --- | --- |
| An original is never changed | No method writes to an existing file. `Browse.Item` `set` with a rating or a description would, so it is not used. `upload_file` always sends `overwrite=false` and treats `blSkip` as an error |
| A delete can be undone | `delete_assets` stops when `recycle_bin_status` says `Disabled`. For `Unknown` it goes on, and the app must warn |
| The user confirms a delete | In the apps. The core cannot ask |
| Final deletes only inside the recycle bin | `ensure_recycle_photos_path`, called in `photoscore` and again in `recycle.rs`. `ensure_is_recycled_file` refuses folders |
| A restore never overwrites | `restore_recycle_item_with_polling` looks for the name first |
| A strange answer never empties the index | `sweep_is_plausible`, `PageGuard`, `skipped_ids` |
| Accounts are never mixed | `bind_index_to_account`, `finish_index_clear` with its marker file, `ensure_signed_in` in a running sync, the check in `run_with_store`, and the account check in `delete_assets` |
| Secrets stay out of errors and logs | `network_error` removes the URL. `Session` and `LoginData` have their own `Debug`. The login goes in the POST body |
| Secrets go only to the approved server | `PinnedCertVerifier`. `build_client` follows no redirects |
| Text from the NAS never becomes a path | `cache_digest` |
| Unknown answers are errors | `map_error_code`, `decode_envelope` |
| iCloud and the phone are never touched | No code for them exists. Keep it that way |

`recycle_bin_status` reads the setting for the home folders of users. It says nothing about the shared space, although `delete_assets` asks it for both.

## 7. Platform specific code

Shared code must be right for every platform. Anything else needs a `#[cfg]`.

| File | What differs |
| --- | --- |
| `auth.rs` | `DEVICE_NAME`, the name DSM shows in its list of devices: one each for Windows, Linux and everything else (the Mac) |
| `core/photoscore/src/lib.rs` | On Windows a file that is open cannot be replaced or deleted. `is_file_in_use` and `same_content` accept the existing file if it is equal. `clear_cache_dir` removes the other files one by one |
| `temp_sweep.rs` | Only its tests differ, because links are made differently |

From a Mac, `scripts/windows/check-core.sh` checks that the Windows code compiles. It needs `cargo-xwin`.

## 8. Quirks of the Synology API

The Photos API has no official documentation. Most of this was measured on one NAS with DSM 7.3. The comments in the code mark facts as VERIFIED or UNVERIFIED. See also [API versions](../synology-api-versions.md) and [probe results](../phase0-probe-results.md).

Requests:

- All calls go to `/webapi/entry.cgi`. Only `SYNO.API.Info` uses `/webapi/query.cgi`.
- Photo calls need `X-SYNO-TOKEN` besides `_sid`, or DSM answers 119.
- An upload needs the token in the URL as well, and the file must be the last part of the body.
- Thumbnails and downloads need `unit_id`. With the item `id` you get an HTML page.
- `Browse.Item` needs version 2 for EXIF and similar data. Version 1 answers 120.
- Subjects need version 4 (`concept_id`). Favorites need version 7: `list_with_filter` to list them, `set_favorite` to change them.
- Filter ids are plain numbers. `geocoding_id=[1]` answers 120.
- Most unknown parameters are ignored without an error, and you get the whole library. Always test a new filter with an id that does not exist.
- Search uses the method `list_item` and the parameter `keyword`. Only the date range filters. Camera, aperture and place do not.
- `SYNO.Foto.Streaming` is advertised, but no working method was found.

Answers:

- A list has no reliable total. Read until a page is short.
- A new photo has no `cache_key` until its thumbnail is ready. A missing thumbnail comes back as an HTML page.
- A Live Photo is two items, a picture and a video. `live_type` tells which.
- Writes may answer `{"success":true}` without `data`. Use `decode_write_success`.
- File Station answers success when it skips an upload. Look at `blSkip`.
- File Station moves and deletes run in the background. Success means only that they were queued.
- A move is a copy unless `remove_src=true` is sent.
- A deleted photo lands in the recycle bin of the home folder under the same path. Photos has no API for that bin, so the core uses File Station.
- `SYNO.Core.User.Home` is for administrators. For other users the status is `Unknown`.

Error codes:

| Code | Meaning here |
| --- | --- |
| 106, 107, 119 | The session ended |
| 400, 401 | At sign in: wrong name, password or code. In File Station: a file error |
| 403, 404 | At sign in: a code is needed. In File Station: a file error |
| 407, 408 | File Station: no permission, no such file |
| 103, 120 | No such method, wrong parameter or version |
| 609 | No such album |

The same number means different things in File Station. Use the `fs` functions of `envelope.rs` for it, for example `decode_fs_envelope`.

## 9. Tests and debugging

```bash
scripts/test.sh core                 # all core tests
cargo test -p persistence            # one crate
cargo test -p photoscore save_edited # tests with this text in the name
cargo test -p synology-api --test recycle_mock   # one test file
cargo test -p sync-engine -- --nocapture         # show printed text
scripts/ci/ci.sh core                # format, clippy, tests, script tests
```

On Windows use `pwsh scripts/ci/ci.ps1 core`. The Rust version is fixed in `rust-toolchain.toml`. Clippy warnings count as errors.

| Where | How it tests |
| --- | --- |
| `persistence`, `models` | A database in memory or in a temp folder |
| `sync-engine` | A list in memory, for example `SkippingSource` |
| `core/synology-api/tests/*_mock.rs` | A local HTTP server (`mockito`) that checks the request and gives a fixed answer |
| `core/synology-api/tests/transport_tls.rs` | A local TLS server with its own certificate |
| `core/synology-api/tests/secret_redaction.rs` | Calls that fail must not show secrets. Add new network calls here |
| `core_tests` in `core/photoscore/src/lib.rs` | The whole core against `mockito`. `core_at` makes a core in a temp folder |
| `core/photoscore/tests/` | The crate from outside, as an app uses it |

`mockito` answers a request that fits no mock with 501, which is an error too. So a test that expects an error must also assert that its mock was hit, or it passes for the wrong reason.

**A real NAS.** `core/synology-api/tests/real_nas_ignored.rs` signs in, lists one page and signs out. It changes nothing. It is skipped unless you ask for it with `scripts/test.sh core --include-integration`. It needs `SYNO_HOST`, `SYNO_USER`, `SYNO_PASS` and, with two factor sign in, `SYNO_OTP`. It has no pinned certificate, so a self signed one fails.

**Finding a bug.**

1. Reproduce it through `PhotosCore`, not with separate requests. A small program in `core/photoscore/examples/` works well. Do not commit it, and never put an address or password in the repo.
2. Turn what you saw into a `mockito` test. See it fail, then fix the code.
3. Look at the index with any SQLite program. Close the app first, or copy `photos.sqlite` together with its `-wal` file.
4. The code writes warnings with `tracing`, but nothing receives them: no subscriber is installed. To see them, add `tracing-subscriber` to your test program for the time being.

Before a delete, edit or sync change goes out, run the core tests and the FFI tests of the apps: `scripts/macos/ffi-smoke.sh`, `scripts/windows/test-app.ps1` and `scripts/linux/test.sh`.

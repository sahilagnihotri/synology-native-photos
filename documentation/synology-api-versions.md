# Synology Web API versions

Single source of truth for every Synology Web API this app depends on. When
a DSM release changes a version range, this is the one file to check first.

The advertised ranges below were captured against a real NAS on
2026-07-25. Photos live in the Personal space (`SYNO.Foto.*`); the Shared
space (`SYNO.FotoTeam.*`) was not enabled there and returned error
801, so the `FotoTeam` ranges could not be captured live and are inferred to
mirror their `Foto` counterparts.

DSM version: DSM 7.3.2-86009 Update 4, model DS925+ (captured 2026-07-25).

## How versions are chosen at runtime

The app almost never hardcodes the version it sends. At a fresh sign in (`login`)
and when it starts with a remembered session (`restore_session`) it probes
`SYNO.API.Info` once and caches the advertised `[minVersion, maxVersion]` window
per API. If that probe fails after a sign in, the versions in the table are sent
as they are. With a window known it calls
`pin_version(&caps, api, desired)` before each request.
`pin_version` clamps `desired` into the advertised window
(`core/synology-api/src/info.rs`), so a "version the app sends" value
listed below is really "the version the app asks for, clamped into whatever
range this NAS advertises". An API that the NAS did not advertise is called with
the desired version. `SYNO.API.Auth`, `SYNO.API.Info`, `SYNO.Foto.Search.Filter`,
`SYNO.Foto.Index`, `SYNO.Core.User.Home` and all of File Station send a fixed
version instead.

## API table

Functions without a file are methods of `PhotosCore` in
`core/photoscore/src/lib.rs`. The other files are in `core/synology-api/src/`.
"Not captured" means that nobody noted the range.

| API | Advertised range on this NAS (min..max) | Version the app sends | Where |
| --- | --- | --- | --- |
| SYNO.API.Auth | 1..7 | 3 (fixed) | `AUTH_VERSION` in `auth.rs` |
| SYNO.API.Info | 1 (issued at `/webapi/query.cgi`) | 1 (fixed) | `INFO_VERSION` in `info.rs` |
| SYNO.Foto.Browse.Item | 1..7 | 2 for lists; 4 for subjects; 7 for favorites and delete | `page_source_for`, `discovery_call_context`, `restore_session`; `fetch_assets_for`, `set_favorite`, `delete_assets` |
| SYNO.FotoTeam.Browse.Item | 1..7 | 2 for lists; 7 for delete | `page_source_for`, `delete_assets` |
| SYNO.Foto.Thumbnail | 1..2 | 2 | `thumbnail` |
| SYNO.FotoTeam.Thumbnail | not captured (mirrors 1..2) | 2 | `thumbnail`, name from `namespace.rs` |
| SYNO.Foto.Download | 1..2 | 2 | `download_original` |
| SYNO.FotoTeam.Download | not captured (mirrors 1..2) | 2 | `download_original`, name from `namespace.rs` |
| SYNO.Foto.Search.Search | advertised (method `list_item`, param `keyword`) | 1 | `search_assets`, `search_assets_filtered` |
| SYNO.Foto.Search.Filter | advertised (method `list`; 1..4 return the same) | 1 (fixed) | `search_facets` in `search_filter.rs` |
| SYNO.Foto.Browse.Person | advertised | 1 | `fetch_people` |
| SYNO.Foto.Browse.Geocoding | advertised | 1 | `fetch_places` |
| SYNO.Foto.Browse.Concept | advertised | 1 | `fetch_subjects` |
| SYNO.Foto.Browse.GeneralTag | advertised | 1 | `fetch_tags` |
| SYNO.Foto.Browse.Album | advertised | 1 | `fetch_albums`, `delete_album` |
| SYNO.Foto.Browse.NormalAlbum | not captured | 1 | `create_album`, `add_to_album`, `remove_from_album` |
| SYNO.Foto.Index | not captured | 1 (fixed) | `trigger_reindex` in `recycle.rs` |
| SYNO.Core.User.Home | not captured | 1 (fixed) | `recycle_bin_status` in `recycle.rs` |
| SYNO.FileStation.List | not captured | 2 (fixed) | `recycle.rs` |
| SYNO.FileStation.CopyMove | not captured | 3 (fixed) | `recycle.rs` |
| SYNO.FileStation.Delete | not captured | 2 (fixed) | `recycle.rs` |
| SYNO.FileStation.Thumb | not captured | 2 (fixed) | `recycle_thumbnail` in `recycle.rs` |
| SYNO.FileStation.Upload | not captured | 2 (fixed) | `upload_file` in `upload.rs` |
| SYNO.Foto.Favorite | advertised | not sent | It has no list call. Favorites are a filter: `Browse.Item` 7 `list_with_filter` with `favorite=[true]` (measured 2026-12-31) |
| SYNO.Core.RecycleBin | 1..1 (settings only, lists no files) | not sent | The app asks `SYNO.Core.User.Home` whether the bin is on, and reads the bin through File Station |

## Gotchas

- State-reading calls (browse, thumbnail, download) require the
  `X-SYNO-TOKEN` header (the SynoToken), not just `_sid`. Without it DSM
  returns error 119. The `syno_token` is threaded through every such call.
- Thumbnails and downloads key on `additional.thumbnail.unit_id` (and the
  `cache_key`), NOT the browse item `id`. Sending the item id returns an
  HTML error page instead of bytes. The browse list must request
  `additional=["thumbnail","resolution"]` to receive `cache_key`/`unit_id`.
- `SYNO.API.Info` is issued at `/webapi/query.cgi`, while every other
  `SYNO.*` call in this app dispatches through `/webapi/entry.cgi`.
- Some Core APIs advertise `requestFormat: JSON` and attach extra fields to
  the Info response. The capability decoder ignores unknown fields rather
  than failing, so those extras are harmless.
- `SYNO.Foto.Search.Search list_item` only genuinely narrows on
  `start_time`/`end_time`. Every other candidate facet param (camera,
  aperture, geocoding, media type, person, tag, folder, and JSON-blob
  `condition`/`filter`) was probed and found to be silently ignored.

## How to update when a DSM release changes a version range

1. Re-probe `SYNO.API.Info` against the NAS (any `real_nas` integration
   test, or a throwaway example, prints the advertised windows). Update the
   "Advertised range" column and the `DSM version` line above.
2. If a range only shrank or grew, there is usually nothing to change in
   code: `pin_version` clamps the desired version into whatever window the
   probe now reports, so the app self-heals. For example, if
   `SYNO.Foto.Thumbnail` ever dropped to max 1, the desired-2 pin would
   clamp to 1 automatically.
3. If a required method is renamed, removed, or a NEW method/param is
   needed, that is a code change at the place in the "Where" column, not just a
   doc edit. An API that disappears is still called, and the error of the NAS
   reaches the user.
4. Keep the small API lists that users see equal to the "Version the app sends"
   column: `knownApiVersions` in `platforms/macos/MySynologyPhotos/About/AboutInfo.swift`,
   and the text in `Pages/SettingsPage.cs` of the Windows and of the Linux app.

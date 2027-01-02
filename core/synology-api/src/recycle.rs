//! DSM home recycle-bin access for the "real delete" flow, via File Station.
//!
//! The everyday delete now removes an item from the Photos library outright
//! (`SYNO.Foto.Browse.Item` `method=delete`, see `delete_item.rs`), which
//! makes it vanish from Synology Photos everywhere (web app, phone) and moves
//! the physical original into the home recycle bin at the MIRRORED path
//! (VERIFIED against the real NAS 2026-07-25): deleting
//! `/home/Photos/Trip/2020/05/IMG_0001.JPG` lands it at
//! `/home/#recycle/Photos/Trip/2020/05/IMG_0001.JPG`. The Photos index knows
//! nothing about that recycle bin, so this module browses/restores/empties it
//! with DSM File Station instead, keyed on filesystem paths rather than Photos
//! item ids. This is the "Recently Deleted" safety net (recoverable for the
//! recycle bin's retention window).
//!
//! Every call is dispatched through the shared `/webapi/entry.cgi` endpoint
//! (same as the rest of the crate, NOT a `/photo/...` path) and, like the
//! Photos state-reading/writing calls, sends the `X-SYNO-TOKEN` header on top
//! of `_sid` (DSM answers a token-auth session without it with error 119).
//!
//! Request shapes (from the feature brief's real-NAS reconnaissance; the exact
//! param encodings below are FOLLOWED FROM the brief and File Station
//! precedent, to be confirmed against the live NAS by the main session, which
//! owns the real-NAS probe):
//!
//! | Operation | API | ver | method | key params |
//! |-----------|-----|-----|--------|------------|
//! | list one folder | `SYNO.FileStation.List` | 2 | `list` | `folder_path`, `additional=["size","time","real_path"]` |
//! | restore (move) | `SYNO.FileStation.CopyMove` | 3 | `start` | `path=[src]`, `dest_folder_path`, `overwrite=false` |
//! | empty (delete) | `SYNO.FileStation.Delete` | 2 | `start` | `path=[...]` |
//! | thumbnail | `SYNO.FileStation.Thumb` | 2 | `get` | `path`, `size` |
//! | re-index Photos | `SYNO.Foto.Index` | 1 | `reindex` | (none) |
//!
//! DECODE: `List` returns a JSON envelope (`data.files`) and goes through the
//! tolerant `decode_fs_envelope`; the `CopyMove`/`Delete` writes answer with a
//! bare `{"success":true}` (or a `data.taskid`) and route through
//! `decode_fs_write_success` (which tolerates the missing/extra `data` but
//! still fails closed on `success:false`); `Thumb` answers with raw image
//! bytes and uses `map_fs_binary_or_error` so a JSON error is never handed
//! back as image data. These `fs` variants read error codes with the File
//! Station table (`map_file_station_error_code`, REV-F2): 400 and up are file
//! errors, never `Auth` or `OtpRequired`. The non File Station calls here
//! (`SYNO.Core.User.Home`, `SYNO.Foto.Index` reindex) keep the common table.

use crate::envelope::{
    decode_envelope, decode_fs_envelope, decode_fs_write_success, decode_write_success,
    map_file_station_error_code, map_fs_binary_or_error,
};
use crate::transport::Transport;
use models::{
    media_kind_from_filename, CoreError, RecycleBinContents, RecycleBinStatus, RecycleItem,
};
use serde::Deserialize;

/// The Photos subtree inside the DSM home recycle bin. Files deleted from the
/// Photos library land here at their mirrored original path.
const RECYCLE_PHOTOS_ROOT: &str = "/home/#recycle/Photos";

/// Bounds on the recursive recycle walk, so a pathological tree can never make
/// `walk_recycle_photos` run away: cap how deep we descend and how many files
/// we keep. The whole tree (to `MAX_DEPTH`) is walked and only the newest
/// `MAX_FILES` deletions are kept, so the cap drops the oldest, never the
/// most recent.
const MAX_DEPTH: usize = 6;
const MAX_FILES: usize = 5000;

/// Per-folder page size for `SYNO.FileStation.List`.
const LIST_PAGE_LIMIT: u32 = 1000;

/// Hard cap on pages read from one folder (32 000 entries). File Station
/// paging only ends on a short page, so a server that never sends one must
/// not keep the loop, and its memory, growing without end.
const MAX_FOLDER_PAGES: u32 = 32;

/// Guards one folder's paging loop: a page cap and a no-progress check. A
/// full page whose first and last entries match the previous page means the
/// server ignored `offset`, and paging on would repeat it forever.
struct PageGuard {
    pages: u32,
    last: Option<(serde_json::Value, serde_json::Value)>,
}

impl PageGuard {
    fn new() -> Self {
        PageGuard {
            pages: 0,
            last: None,
        }
    }

    /// Call after each FULL page, before requesting the next one.
    fn advance(&mut self, folder: &str, files: &[serde_json::Value]) -> Result<(), CoreError> {
        self.pages += 1;
        if self.pages >= MAX_FOLDER_PAGES {
            return Err(CoreError::UnexpectedResponse {
                message: format!(
                    "folder listing for {folder} exceeded {MAX_FOLDER_PAGES} pages; refusing to page further"
                ),
            });
        }
        let edges = match (files.first(), files.last()) {
            (Some(a), Some(b)) => Some((a.clone(), b.clone())),
            _ => None,
        };
        if edges.is_some() && edges == self.last {
            return Err(CoreError::UnexpectedResponse {
                message: format!(
                    "folder listing for {folder} repeated the same page; the server is not advancing the offset"
                ),
            });
        }
        self.last = edges;
        Ok(())
    }
}

/// One decoded File Station directory entry (a file or a subfolder), after the
/// tolerant per-element decode.
struct FsEntry {
    is_dir: bool,
    /// Whether the listing said `isdir` at all. A delete needs an explicit
    /// `isdir: false`; the walk treats a missing field as a file.
    isdir_reported: bool,
    name: String,
    path: String,
    size: u64,
    /// Whether the listing gave a size. Without one it is 0 here, and no
    /// photo is found by it.
    size_reported: bool,
    mtime: i64,
}

#[derive(Debug, Deserialize)]
struct FsListData {
    #[serde(default)]
    files: Option<Vec<serde_json::Value>>,
    /// How many entries the folder has, on every page of it.
    #[serde(default)]
    total: Option<u64>,
}

#[derive(Debug, Deserialize)]
struct RawFsFile {
    #[serde(default)]
    isdir: Option<bool>,
    #[serde(default)]
    name: Option<String>,
    #[serde(default)]
    path: Option<String>,
    #[serde(default)]
    additional: RawFsAdditional,
}

#[derive(Debug, Default, Deserialize)]
struct RawFsAdditional {
    #[serde(default)]
    size: Option<u64>,
    #[serde(default)]
    time: Option<RawFsTime>,
}

#[derive(Debug, Default, Deserialize)]
struct RawFsTime {
    /// Modification time in unix seconds. For a file in `#recycle`, this is
    /// when it was moved into the recycle bin, i.e. when it was deleted.
    #[serde(default)]
    mtime: Option<i64>,
}

/// Tolerantly decode one `data.files` element into an `FsEntry`, returning
/// `None` (skip) for a malformed element or one missing the minimum viable
/// identity (`name` and `path`). Mirrors `browse.rs`'s per-element tolerance:
/// one bad entry in a listing must never fail the whole walk.
fn decode_fs_entry(value: &serde_json::Value) -> Option<FsEntry> {
    let raw: RawFsFile = serde_json::from_value(value.clone()).ok()?;
    let name = raw.name.filter(|s| !s.is_empty())?;
    let path = raw.path.filter(|s| !s.is_empty())?;
    let size = raw.additional.size.unwrap_or(0);
    let mtime = raw
        .additional
        .time
        .as_ref()
        .and_then(|t| t.mtime)
        .unwrap_or(0);
    Some(FsEntry {
        is_dir: raw.isdir.unwrap_or(false),
        isdir_reported: raw.isdir.is_some(),
        name,
        path,
        size,
        size_reported: raw.additional.size.is_some(),
        mtime,
    })
}

/// GET the shared entry.cgi dispatcher and return the raw response body, with
/// the throttle applied and the `X-SYNO-TOKEN` header attached when present.
/// Mirrors `browse::get_body` (which is crate-private to that module).
async fn fs_get_body(
    transport: &Transport,
    query: &[(&str, String)],
    syno_token: Option<&str>,
) -> Result<String, CoreError> {
    transport.throttle().await;
    let query_refs: Vec<(&str, &str)> = query.iter().map(|(k, v)| (*k, v.as_str())).collect();
    let mut request = transport
        .client()
        .get(transport.entry_url())
        .query(&query_refs);
    if let Some(token) = syno_token {
        request = request.header("X-SYNO-TOKEN", token);
    }
    let response = request
        .send()
        .await
        .map_err(|e| crate::transport::network_error("file station request failed", e))?;
    response.text().await.map_err(|e| {
        crate::transport::network_error("reading file station response body failed", e)
    })
}

/// File Station error: no permission on the target path.
const FS_NO_PERMISSION: i64 = 407;

/// Why a single folder listing failed. `Dsm` keeps the File Station error code
/// that `decode_fs_envelope` would collapse into `UnexpectedResponse`, so the
/// walker can tell "folder absent" from "network dropped".
enum ListError {
    /// A DSM error envelope (`success:false`) with a non session code.
    Dsm(i64),
    /// Anything else: transport, decode, an ended session. Always propagates.
    Core(CoreError),
}

impl From<ListError> for CoreError {
    fn from(e: ListError) -> Self {
        match e {
            ListError::Dsm(code) => map_file_station_error_code(code),
            ListError::Core(err) => err,
        }
    }
}

/// The File Station error code of a `success:false` envelope, if the body is
/// one. Session codes are left to `decode_fs_envelope` so they keep mapping
/// to `Auth`.
fn dsm_error_code(body: &str) -> Option<i64> {
    let value: serde_json::Value = serde_json::from_str(body).ok()?;
    if value.get("success")?.as_bool()? {
        return None;
    }
    let code = value.get("error")?.get("code")?.as_i64()?;
    match map_file_station_error_code(code) {
        CoreError::UnexpectedResponse { .. } => Some(code),
        _ => None,
    }
}

/// Lists a SINGLE folder (not recursive) via `SYNO.FileStation.List`, paging
/// to exhaustion. Returns every decoded entry (files and subfolders); the
/// caller decides how to recurse. A per-element decode failure is skipped, not
/// propagated. See `list_folder_counting` for whether that happened.
async fn list_folder(
    transport: &Transport,
    sid: &str,
    syno_token: Option<&str>,
    folder_path: &str,
) -> Result<Vec<FsEntry>, ListError> {
    let (entries, _) = list_folder_counting(transport, sid, syno_token, folder_path).await?;
    Ok(entries)
}

/// `list_folder`, plus whether that is the whole folder as far as the NAS
/// tells: everything could be read, and every page counted as many entries as
/// were listed. An entry that leaves the folder between two pages moves the
/// next one to a place that was read already, and only the count shows it.
async fn list_folder_counting(
    transport: &Transport,
    sid: &str,
    syno_token: Option<&str>,
    folder_path: &str,
) -> Result<(Vec<FsEntry>, bool), ListError> {
    let mut out: Vec<FsEntry> = Vec::new();
    let mut whole = true;
    let mut listed = 0u64;
    let mut totals: Vec<u64> = Vec::new();
    let mut offset = 0u32;
    let mut guard = PageGuard::new();
    loop {
        let query: Vec<(&str, String)> = vec![
            ("api", "SYNO.FileStation.List".to_string()),
            ("version", "2".to_string()),
            ("method", "list".to_string()),
            ("folder_path", folder_path.to_string()),
            ("additional", r#"["size","time","real_path"]"#.to_string()),
            ("offset", offset.to_string()),
            ("limit", LIST_PAGE_LIMIT.to_string()),
            ("_sid", sid.to_string()),
        ];
        let body = fs_get_body(transport, &query, syno_token)
            .await
            .map_err(ListError::Core)?;
        if let Some(code) = dsm_error_code(&body) {
            return Err(ListError::Dsm(code));
        }
        let data: FsListData = decode_fs_envelope(&body).map_err(ListError::Core)?;
        whole &= data.files.is_some();
        totals.extend(data.total);
        let files = data.files.unwrap_or_default();
        let n = files.len() as u32;
        listed += u64::from(n);
        for value in &files {
            match decode_fs_entry(value) {
                Some(entry) => {
                    whole &= entry.isdir_reported && (entry.is_dir || entry.size_reported);
                    out.push(entry);
                }
                None => whole = false,
            }
        }
        if n < LIST_PAGE_LIMIT {
            break;
        }
        guard
            .advance(folder_path, &files)
            .map_err(ListError::Core)?;
        offset += LIST_PAGE_LIMIT;
    }
    whole &= totals.iter().all(|total| *total == listed);
    Ok((out, whole))
}

/// One page of the recycle bin: `walk_recycle_photos`, then `recycle_page`.
/// Every call walks the whole tree.
pub async fn list_recycle_photos(
    transport: &Transport,
    sid: &str,
    syno_token: Option<&str>,
    offset: u32,
    limit: u32,
) -> Result<Vec<RecycleItem>, CoreError> {
    let bin = walk_recycle_photos(transport, sid, syno_token).await?;
    Ok(recycle_page(&bin.items, offset, limit))
}

/// The part of a finished walk that `offset` and `limit` name. Past the end
/// it is shorter than `limit`, or empty.
pub fn recycle_page(items: &[RecycleItem], offset: u32, limit: u32) -> Vec<RecycleItem> {
    let start = (offset as usize).min(items.len());
    let end = start.saturating_add(limit as usize).min(items.len());
    items[start..end].to_vec()
}

/// Walk `/home/#recycle/Photos` recursively (bounded), collect every file as a
/// `RecycleItem` and sort most-recently-deleted first.
///
/// If the recycle root does not exist (a fresh account that has never deleted
/// anything), returns an empty vec: File Station answers that with error 408
/// (`FS_NO_SUCH_FILE`), and ONLY that code means an empty bin. Every other
/// failure at the root (network, 5xx, permission, auth) propagates, so a dropped
/// connection never shows up as an empty Recently Deleted. A SUBfolder that
/// vanished (408) or is not readable (407) is skipped so one bad directory never
/// fails the whole listing, but transport, decode and auth errors there still
/// propagate.
///
/// Whatever is left out (a skipped folder, one deeper than `MAX_DEPTH`, an entry
/// that cannot be read, files past `MAX_FILES`, a folder that changed while it
/// was read) makes the result not `complete`.
pub async fn walk_recycle_photos(
    transport: &Transport,
    sid: &str,
    syno_token: Option<&str>,
) -> Result<RecycleBinContents, CoreError> {
    let mut items: Vec<RecycleItem> = Vec::new();
    let mut complete = true;
    // DFS stack of (folder_path, depth); the root is depth 0.
    let mut stack: Vec<(String, usize)> = vec![(RECYCLE_PHOTOS_ROOT.to_string(), 0)];

    while let Some((folder, depth)) = stack.pop() {
        let entries = match list_folder_counting(transport, sid, syno_token, &folder).await {
            Ok((entries, whole)) => {
                complete &= whole;
                entries
            }
            Err(ListError::Dsm(FS_NO_SUCH_FILE)) if depth == 0 => {
                // The recycle root is absent: an empty bin, not a failure.
                return Ok(RecycleBinContents {
                    items,
                    complete: true,
                });
            }
            Err(ListError::Dsm(FS_NO_SUCH_FILE | FS_NO_PERMISSION)) if depth > 0 => {
                // Tolerate a vanished or unreadable subfolder: skip its subtree.
                complete = false;
                continue;
            }
            Err(ListError::Dsm(code)) => return Err(map_file_station_error_code(code)),
            Err(ListError::Core(err)) => return Err(err),
        };
        for entry in entries {
            if entry.is_dir {
                if depth < MAX_DEPTH {
                    stack.push((entry.path, depth + 1));
                } else {
                    complete = false;
                }
            } else {
                complete &= !push_bounded(
                    &mut items,
                    RecycleItem {
                        media_kind: media_kind_from_filename(&entry.name),
                        recycle_path: entry.path,
                        filename: entry.name,
                        deleted_at: entry.mtime,
                        file_size: entry.size,
                    },
                );
            }
        }
    }

    complete &= !keep_newest(&mut items);
    Ok(RecycleBinContents { items, complete })
}

/// Push one walked file, keeping the NEWEST `MAX_FILES` seen so far rather
/// than the first ones walked: the cap must never hide a fresh deletion behind
/// a folder of old ones. Trimming at twice the cap keeps memory bounded
/// without sorting on every push. Returns whether files were dropped.
fn push_bounded(items: &mut Vec<RecycleItem>, item: RecycleItem) -> bool {
    items.push(item);
    items.len() >= 2 * MAX_FILES && keep_newest(items)
}

/// Sort newest deletion first (mtime DESC, stable so equal mtimes keep walk
/// order) and drop everything past `MAX_FILES`. Returns whether that was any.
fn keep_newest(items: &mut Vec<RecycleItem>) -> bool {
    let dropped = items.len() > MAX_FILES;
    items.sort_by_key(|item| std::cmp::Reverse(item.deleted_at));
    items.truncate(MAX_FILES);
    dropped
}

/// Derive the ORIGINAL parent folder a recycled file should be restored into,
/// by removing the first `/#recycle/` segment from its recycle path and then
/// stripping the filename. Example:
/// `/home/#recycle/Photos/Trip/2020/05/IMG_0001.JPG`
/// -> `/home/Photos/Trip/2020/05`.
///
/// Fails closed with `UnexpectedResponse` if the path carries no `#recycle`
/// segment (so it cannot be a recycle path) or has no parent directory at all,
/// so a restore never guesses a destination.
pub(crate) fn original_parent_folder(recycle_path: &str) -> Result<String, CoreError> {
    const MARKER: &str = "/#recycle/";
    let idx = recycle_path
        .find(MARKER)
        .ok_or_else(|| CoreError::UnexpectedResponse {
            message: format!("recycle path has no '#recycle' segment: {recycle_path}"),
        })?;
    // Replace the first "/#recycle/" with a single "/", collapsing
    // ".../#recycle/Photos/..." back to ".../Photos/...".
    let mut original = String::with_capacity(recycle_path.len());
    original.push_str(&recycle_path[..idx]);
    original.push('/');
    original.push_str(&recycle_path[idx + MARKER.len()..]);

    match original.rsplit_once('/') {
        Some((parent, file)) if !file.is_empty() && !parent.is_empty() => Ok(parent.to_string()),
        // A file sitting directly under the filesystem root.
        Some((parent, file)) if !file.is_empty() && parent.is_empty() => Ok("/".to_string()),
        _ => Err(CoreError::UnexpectedResponse {
            message: format!("recycle path has no restorable parent directory: {recycle_path}"),
        }),
    }
}

/// Fail closed unless `path` names a file INSIDE the Photos subtree of the home
/// recycle bin. Every mutating recycle call (restore, permanent delete) runs
/// this before any network traffic, so a caller bug can never hand File
/// Station Delete a live original (safety invariant: originals are immutable).
/// Requires the exact `RECYCLE_PHOTOS_ROOT/` prefix and rejects empty, `.` and
/// `..` segments, so a path such as `/home/#recycle/Photos/../../Photos/a.jpg`
/// cannot climb back out of the recycle bin.
///
/// Also refuses control and invisible formatting characters, backslashes
/// and Unicode dot and slash lookalikes.
///
/// It does NOT judge the name itself. A comma is allowed, because restore and
/// delete send the path as one JSON string (`json_path_array`), and a name
/// without an extension is allowed, because one refused path fails a whole
/// restore or empty batch. Whether the entry is a file is a fact File Station
/// answers before a delete (`ensure_is_recycled_file`), not a guess from the
/// name.
pub fn ensure_recycle_photos_path(path: &str) -> Result<(), CoreError> {
    let refuse = || CoreError::UnexpectedResponse {
        message: format!("refusing a path outside {RECYCLE_PHOTOS_ROOT}: {path:?}"),
    };
    let rest = path
        .strip_prefix(RECYCLE_PHOTOS_ROOT)
        .and_then(|r| r.strip_prefix('/'))
        .ok_or_else(refuse)?;
    if rest.chars().any(is_refused_path_char) {
        return Err(CoreError::UnexpectedResponse {
            message: format!("refusing a recycle path with an unsafe character: {path:?}"),
        });
    }
    if rest
        .split('/')
        .any(|seg| seg.is_empty() || seg == "." || seg == "..")
    {
        return Err(refuse());
    }
    // Defence in depth for the comma: if a server ever split the path on
    // commas and trimmed the pieces, no piece after the first may be an
    // absolute path. Comma lookalikes are refused outright above.
    if rest
        .split(',')
        .skip(1)
        .any(|piece| piece.trim_start().starts_with('/'))
    {
        return Err(CoreError::UnexpectedResponse {
            message: format!(
                "refusing a recycle path with a folder name ending in a comma: {path:?}"
            ),
        });
    }
    Ok(())
}

/// Characters a recycle path must never contain.
fn is_refused_path_char(c: char) -> bool {
    const LOOKALIKES: &[char] = &[
        // dots
        '\u{2024}', '\u{2025}', '\u{2026}', '\u{FE52}', '\u{FF0E}', '\u{3002}', '\u{FF61}',
        // slashes and backslashes
        '\u{2044}', '\u{2215}', '\u{2216}', '\u{29F8}', '\u{FE68}', '\u{FF0F}', '\u{FF3C}',
        // invisible formatting and direction overrides
        '\u{200B}', '\u{200C}', '\u{200D}', '\u{200E}', '\u{200F}', '\u{202A}', '\u{202B}',
        '\u{202C}', '\u{202D}', '\u{202E}', '\u{2066}', '\u{2067}', '\u{2068}', '\u{2069}',
        '\u{FEFF}', '\u{2060}', '\u{00AD}', '\u{061C}', '\u{2028}', '\u{2029}',
        // forms that NFKC normalises to dots
        '\u{FE30}', '\u{FE19}', // comma lookalikes
        '\u{FF0C}', '\u{FE50}', '\u{FE10}', '\u{FE11}', '\u{3001}', '\u{FF64}',
    ];
    c.is_control() || c == '\\' || LOOKALIKES.contains(&c)
}

/// Confirm with File Station that `recycle_path` is a FILE in its recycle
/// folder before an unrecoverable delete. A folder (whatever its name looks
/// like), a missing entry or an unreadable listing all refuse.
async fn ensure_is_recycled_file(
    transport: &Transport,
    sid: &str,
    syno_token: Option<&str>,
    recycle_path: &str,
) -> Result<(), CoreError> {
    let (folder, name) = split_parent(recycle_path)?;
    let entries = match list_folder(transport, sid, syno_token, folder).await {
        Ok(entries) => entries,
        Err(ListError::Dsm(code)) => return Err(map_file_station_error_code(code)),
        Err(ListError::Core(err)) => return Err(err),
    };
    match entries.iter().find(|e| e.name == name) {
        Some(entry) if entry.isdir_reported && !entry.is_dir => Ok(()),
        Some(entry) if entry.is_dir => Err(CoreError::UnexpectedResponse {
            message: format!("refusing to delete {name}: it is a folder, not a file"),
        }),
        Some(_) => Err(CoreError::UnexpectedResponse {
            message: format!("refusing to delete {name}: the listing does not say it is a file"),
        }),
        None => Err(CoreError::UnexpectedResponse {
            message: format!("refusing to delete {name}: it is not listed in {folder}"),
        }),
    }
}

/// JSON-encode a single path as the one-element array string File Station
/// expects for its `path` param, e.g. `["/home/#recycle/Photos/a.jpg"]`.
/// Using `serde_json` (not `format!`) so a path containing a quote or
/// backslash is escaped correctly rather than producing malformed JSON.
fn json_path_array(path: &str) -> Result<String, CoreError> {
    serde_json::to_string(&[path]).map_err(|e| CoreError::UnexpectedResponse {
        message: format!("could not encode file station path: {e}"),
    })
}

#[derive(Debug, Deserialize)]
struct UserHomeData {
    #[serde(default)]
    enable_recycle_bin: Option<bool>,
}

/// Read whether the recycle bin for user home folders is on, via
/// `SYNO.Core.User.Home` v1 `get` (verified on the real NAS on 2026-10-16 with
/// an admin account: `data.enable_recycle_bin` is the user home setting, and
/// the Photos library lives in the user's home). `SYNO.Core.Share get` for
/// `homes` does NOT return the field, so it is not used.
///
/// This is an admin API, so a non-admin account is expected to be refused.
/// Any DSM error envelope, an undecodable body or a missing field therefore
/// yields `Unknown` rather than an error. `Auth`/`OtpRequired` (a bad session)
/// and `Network` still propagate, so the caller fails closed exactly as it
/// would on any other call.
pub async fn recycle_bin_status(
    transport: &Transport,
    sid: &str,
    syno_token: Option<&str>,
) -> Result<RecycleBinStatus, CoreError> {
    let query: Vec<(&str, String)> = vec![
        ("api", "SYNO.Core.User.Home".to_string()),
        ("version", "1".to_string()),
        ("method", "get".to_string()),
        ("_sid", sid.to_string()),
    ];
    let body = fs_get_body(transport, &query, syno_token).await?;
    match decode_envelope::<UserHomeData>(&body) {
        Ok(UserHomeData {
            enable_recycle_bin: Some(true),
        }) => Ok(RecycleBinStatus::Enabled),
        Ok(UserHomeData {
            enable_recycle_bin: Some(false),
        }) => Ok(RecycleBinStatus::Disabled),
        Ok(UserHomeData {
            enable_recycle_bin: None,
        }) => Ok(RecycleBinStatus::Unknown),
        Err(e @ (CoreError::Auth { .. } | CoreError::OtpRequired | CoreError::Network { .. })) => {
            Err(e)
        }
        Err(_) => Ok(RecycleBinStatus::Unknown),
    }
}

/// File Station's "no such file or directory" error code. Taken from the
/// official File Station API guide and verified on the real NAS on
/// 2026-10-16 (listing a missing folder answers with error 408).
const FS_NO_SUCH_FILE: i64 = 408;

/// How long a restore or permanent delete waits for File Station to finish
/// its background task. `CopyMove`/`Delete` `start` only QUEUE a task, so a
/// success envelope from `start` says nothing about the outcome. Completion is
/// confirmed by listing the recycle folder until the file has left it, using
/// only the `List` call already verified against the real NAS.
#[derive(Debug, Clone, Copy)]
pub struct TaskPolling {
    pub attempts: u32,
    pub interval: std::time::Duration,
}

/// How many completion polls in a row may answer with the same File Station
/// error before the wait gives up (about a second at the default interval).
const MAX_SAME_FS_ERRORS: u32 = 5;

impl Default for TaskPolling {
    /// About 20 seconds. Recycle and library share a volume, so a move is a
    /// rename and normally finishes within the first poll.
    fn default() -> Self {
        Self {
            attempts: 80,
            interval: std::time::Duration::from_millis(250),
        }
    }
}

/// Split a path into (parent folder, file name).
fn split_parent(path: &str) -> Result<(&str, &str), CoreError> {
    match path.rsplit_once('/') {
        Some((parent, name)) if !parent.is_empty() && !name.is_empty() => Ok((parent, name)),
        _ => Err(CoreError::UnexpectedResponse {
            message: format!("path has no parent folder: {path}"),
        }),
    }
}

/// Whether `folder` holds an entry called `name`. `Ok(None)` means the folder
/// itself does not exist (File Station error 408). Every other error,
/// including auth, is returned as is, with a File Station code kept apart so
/// the completion poll can tell a repeated refusal from a dropped connection.
async fn folder_contains(
    transport: &Transport,
    sid: &str,
    syno_token: Option<&str>,
    folder: &str,
    name: &str,
) -> Result<Option<bool>, ListError> {
    let mut offset = 0u32;
    let mut guard = PageGuard::new();
    loop {
        let query: Vec<(&str, String)> = vec![
            ("api", "SYNO.FileStation.List".to_string()),
            ("version", "2".to_string()),
            ("method", "list".to_string()),
            ("folder_path", folder.to_string()),
            ("offset", offset.to_string()),
            ("limit", LIST_PAGE_LIMIT.to_string()),
            ("_sid", sid.to_string()),
        ];
        let body = fs_get_body(transport, &query, syno_token)
            .await
            .map_err(ListError::Core)?;
        match dsm_error_code(&body) {
            Some(FS_NO_SUCH_FILE) => return Ok(None),
            Some(code) => return Err(ListError::Dsm(code)),
            None => {}
        }
        let data: FsListData = decode_fs_envelope(&body).map_err(ListError::Core)?;
        let files = data.files.unwrap_or_default();
        let n = files.len() as u32;
        if files
            .iter()
            .filter_map(decode_fs_entry)
            .any(|e| e.name == name)
        {
            return Ok(Some(true));
        }
        if n < LIST_PAGE_LIMIT {
            return Ok(Some(false));
        }
        guard.advance(folder, &files).map_err(ListError::Core)?;
        offset += LIST_PAGE_LIMIT;
    }
}

/// Poll until `recycle_path` is no longer in its recycle folder. Fails with
/// `UnexpectedResponse` naming `what` once `polling` runs out: "still in the
/// recycle bin" when the last poll saw the file, or "could not confirm" with
/// the poll error when the last listing failed. Auth errors abort at once
/// and keep the "may or may not have finished" wording, since the task was
/// already queued;
/// any other listing error counts as "not confirmed yet" and is retried, so a
/// transient blip never reads as success. `MAX_SAME_FS_ERRORS` polls in a row
/// answered with the same File Station code end the wait early, with the same
/// "could not confirm" error as a full timeout.
async fn wait_until_gone_from_recycle(
    transport: &Transport,
    sid: &str,
    syno_token: Option<&str>,
    recycle_path: &str,
    what: &str,
    polling: TaskPolling,
) -> Result<(), CoreError> {
    let (folder, name) = split_parent(recycle_path)?;
    // The outcome of the most recent poll: `None` when it saw the file still
    // there, `Some(error)` when the listing itself failed. The timeout error
    // reports this, so a failing listing is never passed off as "still there".
    let mut last_failure: Option<CoreError> = None;
    // The File Station code of the most recent poll and how many polls in a
    // row answered with it. Any other outcome starts the count again.
    let mut same_code: Option<(i64, u32)> = None;
    for attempt in 0..polling.attempts.max(1) {
        if attempt > 0 {
            tokio::time::sleep(polling.interval).await;
        }
        match folder_contains(transport, sid, syno_token, folder, name).await {
            Ok(Some(false)) | Ok(None) => return Ok(()),
            Ok(Some(true)) => {
                last_failure = None;
                same_code = None;
            }
            // The task was already queued, so an expired session here does
            // not mean nothing happened. Keep `Auth` (the caller signs the
            // user in again) but say the outcome is unknown.
            Err(ListError::Core(CoreError::Auth { message })) => {
                return Err(CoreError::Auth {
                    message: format!(
                        "{what} could not confirm completion for {name}: the session ended \
                         during the recycle bin check ({message}); it may or may not have finished"
                    ),
                })
            }
            // A File Station error (REV-F2) is retried too, but the same
            // code several times in a row is an answer, not a blip.
            Err(ListError::Dsm(code)) => {
                last_failure = Some(map_file_station_error_code(code));
                let seen = match same_code {
                    Some((last, n)) if last == code => n + 1,
                    _ => 1,
                };
                if seen >= MAX_SAME_FS_ERRORS {
                    break;
                }
                same_code = Some((code, seen));
            }
            // Anything else is retried for the whole window and, if it
            // lasts, ends with the uncertain wording.
            Err(ListError::Core(e)) => {
                last_failure = Some(e);
                same_code = None;
            }
        }
    }
    let message = match last_failure {
        None => format!("{what} did not complete: {name} is still in the recycle bin"),
        Some(e) => format!(
            "{what} could not confirm completion for {name}: the last recycle bin check \
             failed ({e}); it may or may not have finished"
        ),
    };
    Err(CoreError::UnexpectedResponse { message })
}

/// Restore one recycled file to its original library location by MOVING it out
/// of `#recycle` with `SYNO.FileStation.CopyMove` (`method=start`,
/// `overwrite=false`). The destination is derived by `original_parent_folder`.
///
/// `remove_src=true` is REQUIRED (verified against the real NAS): CopyMove
/// defaults to a copy, which leaves the file duplicated in `#recycle` after a
/// restore (so a restored item keeps showing in Recently Deleted).
/// `remove_src=true` makes it a true move, deleting the source once the copy
/// lands.
///
/// Fails closed at every step:
/// - a file with the same name already in the destination refuses the restore
///   BEFORE any move, since `overwrite=false` would otherwise skip it silently;
/// - a non-success `start` envelope is an error;
/// - `start` only queues a task, so success is reported only once the file has
///   actually left the recycle folder (see `TaskPolling`).
pub async fn restore_recycle_item(
    transport: &Transport,
    sid: &str,
    syno_token: Option<&str>,
    recycle_path: &str,
) -> Result<(), CoreError> {
    restore_recycle_item_with_polling(
        transport,
        sid,
        syno_token,
        recycle_path,
        TaskPolling::default(),
    )
    .await
}

/// `restore_recycle_item` with explicit completion polling (tests use a short
/// interval).
pub async fn restore_recycle_item_with_polling(
    transport: &Transport,
    sid: &str,
    syno_token: Option<&str>,
    recycle_path: &str,
    polling: TaskPolling,
) -> Result<(), CoreError> {
    ensure_recycle_photos_path(recycle_path)?;
    let dest = original_parent_folder(recycle_path)?;
    let (_, name) = split_parent(recycle_path)?;
    // A missing destination folder (Ok(None)) cannot collide; let the move
    // report whatever File Station makes of it.
    if folder_contains(transport, sid, syno_token, &dest, name).await? == Some(true) {
        return Err(CoreError::UnexpectedResponse {
            message: format!(
                "cannot restore {name}: a file with that name already exists in {dest}"
            ),
        });
    }
    let path_array = json_path_array(recycle_path)?;
    let form: Vec<(&str, &str)> = vec![
        ("api", "SYNO.FileStation.CopyMove"),
        ("version", "3"),
        ("method", "start"),
        ("path", &path_array),
        ("dest_folder_path", &dest),
        ("overwrite", "false"),
        ("remove_src", "true"),
        ("_sid", sid),
    ];
    let body = transport.post_form_text(&form, syno_token).await?;
    decode_fs_write_success(&body)?;
    wait_until_gone_from_recycle(transport, sid, syno_token, recycle_path, "restore", polling).await
}

/// PERMANENTLY delete one recycled file with `SYNO.FileStation.Delete`
/// (`method=start`). This is unrecoverable (it empties the file from the
/// recycle bin). Refuses any path outside the recycle bin's Photos subtree
/// before any network call. Fails closed on a non-success envelope.
pub async fn delete_recycle_item(
    transport: &Transport,
    sid: &str,
    syno_token: Option<&str>,
    recycle_path: &str,
) -> Result<(), CoreError> {
    delete_recycle_item_with_polling(
        transport,
        sid,
        syno_token,
        recycle_path,
        TaskPolling::default(),
    )
    .await
}

/// `delete_recycle_item` with explicit completion polling. Like restore,
/// `Delete start` only queues a task, so success is reported only once the
/// file has actually left the recycle folder.
pub async fn delete_recycle_item_with_polling(
    transport: &Transport,
    sid: &str,
    syno_token: Option<&str>,
    recycle_path: &str,
    polling: TaskPolling,
) -> Result<(), CoreError> {
    ensure_recycle_photos_path(recycle_path)?;
    ensure_is_recycled_file(transport, sid, syno_token, recycle_path).await?;
    let path_array = json_path_array(recycle_path)?;
    let form: Vec<(&str, &str)> = vec![
        ("api", "SYNO.FileStation.Delete"),
        ("version", "2"),
        ("method", "start"),
        ("path", &path_array),
        ("_sid", sid),
    ];
    let body = transport.post_form_text(&form, syno_token).await?;
    decode_fs_write_success(&body)?;
    wait_until_gone_from_recycle(
        transport,
        sid,
        syno_token,
        recycle_path,
        "permanent delete",
        polling,
    )
    .await
}

/// Render a thumbnail for a recycled file via `SYNO.FileStation.Thumb`
/// (`method=get`), returning the raw image bytes. `size` is passed through as
/// the `size` query param (File Station's own scale keywords). Uses
/// `map_fs_binary_or_error`, so a JSON error envelope is mapped to a `CoreError`
/// rather than handed back as bogus image bytes. UNVERIFIED against the real
/// NAS for a `#recycle` path: if Thumb rejects recycle paths, callers should
/// fall back to a placeholder on the resulting `CoreError`.
pub async fn recycle_thumbnail(
    transport: &Transport,
    sid: &str,
    syno_token: Option<&str>,
    recycle_path: &str,
    size: &str,
) -> Result<Vec<u8>, CoreError> {
    ensure_recycle_photos_path(recycle_path)?;
    // This call sends the bare path, not a JSON array, so a comma could be
    // read as a second path. The caller shows a placeholder on an error.
    if recycle_path.contains(',') {
        return Err(CoreError::UnexpectedResponse {
            message: format!("no recycle thumbnail for a path with a comma: {recycle_path:?}"),
        });
    }
    transport.throttle().await;
    let query: Vec<(&str, String)> = vec![
        ("api", "SYNO.FileStation.Thumb".to_string()),
        ("version", "2".to_string()),
        ("method", "get".to_string()),
        ("path", recycle_path.to_string()),
        ("size", size.to_string()),
        ("_sid", sid.to_string()),
    ];
    let mut request = transport.client().get(transport.entry_url()).query(&query);
    if let Some(token) = syno_token {
        request = request.header("X-SYNO-TOKEN", token);
    }
    let response = request
        .send()
        .await
        .map_err(|e| crate::transport::network_error("recycle thumbnail request failed", e))?;
    if !response.status().is_success() {
        return Err(CoreError::UnexpectedResponse {
            message: format!(
                "recycle thumbnail returned HTTP {}",
                response.status().as_u16()
            ),
        });
    }
    let content_type = response
        .headers()
        .get(reqwest::header::CONTENT_TYPE)
        .and_then(|v| v.to_str().ok())
        .map(|s| s.to_string());
    let bytes = response
        .bytes()
        .await
        .map_err(|e| crate::transport::network_error("reading recycle thumbnail body failed", e))?;
    map_fs_binary_or_error(content_type.as_deref(), &bytes)
}

/// Trigger a Photos re-index with `SYNO.Foto.Index` (`method=reindex`, no
/// params), so items restored out of `#recycle` are picked back up into the
/// Photos library. Fails closed on a non-success envelope.
pub async fn trigger_reindex(
    transport: &Transport,
    sid: &str,
    syno_token: Option<&str>,
) -> Result<(), CoreError> {
    let form: Vec<(&str, &str)> = vec![
        ("api", "SYNO.Foto.Index"),
        ("version", "1"),
        ("method", "reindex"),
        ("_sid", sid),
    ];
    let body = transport.post_form_text(&form, syno_token).await?;
    decode_write_success(&body)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn item(deleted_at: i64) -> RecycleItem {
        RecycleItem {
            media_kind: media_kind_from_filename("a.jpg"),
            recycle_path: format!("/home/#recycle/Photos/F{deleted_at}.jpg"),
            filename: format!("F{deleted_at}.jpg"),
            deleted_at,
            file_size: 1,
        }
    }

    /// VF-2: the walk's memory stays bounded. Pushing oldest first, the
    /// buffer never holds 2 * MAX_FILES items, and each trim keeps the newest.
    #[test]
    fn push_bounded_trims_at_twice_the_cap_and_keeps_the_newest() {
        let mut items = Vec::new();
        let mut peak = 0;
        for t in 0..(3 * MAX_FILES as i64) {
            push_bounded(&mut items, item(t));
            peak = peak.max(items.len());
        }
        assert!(peak < 2 * MAX_FILES, "the buffer reached {peak} items");
        let oldest_kept = items.iter().map(|i| i.deleted_at).min().unwrap();
        // Every trim keeps the newest MAX_FILES seen up to then, so nothing
        // from the first MAX_FILES pushes survives.
        assert!(
            oldest_kept >= MAX_FILES as i64,
            "a trim kept an old item: {oldest_kept}"
        );
        keep_newest(&mut items);
        assert_eq!(items.len(), MAX_FILES);
        assert_eq!(items[0].deleted_at, 3 * MAX_FILES as i64 - 1);
        assert_eq!(items[MAX_FILES - 1].deleted_at, 2 * MAX_FILES as i64);
    }

    #[test]
    fn original_parent_strips_recycle_and_filename() {
        assert_eq!(
            original_parent_folder("/home/#recycle/Photos/Trip/2020/05/IMG_0001.JPG").unwrap(),
            "/home/Photos/Trip/2020/05"
        );
    }

    #[test]
    fn original_parent_handles_a_shallow_recycle_path() {
        assert_eq!(
            original_parent_folder("/home/#recycle/Photos/IMG.JPG").unwrap(),
            "/home/Photos"
        );
    }

    #[test]
    fn original_parent_errors_without_a_recycle_segment() {
        // A path that never passed through the recycle bin has no derivable
        // origin, so restore must refuse rather than guess.
        let err = original_parent_folder("/home/Photos/iPhone/IMG.JPG").unwrap_err();
        assert!(
            matches!(err, CoreError::UnexpectedResponse { .. }),
            "got {err:?}"
        );
    }

    #[test]
    fn ensure_recycle_photos_path_accepts_files_inside_the_recycle_photos_tree() {
        for ok in [
            "/home/#recycle/Photos/a.jpg",
            "/home/#recycle/Photos/Trip/2020/05/IMG_0001.JPG",
            "/home/#recycle/Photos/dir.with.dots/..hidden.jpg",
        ] {
            assert!(ensure_recycle_photos_path(ok).is_ok(), "{ok}");
        }
    }

    #[test]
    fn ensure_recycle_photos_path_rejects_anything_else() {
        for bad in [
            "",
            "/",
            "/home/Photos/a.jpg",
            "/home/#recycle/Photos",
            "/home/#recycle/Photos/",
            "/home/#recycle/PhotosX/a.jpg",
            "/home/#recycle/Photos//a.jpg",
            "/home/#recycle/Photos/./a.jpg",
            "/home/#recycle/Photos/../a.jpg",
            "/home/#recycle/Photos/x/../../../Photos/a.jpg",
            "home/#recycle/Photos/a.jpg",
            "/home/Photos/#recycle/Photos/a.jpg",
        ] {
            assert!(ensure_recycle_photos_path(bad).is_err(), "{bad:?}");
        }
    }

    #[test]
    fn json_path_array_wraps_and_escapes() {
        assert_eq!(
            json_path_array("/home/#recycle/Photos/a.jpg").unwrap(),
            r#"["/home/#recycle/Photos/a.jpg"]"#
        );
        // A quote in the path is escaped, not left to break the JSON.
        assert_eq!(
            json_path_array(r#"/home/#recycle/a"b.jpg"#).unwrap(),
            r#"["/home/#recycle/a\"b.jpg"]"#
        );
    }

    #[test]
    fn decode_fs_entry_reads_file_facts() {
        let value = serde_json::json!({
            "isdir": false,
            "name": "IMG_0001.JPG",
            "path": "/home/#recycle/Photos/Trip/2020/05/IMG_0001.JPG",
            "additional": { "size": 2500000, "time": { "mtime": 1600000000 } }
        });
        let entry = decode_fs_entry(&value).expect("valid file decodes");
        assert!(!entry.is_dir);
        assert_eq!(entry.name, "IMG_0001.JPG");
        assert_eq!(entry.size, 2_500_000);
        assert_eq!(entry.mtime, 1_600_000_000);
    }

    #[test]
    fn decode_fs_entry_skips_entry_without_path() {
        let value = serde_json::json!({ "isdir": false, "name": "orphan.jpg" });
        assert!(decode_fs_entry(&value).is_none());
    }

    #[test]
    fn decode_fs_entry_defaults_missing_size_and_time_to_zero() {
        let value = serde_json::json!({
            "isdir": false, "name": "a.jpg", "path": "/home/#recycle/Photos/a.jpg"
        });
        let entry = decode_fs_entry(&value).expect("decodes with defaults");
        assert_eq!(entry.size, 0);
        assert_eq!(entry.mtime, 0);
    }
}

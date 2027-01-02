//! Asset upsert, windowed fetch, and per-space count.
//!
//! `fetch_assets` is the query the grid pages against: it orders rows to match
//! `idx_assets_space_taken` (space, taken_at DESC, server_id DESC) so paging by
//! offset/limit stays cheap even at 100k-asset libraries, and the `server_id`
//! tiebreak keeps paging stable when multiple assets share the same `taken_at`.

use crate::schema::map_sql;
use crate::Store;
use models::{Asset, CoreError, DayCount, MediaKind, Space};
use rusqlite::{params, OptionalExtension};
use std::collections::HashSet;

/// Converts `Space` to its storage representation (0 Personal, 1 Shared).
///
/// This is the single place in the crate that knows the Space<->i64 mapping;
/// every module that needs to store or query by space should call this pair
/// instead of re-deriving the encoding.
pub(crate) fn space_to_int(space: Space) -> i64 {
    match space {
        Space::Personal => 0,
        Space::Shared => 1,
    }
}

pub(crate) fn int_to_space(v: i64) -> Space {
    match v {
        1 => Space::Shared,
        _ => Space::Personal,
    }
}

pub(crate) fn media_kind_to_int(k: MediaKind) -> i64 {
    match k {
        MediaKind::Photo => 0,
        MediaKind::Video => 1,
        MediaKind::Unknown => 2,
    }
}

pub(crate) fn int_to_media_kind(v: i64) -> MediaKind {
    match v {
        0 => MediaKind::Photo,
        1 => MediaKind::Video,
        _ => MediaKind::Unknown,
    }
}

pub(crate) fn now_secs() -> i64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_secs() as i64)
        .unwrap_or(0)
}

/// Builds the shared `WHERE` clause and its positional bind params for the
/// Quick Filter reads (`filter_assets` / `filter_count`). `space` and
/// `in_trash = 0` are always present; each optional facet (media kind, a
/// `taken_at` floor/ceiling, a minimum rating) appends its clause ONLY when
/// `Some`, so an all-`None` filter collapses to exactly the predicate
/// `fetch_assets`/`asset_count` use. That is what makes an unfiltered Quick
/// Filter behave identically to the plain library grid.
///
/// Params are returned as owned boxes so both callers can bind them
/// positionally (anonymous `?`, filled in declaration order) via
/// `params_from_iter` and append their own `LIMIT`/`OFFSET` afterwards, without
/// re-deriving the space/media-kind integer encodings. `media_kind` binds via
/// `media_kind_to_int`, matching exactly how `upsert_asset` writes the column.
fn build_filter_where(
    space: Space,
    media_kind: Option<MediaKind>,
    taken_after: Option<i64>,
    taken_before: Option<i64>,
    min_rating: Option<u8>,
) -> (String, Vec<Box<dyn rusqlite::ToSql>>) {
    let mut clause = String::from("space = ? AND in_trash = 0");
    let mut params: Vec<Box<dyn rusqlite::ToSql>> = vec![Box::new(space_to_int(space))];
    if let Some(kind) = media_kind {
        clause.push_str(" AND media_kind = ?");
        params.push(Box::new(media_kind_to_int(kind)));
    }
    if let Some(after) = taken_after {
        clause.push_str(" AND taken_at >= ?");
        params.push(Box::new(after));
    }
    if let Some(before) = taken_before {
        clause.push_str(" AND taken_at <= ?");
        params.push(Box::new(before));
    }
    if let Some(rating) = min_rating {
        clause.push_str(" AND rating >= ?");
        params.push(Box::new(i64::from(rating)));
    }
    (clause, params)
}

/// The asset columns, in the exact order `row_to_asset` reads them. The
/// windowed reads select this list verbatim so the positional row mapping
/// stays valid and the queries can never drift out of column order as the
/// model grows.
const ASSET_SELECT_COLUMNS: &str =
    "server_id, unit_id, cache_key, filename, media_kind, taken_at, \
     added_at, width, height, file_size, server_version, space, \
     rating, description, camera, aperture, exposure_time, focal_length, \
     iso, lens, duration, framerate, video_codec, container_type, latitude, longitude";

/// Maps one row selected in `ASSET_SELECT_COLUMNS` order into an `Asset`.
/// Shared by the windowed reads so the (now 26-field) mapping lives in
/// exactly one place. `in_trash`/`trashed_at` are intentionally not read
/// back: they are legacy storage-only bookkeeping, never surfaced on the
/// `Asset` model.
fn row_to_asset(r: &rusqlite::Row) -> rusqlite::Result<Asset> {
    Ok(Asset {
        id: r.get(0)?,
        unit_id: r.get(1)?,
        cache_key: r.get(2)?,
        filename: r.get(3)?,
        media_kind: int_to_media_kind(r.get::<_, i64>(4)?),
        taken_at: r.get(5)?,
        added_at: r.get(6)?,
        width: r.get::<_, Option<i64>>(7)?.map(|v| v as u32),
        height: r.get::<_, Option<i64>>(8)?.map(|v| v as u32),
        file_size: r.get::<_, Option<i64>>(9)?.map(|v| v as u64),
        server_version: r.get(10)?,
        space: int_to_space(r.get::<_, i64>(11)?),
        rating: r.get::<_, i64>(12)? as i32,
        description: r.get(13)?,
        camera: r.get(14)?,
        aperture: r.get(15)?,
        exposure_time: r.get(16)?,
        focal_length: r.get(17)?,
        iso: r.get(18)?,
        lens: r.get(19)?,
        duration: r.get(20)?,
        framerate: r.get(21)?,
        video_codec: r.get(22)?,
        container_type: r.get(23)?,
        latitude: r.get::<_, Option<f64>>(24)?,
        longitude: r.get::<_, Option<f64>>(25)?,
    })
}

/// `day_start` of the trailing "Unknown Date" histogram bucket (NULL
/// `taken_at`). `i64::MIN` is not a multiple of 86400, so it can never equal
/// the `day_start` of a real day, including day 0 (1970-01-01 UTC).
pub(crate) const UNKNOWN_DATE_DAY_START: i64 = i64::MIN;

/// The smallest multiple of 86400 at or above `i64::MIN`. A `taken_at` below
/// it would floor to a day start under `i64::MIN`, which overflows in SQLite
/// and turns the column into a REAL. `date_histogram` counts those rows in
/// the Unknown Date bucket instead.
pub(crate) const LOWEST_FLOORABLE_TAKEN_AT: i64 =
    i64::MIN + (86_400 - i64::MIN.rem_euclid(86_400)) % 86_400;

/// The grid's windowed read for `fetch_assets`. Kept as a function so the
/// query plan test checks the exact SQL the grid runs.
///
/// SQLite sorts NULL below every value, so `taken_at DESC` already puts
/// undated rows last. Do not add a `(taken_at IS NULL)` term: it does not
/// match `idx_assets_space_taken`, and the planner then sorts the whole space
/// into a temp b-tree on every page.
fn fetch_assets_sql() -> String {
    format!(
        "SELECT {ASSET_SELECT_COLUMNS}
             FROM assets
             WHERE space = ?1 AND in_trash = 0
             ORDER BY taken_at DESC, server_id DESC
             LIMIT ?2 OFFSET ?3"
    )
}

/// The Quick Filter windowed read, for a `WHERE` clause built by
/// `build_filter_where`. Same order as `fetch_assets_sql`.
fn filter_assets_sql(where_clause: &str) -> String {
    format!(
        "SELECT {ASSET_SELECT_COLUMNS}
             FROM assets
             WHERE {where_clause}
             ORDER BY taken_at DESC, server_id DESC
             LIMIT ? OFFSET ?"
    )
}

impl Store {
    /// Commits the open transaction. A COMMIT can fail (a deferred constraint,
    /// SQLITE_BUSY, a full disk) and SQLite then leaves the transaction open,
    /// so every later `BEGIN` on this connection would fail too. Roll back on
    /// failure so the connection is usable again.
    fn commit_or_rollback(&self) -> Result<(), CoreError> {
        if let Err(e) = self.conn.execute_batch("COMMIT") {
            if !self.conn.is_autocommit() {
                let _ = self.conn.execute_batch("ROLLBACK");
            }
            return Err(map_sql(e));
        }
        Ok(())
    }

    /// Inserts a new asset row or updates it in place, keyed on `(space, server_id)`.
    /// Re-crawling the same server item never duplicates a row.
    pub fn upsert_asset(&self, asset: &Asset) -> Result<(), CoreError> {
        // NOTE: `in_trash` / `trashed_at` (schema v2) are deliberately absent
        // from the ON CONFLICT DO UPDATE SET below. A re-crawl re-upserts an
        // asset with server-derived fields only; it must NEVER reach in and
        // un-trash an item the user moved to the app trash. Leaving those two
        // columns out of the SET is exactly what preserves them across a
        // re-crawl (regression-tested in `upsert_preserves_trash_flag_*`). The
        // v3 metadata columns and the v4 latitude/longitude columns ARE in the
        // SET so a re-crawl refreshes EXIF/rating/video metadata and GPS as the
        // NAS reports it.
        self.conn
            .execute(
                "INSERT INTO assets
                    (space, server_id, unit_id, cache_key, filename, media_kind,
                     taken_at, added_at, width, height, file_size, server_version,
                     rating, description, camera, aperture, exposure_time, focal_length,
                     iso, lens, duration, framerate, video_codec, container_type,
                     latitude, longitude, updated_at)
                 VALUES (?1,?2,?3,?4,?5,?6,?7,?8,?9,?10,?11,?12,?13,?14,?15,?16,?17,?18,?19,?20,?21,?22,?23,?24,?25,?26,?27)
                 ON CONFLICT(space, server_id) DO UPDATE SET
                     unit_id        = excluded.unit_id,
                     cache_key      = excluded.cache_key,
                     filename       = excluded.filename,
                     media_kind     = excluded.media_kind,
                     taken_at       = excluded.taken_at,
                     added_at       = excluded.added_at,
                     width          = excluded.width,
                     height         = excluded.height,
                     file_size      = excluded.file_size,
                     server_version = excluded.server_version,
                     rating         = excluded.rating,
                     description    = excluded.description,
                     camera         = excluded.camera,
                     aperture       = excluded.aperture,
                     exposure_time  = excluded.exposure_time,
                     focal_length   = excluded.focal_length,
                     iso            = excluded.iso,
                     lens           = excluded.lens,
                     duration       = excluded.duration,
                     framerate      = excluded.framerate,
                     video_codec    = excluded.video_codec,
                     container_type = excluded.container_type,
                     latitude       = excluded.latitude,
                     longitude      = excluded.longitude,
                     updated_at     = excluded.updated_at",
                params![
                    space_to_int(asset.space),
                    asset.id,
                    asset.unit_id,
                    asset.cache_key,
                    asset.filename,
                    media_kind_to_int(asset.media_kind),
                    asset.taken_at,
                    asset.added_at,
                    asset.width,
                    asset.height,
                    asset.file_size,
                    asset.server_version,
                    asset.rating,
                    asset.description,
                    asset.camera,
                    asset.aperture,
                    asset.exposure_time,
                    asset.focal_length,
                    asset.iso,
                    asset.lens,
                    asset.duration,
                    asset.framerate,
                    asset.video_codec,
                    asset.container_type,
                    asset.latitude,
                    asset.longitude,
                    now_secs(),
                ],
            )
            .map_err(map_sql)?;
        Ok(())
    }

    /// Upserts a batch of assets in a single transaction. Used by the crawl/sync
    /// engine so a page of server results lands atomically.
    pub fn upsert_assets(&self, assets: &[Asset]) -> Result<(), CoreError> {
        self.conn.execute_batch("BEGIN").map_err(map_sql)?;
        for a in assets {
            if let Err(e) = self.upsert_asset(a) {
                let _ = self.conn.execute_batch("ROLLBACK");
                return Err(e);
            }
        }
        self.commit_or_rollback()?;
        Ok(())
    }

    /// Total number of NON-TRASHED assets stored for `space`. Items moved to
    /// the app trash (`in_trash = 1`) are excluded so the library-grid count
    /// matches what `fetch_assets` returns.
    pub fn asset_count(&self, space: Space) -> Result<u64, CoreError> {
        let n: i64 = self
            .conn
            .query_row(
                "SELECT COUNT(*) FROM assets WHERE space = ?1 AND in_trash = 0",
                params![space_to_int(space)],
                |r| r.get(0),
            )
            .map_err(map_sql)?;
        Ok(n as u64)
    }

    /// Deletes every local row in `space` whose `server_id` is not in
    /// `keep_ids`. Used by delta reconciliation to mirror server-side
    /// deletions: after paging the *entire* current server listing for a
    /// space, any local row absent from that listing is stale and is removed
    /// so the local mirror matches server reality. This only ever removes
    /// local rows; it never talks to the NAS and never deletes anything
    /// server-side.
    ///
    /// An empty `keep_ids` removes nothing: it means the listing brought
    /// nothing, and must never read as "every photo is gone".
    pub fn delete_assets_not_in(&self, space: Space, keep_ids: &[i64]) -> Result<u64, CoreError> {
        if keep_ids.is_empty() {
            return Ok(0);
        }
        self.conn.execute_batch("BEGIN").map_err(map_sql)?;
        let deleted = match self.sweep_not_in(space, keep_ids) {
            Ok(n) => n,
            Err(e) => {
                let _ = self.conn.execute_batch("ROLLBACK");
                return Err(map_sql(e));
            }
        };
        self.commit_or_rollback()?;
        Ok(deleted as u64)
    }

    /// The body of `delete_assets_not_in`, run inside the caller's
    /// transaction. The keep set goes into a TEMP table one row at a time and
    /// the sweep is a single anti-join against it, so no statement ever binds
    /// more than one variable per id list. Binding one `?` per id fails above
    /// SQLite's 32,766 variable limit, and chunking a `NOT IN` list is wrong
    /// (each chunk would delete every row the other chunks keep).
    fn sweep_not_in(&self, space: Space, keep_ids: &[i64]) -> rusqlite::Result<usize> {
        self.conn.execute_batch(
            "CREATE TEMP TABLE IF NOT EXISTS reconcile_keep (id INTEGER PRIMARY KEY);
             DELETE FROM temp.reconcile_keep;",
        )?;
        {
            let mut insert = self
                .conn
                .prepare_cached("INSERT OR IGNORE INTO temp.reconcile_keep (id) VALUES (?1)")?;
            for id in keep_ids {
                insert.execute([id])?;
            }
        }
        let deleted = self.conn.execute(
            "DELETE FROM assets WHERE space = ?1
                 AND server_id NOT IN (SELECT id FROM temp.reconcile_keep)",
            params![space_to_int(space)],
        )?;
        self.conn.execute_batch("DELETE FROM temp.reconcile_keep")?;
        Ok(deleted)
    }

    /// Returns a window of assets for `space`, newest-first by `taken_at` with
    /// `server_id` as a tiebreak (NULLs last). The ORDER BY matches
    /// `idx_assets_space_taken` exactly, so the planner walks that index in
    /// order with no sort as the library grows (pinned by
    /// `grid_reads_walk_the_taken_index_without_a_sort`), and the tiebreak guarantees paging by offset/limit never
    /// skips or duplicates a row when two assets share the same `taken_at`.
    pub fn fetch_assets(
        &self,
        space: Space,
        offset: u32,
        limit: u32,
    ) -> Result<Vec<Asset>, CoreError> {
        let sql = fetch_assets_sql();
        let mut stmt = self.conn.prepare(&sql).map_err(map_sql)?;
        let rows = stmt
            .query_map(
                params![space_to_int(space), limit as i64, offset as i64],
                row_to_asset,
            )
            .map_err(map_sql)?;
        let mut out = Vec::new();
        for row in rows {
            out.push(row.map_err(map_sql)?);
        }
        Ok(out)
    }

    /// The server id of every asset `fetch_assets` would return for `space`.
    /// A sync needs them all at once, and the rows themselves take more than
    /// 1 KB each in memory.
    pub fn server_ids(&self, space: Space) -> Result<HashSet<i64>, CoreError> {
        let mut stmt = self
            .conn
            .prepare("SELECT server_id FROM assets WHERE space = ?1 AND in_trash = 0")
            .map_err(map_sql)?;
        let ids = stmt
            .query_map(params![space_to_int(space)], |r| r.get(0))
            .map_err(map_sql)?;
        ids.collect::<rusqlite::Result<_>>().map_err(map_sql)
    }

    /// One asset of `space`, or `None` when `fetch_assets` would not return it.
    pub fn asset(&self, space: Space, server_id: i64) -> Result<Option<Asset>, CoreError> {
        let sql = format!(
            "SELECT {ASSET_SELECT_COLUMNS}
                 FROM assets
                 WHERE space = ?1 AND server_id = ?2 AND in_trash = 0"
        );
        self.conn
            .prepare_cached(&sql)
            .and_then(|mut stmt| {
                stmt.query_row(params![space_to_int(space), server_id], row_to_asset)
                    .optional()
            })
            .map_err(map_sql)
    }

    /// Returns every asset in `space` that has a GPS coordinate (both latitude
    /// and longitude non-null), newest first. Backs the Map view, which plots
    /// located photos. Not windowed: the located subset is small relative to the
    /// library and the map needs them all at once to cluster. Trashed items
    /// (`in_trash = 1`) are excluded, matching `fetch_assets`.
    pub fn located_assets(&self, space: Space) -> Result<Vec<Asset>, CoreError> {
        let sql = format!(
            "SELECT {ASSET_SELECT_COLUMNS}
                 FROM assets
                 WHERE space = ?1 AND in_trash = 0
                   AND latitude IS NOT NULL AND longitude IS NOT NULL
                 ORDER BY taken_at DESC, server_id DESC"
        );
        let mut stmt = self.conn.prepare(&sql).map_err(map_sql)?;
        let rows = stmt
            .query_map(params![space_to_int(space)], row_to_asset)
            .map_err(map_sql)?;
        let mut out = Vec::new();
        for row in rows {
            out.push(row.map_err(map_sql)?);
        }
        Ok(out)
    }

    /// Returns a window of assets for `space` matching the Quick Filter facets,
    /// in the exact same order as `fetch_assets` (newest `taken_at` first,
    /// `server_id` tiebreak, NULL `taken_at` last), so paging by
    /// `offset`/`limit` stays stable across the two. Every facet is optional; a
    /// facet left `None` imposes no constraint. Passing every facet `None`
    /// returns exactly what `fetch_assets` returns for the same window (see
    /// `filter_with_no_facets_equals_fetch_assets`).
    ///
    /// A `taken_after`/`taken_before` bound excludes NULL-`taken_at` rows,
    /// because a SQL comparison against NULL is never true. That is the
    /// intended behaviour: an undated asset cannot satisfy a "taken between"
    /// constraint, so it drops out of a date-filtered view.
    #[allow(clippy::too_many_arguments)] // one optional param per facet; photoscore calls this directly
    pub fn filter_assets(
        &self,
        space: Space,
        media_kind: Option<MediaKind>,
        taken_after: Option<i64>,
        taken_before: Option<i64>,
        min_rating: Option<u8>,
        offset: u32,
        limit: u32,
    ) -> Result<Vec<Asset>, CoreError> {
        let (where_clause, mut params) =
            build_filter_where(space, media_kind, taken_after, taken_before, min_rating);
        let sql = filter_assets_sql(&where_clause);
        params.push(Box::new(limit as i64));
        params.push(Box::new(offset as i64));
        let mut stmt = self.conn.prepare(&sql).map_err(map_sql)?;
        let rows = stmt
            .query_map(rusqlite::params_from_iter(params), row_to_asset)
            .map_err(map_sql)?;
        let mut out = Vec::new();
        for row in rows {
            out.push(row.map_err(map_sql)?);
        }
        Ok(out)
    }

    /// Number of non-trashed assets in `space` matching the same Quick Filter
    /// facets as `filter_assets`. With every facet `None` this equals
    /// `asset_count(space)`. Lets the grid size a filtered result set (for
    /// windowing and readiness) without paging the rows.
    pub fn filter_count(
        &self,
        space: Space,
        media_kind: Option<MediaKind>,
        taken_after: Option<i64>,
        taken_before: Option<i64>,
        min_rating: Option<u8>,
    ) -> Result<u64, CoreError> {
        let (where_clause, params) =
            build_filter_where(space, media_kind, taken_after, taken_before, min_rating);
        let sql = format!("SELECT COUNT(*) FROM assets WHERE {where_clause}");
        let n: i64 = self
            .conn
            .query_row(&sql, rusqlite::params_from_iter(params), |r| r.get(0))
            .map_err(map_sql)?;
        Ok(n as u64)
    }

    /// Groups the non-trashed assets in `space` into one bucket per calendar
    /// day of `taken_at`, newest day first, for the grid's date-section
    /// headers and scrubber. A cheap `GROUP BY` (never loads the rows), so the
    /// grid can build its section structure without paging the whole library.
    ///
    /// CRITICAL ordering invariant: the concatenation of the returned buckets,
    /// and the counts within each, exactly reproduces `fetch_assets`' global
    /// ordering, so section `s`, row `r` maps to the flat absolute index
    /// `(sum of counts of all newer buckets) + r`. This holds because the
    /// bucketing key (the UTC day start, `taken_at` floored to a multiple of
    /// 86400) is monotonic with
    /// `taken_at`: every row of a newer day has a strictly larger `taken_at`
    /// than every row of an older day, so `fetch_assets`' `taken_at DESC`
    /// order visits whole days in the same newest-first order this returns,
    /// and within a day the counts line up regardless of the intra-day
    /// `server_id DESC` tiebreak. The floor is computed as
    /// `taken_at - ((taken_at % 86400) + 86400) % 86400` because SQLite's `/`
    /// and `%` truncate toward zero: plain division would fold the day before
    /// the epoch (-86400..=-1) into day 0.
    ///
    /// Assets with a NULL `taken_at` are collected into a single trailing
    /// bucket with `day_start = UNKNOWN_DATE_DAY_START` (`i64::MIN`), a key no
    /// real day can have, matching `fetch_assets` sorting NULL rows last. Rows
    /// below `LOWEST_FLOORABLE_TAKEN_AT` join it too, since their day start
    /// would overflow. The bucket is omitted entirely when the space has no such rows.
    /// The returned counts sum to `asset_count(space)` (same filters).
    pub fn date_histogram(&self, space: Space) -> Result<Vec<DayCount>, CoreError> {
        let mut stmt = self
            .conn
            .prepare(
                "SELECT taken_at - (((taken_at % 86400) + 86400) % 86400) AS day_start,
                        COUNT(*) AS n
                     FROM assets
                     WHERE space = ?1 AND in_trash = 0 AND taken_at >= ?2
                     GROUP BY day_start
                     ORDER BY day_start DESC",
            )
            .map_err(map_sql)?;
        let rows = stmt
            .query_map(
                params![space_to_int(space), LOWEST_FLOORABLE_TAKEN_AT],
                |r| {
                    Ok(DayCount {
                        day_start: r.get::<_, i64>(0)?,
                        count: r.get::<_, i64>(1)? as u32,
                    })
                },
            )
            .map_err(map_sql)?;
        let mut out = Vec::new();
        for row in rows {
            out.push(row.map_err(map_sql)?);
        }
        // Trailing "Unknown Date" bucket for NULL taken_at rows (which
        // fetch_assets orders last), appended only when there are any. Rows
        // too old to floor without overflow are the oldest dated rows, so
        // fetch_assets orders them directly before the NULL rows and the
        // bucket stays one contiguous run.
        let null_count: i64 = self
            .conn
            .query_row(
                "SELECT COUNT(*) FROM assets WHERE space = ?1 AND in_trash = 0
                     AND (taken_at IS NULL OR taken_at < ?2)",
                params![space_to_int(space), LOWEST_FLOORABLE_TAKEN_AT],
                |r| r.get(0),
            )
            .map_err(map_sql)?;
        if null_count > 0 {
            out.push(DayCount {
                day_start: UNKNOWN_DATE_DAY_START,
                count: null_count as u32,
            });
        }
        Ok(out)
    }

    /// Removes the local rows for `ids` in `space` entirely, inside a single
    /// transaction. Used by permanent delete AFTER the NAS has confirmed the
    /// item is gone: unlike `delete_assets_not_in` (a reconciliation sweep),
    /// this targets an explicit id list. Space-scoped so a Personal delete
    /// never removes a Shared row. An empty `ids` slice is a no-op.
    ///
    /// Local-only: never talks to the NAS.
    pub fn delete_assets(&self, space: Space, ids: &[i64]) -> Result<u64, CoreError> {
        if ids.is_empty() {
            return Ok(0);
        }
        self.conn.execute_batch("BEGIN").map_err(map_sql)?;
        let deleted = match self.delete_ids_chunked(space, ids) {
            Ok(n) => n,
            Err(e) => {
                let _ = self.conn.execute_batch("ROLLBACK");
                return Err(map_sql(e));
            }
        };
        self.commit_or_rollback()?;
        Ok(deleted as u64)
    }

    /// The body of `delete_assets`, run inside the caller's transaction. An
    /// `IN` list can be split safely (unlike `NOT IN`), so the ids are bound
    /// in chunks well below SQLite's 32,766 variable limit.
    fn delete_ids_chunked(&self, space: Space, ids: &[i64]) -> rusqlite::Result<usize> {
        const CHUNK: usize = 500;
        let space_param = space_to_int(space);
        let mut deleted = 0;
        for chunk in ids.chunks(CHUNK) {
            let placeholders: Vec<String> =
                (0..chunk.len()).map(|i| format!("?{}", i + 2)).collect();
            let sql = format!(
                "DELETE FROM assets WHERE space = ?1 AND server_id IN ({})",
                placeholders.join(",")
            );
            let mut params_vec: Vec<&dyn rusqlite::ToSql> = Vec::with_capacity(chunk.len() + 1);
            params_vec.push(&space_param);
            for id in chunk {
                params_vec.push(id);
            }
            deleted += self.conn.execute(&sql, params_vec.as_slice())?;
        }
        Ok(deleted)
    }
}

#[cfg(test)]
mod tests {
    use super::{LOWEST_FLOORABLE_TAKEN_AT, UNKNOWN_DATE_DAY_START};
    use crate::Store;
    use models::{Asset, DayCount, MediaKind, Space};

    /// Test-only: flags a Personal row as trashed, the way an older build did.
    /// No production code sets the flag any more.
    fn flag_trashed(store: &Store, server_id: i64, trashed_at: i64) {
        store
            .conn
            .execute(
                "UPDATE assets SET in_trash = 1, trashed_at = ?1 WHERE space = 0 AND server_id = ?2",
                rusqlite::params![trashed_at, server_id],
            )
            .unwrap();
    }

    fn trashed_count(store: &Store) -> i64 {
        store
            .conn
            .query_row("SELECT COUNT(*) FROM assets WHERE in_trash = 1", [], |r| {
                r.get(0)
            })
            .unwrap()
    }

    fn asset(space: Space, id: i64, taken: Option<i64>, ver: Option<i64>) -> Asset {
        Asset {
            id,
            unit_id: id + 1000,
            cache_key: format!("ck{id}"),
            filename: format!("IMG_{id}.jpg"),
            media_kind: MediaKind::Photo,
            taken_at: taken,
            added_at: Some(1000),
            width: Some(4000),
            height: Some(3000),
            file_size: Some(2_000_000),
            space,
            server_version: ver,
            ..Default::default()
        }
    }

    #[test]
    fn upsert_then_count_and_fetch_newest_first() {
        let store = Store::open_in_memory().unwrap();
        store
            .upsert_asset(&asset(Space::Personal, 1, Some(100), Some(1)))
            .unwrap();
        store
            .upsert_asset(&asset(Space::Personal, 2, Some(300), Some(1)))
            .unwrap();
        store
            .upsert_asset(&asset(Space::Personal, 3, Some(200), Some(1)))
            .unwrap();
        store
            .upsert_asset(&asset(Space::Shared, 9, Some(999), Some(1)))
            .unwrap();
        assert_eq!(store.asset_count(Space::Personal).unwrap(), 3);
        assert_eq!(store.asset_count(Space::Shared).unwrap(), 1);
        let page = store.fetch_assets(Space::Personal, 0, 10).unwrap();
        let ids: Vec<i64> = page.iter().map(|a| a.id).collect();
        assert_eq!(ids, vec![2, 3, 1]);
        assert_eq!(page[0].space, Space::Personal);
    }

    /// The sync compares with `server_ids` and `asset`, so they must agree with
    /// `fetch_assets` on which rows there are and on every field.
    #[test]
    fn server_ids_and_asset_agree_with_fetch_assets() {
        let store = Store::open_in_memory().unwrap();
        let mut full = asset(Space::Personal, 1, Some(100), Some(7));
        full.description = "d".into();
        full.rating = 4;
        full.latitude = Some(59.913_868_123_4);
        store
            .upsert_assets(&[
                full,
                asset(Space::Personal, 2, None, None),
                asset(Space::Personal, 3, Some(300), None),
                asset(Space::Shared, 1, Some(5), None),
                asset(Space::Shared, 9, Some(5), None),
            ])
            .unwrap();
        flag_trashed(&store, 3, 1);

        for space in [Space::Personal, Space::Shared] {
            let rows = store.fetch_assets(space, 0, 10).unwrap();
            assert_eq!(rows.len(), 2);
            assert_eq!(
                store.server_ids(space).unwrap(),
                rows.iter().map(|a| a.id).collect()
            );
            for row in rows {
                assert_eq!(store.asset(space, row.id).unwrap(), Some(row));
            }
        }
        assert_eq!(store.asset(Space::Personal, 3).unwrap(), None, "trashed");
        assert_eq!(store.asset(Space::Personal, 9).unwrap(), None, "shared");
    }

    /// unit_id must survive upsert followed by a windowed fetch, and must
    /// update in place when a re-crawl reports a new unit_id for the same
    /// (space, server_id) row (mirrors how the real endpoint keys
    /// thumbnails/downloads on unit_id, not the item id).
    #[test]
    fn unit_id_round_trips_through_upsert_and_windowed_fetch() {
        let store = Store::open_in_memory().unwrap();
        let mut a = asset(Space::Personal, 73459, Some(100), Some(1));
        a.unit_id = 55805;
        store.upsert_asset(&a).unwrap();

        let page = store.fetch_assets(Space::Personal, 0, 10).unwrap();
        assert_eq!(page.len(), 1);
        assert_eq!(page[0].unit_id, 55805);

        // Re-upsert the same server_id with a different unit_id: the stored
        // row must update, not keep the stale value.
        let mut updated = a.clone();
        updated.unit_id = 60000;
        store.upsert_asset(&updated).unwrap();
        let page = store.fetch_assets(Space::Personal, 0, 10).unwrap();
        assert_eq!(page[0].unit_id, 60000);
    }

    #[test]
    fn upsert_is_idempotent_on_space_server_id() {
        let store = Store::open_in_memory().unwrap();
        store
            .upsert_asset(&asset(Space::Personal, 1, Some(100), Some(1)))
            .unwrap();
        let mut updated = asset(Space::Personal, 1, Some(555), Some(2));
        updated.cache_key = "ck1-new".into();
        store.upsert_asset(&updated).unwrap();
        assert_eq!(store.asset_count(Space::Personal).unwrap(), 1);
        let page = store.fetch_assets(Space::Personal, 0, 10).unwrap();
        assert_eq!(page[0].cache_key, "ck1-new");
        assert_eq!(page[0].taken_at, Some(555));
        assert_eq!(page[0].server_version, Some(2));
    }

    /// The full query plan of `sql`, one detail line per row.
    fn query_plan(store: &Store, sql: &str, params: &[&dyn rusqlite::ToSql]) -> String {
        let mut stmt = store
            .conn
            .prepare(&format!("EXPLAIN QUERY PLAN {sql}"))
            .unwrap();
        let rows = stmt
            .query_map(params, |r| r.get::<_, String>(3))
            .unwrap()
            .map(|r| r.unwrap())
            .collect::<Vec<_>>();
        rows.join("\n")
    }

    /// The grid pages with `fetch_assets` and `filter_assets` on every
    /// scroll. Their order must be served by `idx_assets_space_taken`, or
    /// SQLite sorts every row of the space into a temp b-tree per page.
    #[test]
    fn grid_reads_walk_the_taken_index_without_a_sort() {
        let store = Store::open_in_memory().unwrap();
        for id in 1..=50 {
            let taken = if id % 7 == 0 { None } else { Some(id * 1000) };
            store
                .upsert_asset(&asset(Space::Personal, id, taken, Some(1)))
                .unwrap();
        }
        let fetch_plan = query_plan(&store, &super::fetch_assets_sql(), &[&0i64, &200i64, &0i64]);
        assert!(
            !fetch_plan.contains("TEMP B-TREE") && fetch_plan.contains("idx_assets_space_taken"),
            "fetch_assets plan must use the taken index without a sort:\n{fetch_plan}"
        );

        let (clause, _) = super::build_filter_where(Space::Personal, None, None, None, None);
        let filter_plan = query_plan(
            &store,
            &super::filter_assets_sql(&clause),
            &[&0i64, &200i64, &0i64],
        );
        assert!(
            !filter_plan.contains("TEMP B-TREE") && filter_plan.contains("idx_assets_space_taken"),
            "unfiltered filter_assets plan must use the taken index without a sort:\n{filter_plan}"
        );
    }

    /// Makes the next COMMIT on `store` fail: a trigger on `event` writes a
    /// row that violates a DEFERRED foreign key, which SQLite only checks at
    /// COMMIT. A failed COMMIT leaves the transaction open unless the caller
    /// rolls back.
    fn poison_next_commit(store: &Store, event: &str) {
        store
            .conn
            .execute_batch(&format!(
                "PRAGMA foreign_keys = ON;
                 CREATE TABLE fk_parent (id INTEGER PRIMARY KEY);
                 CREATE TABLE fk_child (
                     pid INTEGER REFERENCES fk_parent(id) DEFERRABLE INITIALLY DEFERRED
                 );
                 CREATE TRIGGER poison AFTER {event} ON assets
                 BEGIN INSERT INTO fk_child (pid) VALUES (999); END;"
            ))
            .unwrap();
    }

    fn assert_recovers_after_failed_commit(store: &Store, what: &str) {
        assert!(
            store.conn.is_autocommit(),
            "{what}: a failed COMMIT must not leave the transaction open"
        );
        store.conn.execute_batch("DROP TRIGGER poison").unwrap();
        store
            .upsert_assets(&[asset(Space::Personal, 77, Some(7), Some(1))])
            .unwrap_or_else(|e| panic!("{what}: a later batch must succeed, got {e:?}"));
    }

    #[test]
    fn failed_commit_in_upsert_assets_rolls_back_and_frees_the_connection() {
        let store = Store::open_in_memory().unwrap();
        poison_next_commit(&store, "INSERT");
        assert!(store
            .upsert_assets(&[asset(Space::Personal, 1, Some(1), Some(1))])
            .is_err());
        assert_recovers_after_failed_commit(&store, "upsert_assets");
        let ids: Vec<i64> = store
            .fetch_assets(Space::Personal, 0, 10)
            .unwrap()
            .iter()
            .map(|a| a.id)
            .collect();
        assert_eq!(ids, vec![77], "the failed batch must have been rolled back");
    }

    #[test]
    fn failed_commit_in_delete_assets_not_in_rolls_back_and_frees_the_connection() {
        let store = Store::open_in_memory().unwrap();
        store
            .upsert_assets(&[asset(Space::Personal, 1, Some(1), Some(1))])
            .unwrap();
        poison_next_commit(&store, "DELETE");
        assert!(store.delete_assets_not_in(Space::Personal, &[2]).is_err());
        assert_recovers_after_failed_commit(&store, "delete_assets_not_in");
        assert_eq!(store.asset_count(Space::Personal).unwrap(), 2);
    }

    #[test]
    fn failed_commit_in_delete_assets_rolls_back_and_frees_the_connection() {
        let store = Store::open_in_memory().unwrap();
        store
            .upsert_assets(&[asset(Space::Personal, 1, Some(1), Some(1))])
            .unwrap();
        poison_next_commit(&store, "DELETE");
        assert!(store.delete_assets(Space::Personal, &[1]).is_err());
        assert_recovers_after_failed_commit(&store, "delete_assets");
        assert_eq!(store.asset_count(Space::Personal).unwrap(), 2);
    }

    #[test]
    fn null_taken_at_sorts_last() {
        let store = Store::open_in_memory().unwrap();
        store
            .upsert_asset(&asset(Space::Personal, 1, Some(100), Some(1)))
            .unwrap();
        store
            .upsert_asset(&asset(Space::Personal, 2, None, Some(1)))
            .unwrap();
        let ids: Vec<i64> = store
            .fetch_assets(Space::Personal, 0, 10)
            .unwrap()
            .iter()
            .map(|a| a.id)
            .collect();
        assert_eq!(ids, vec![1, 2]);
    }

    #[test]
    fn windowing_offset_limit() {
        let store = Store::open_in_memory().unwrap();
        for id in 1..=5 {
            store
                .upsert_asset(&asset(Space::Personal, id, Some(id * 10), Some(1)))
                .unwrap();
        }
        let ids: Vec<i64> = store
            .fetch_assets(Space::Personal, 1, 2)
            .unwrap()
            .iter()
            .map(|a| a.id)
            .collect();
        assert_eq!(ids, vec![4, 3]);
    }

    #[test]
    fn upserting_same_asset_again_does_not_increase_count() {
        let store = Store::open_in_memory().unwrap();
        for _ in 0..3 {
            store
                .upsert_asset(&asset(Space::Personal, 1, Some(100), Some(1)))
                .unwrap();
        }
        assert_eq!(store.asset_count(Space::Personal).unwrap(), 1);
    }

    #[test]
    fn upsert_assets_batch_is_idempotent() {
        let store = Store::open_in_memory().unwrap();
        let batch: Vec<Asset> = (1..=10)
            .map(|id| asset(Space::Personal, id, Some(id * 10), Some(1)))
            .collect();
        store.upsert_assets(&batch).unwrap();
        store.upsert_assets(&batch).unwrap();
        assert_eq!(store.asset_count(Space::Personal).unwrap(), 10);
    }

    /// Paging must be stable (no skips, no duplicates) even when several assets
    /// share the same `taken_at`, because the grid pages purely by offset/limit
    /// and relies on the `server_id DESC` tiebreak to keep a total order.
    #[test]
    fn paging_with_tied_taken_at_has_no_duplicates_or_skips() {
        let store = Store::open_in_memory().unwrap();
        // 12 assets: ids 1..=6 all share taken_at=100, ids 7..=12 all share taken_at=200.
        for id in 1..=6 {
            store
                .upsert_asset(&asset(Space::Personal, id, Some(100), Some(1)))
                .unwrap();
        }
        for id in 7..=12 {
            store
                .upsert_asset(&asset(Space::Personal, id, Some(200), Some(1)))
                .unwrap();
        }
        assert_eq!(store.asset_count(Space::Personal).unwrap(), 12);

        let mut seen: Vec<i64> = Vec::new();
        let page_size = 5u32;
        let mut offset = 0u32;
        loop {
            let page = store
                .fetch_assets(Space::Personal, offset, page_size)
                .unwrap();
            if page.is_empty() {
                break;
            }
            seen.extend(page.iter().map(|a| a.id));
            offset += page_size;
        }

        // Expect exactly the 200-taken_at group (12..7 descending server_id) followed
        // by the 100-taken_at group (6..1 descending server_id) with no repeats.
        let expected: Vec<i64> = vec![12, 11, 10, 9, 8, 7, 6, 5, 4, 3, 2, 1];
        assert_eq!(seen, expected);

        let unique: std::collections::HashSet<i64> = seen.iter().copied().collect();
        assert_eq!(unique.len(), seen.len(), "paging produced duplicates");
        assert_eq!(unique.len(), 12, "paging skipped an asset");
    }

    #[test]
    fn fetch_assets_does_not_leak_across_spaces() {
        let store = Store::open_in_memory().unwrap();
        store
            .upsert_asset(&asset(Space::Personal, 1, Some(100), Some(1)))
            .unwrap();
        store
            .upsert_asset(&asset(Space::Shared, 2, Some(200), Some(1)))
            .unwrap();
        store
            .upsert_asset(&asset(Space::Shared, 3, Some(300), Some(1)))
            .unwrap();

        let personal = store.fetch_assets(Space::Personal, 0, 100).unwrap();
        assert_eq!(personal.len(), 1);
        assert!(personal.iter().all(|a| a.space == Space::Personal));
        assert!(personal.iter().all(|a| a.id != 2 && a.id != 3));

        let shared = store.fetch_assets(Space::Shared, 0, 100).unwrap();
        assert_eq!(shared.len(), 2);
        assert!(shared.iter().all(|a| a.space == Space::Shared));
    }

    #[test]
    fn delete_assets_not_in_removes_only_stale_rows_in_space() {
        let store = Store::open_in_memory().unwrap();
        store
            .upsert_asset(&asset(Space::Personal, 1, Some(100), Some(1)))
            .unwrap();
        store
            .upsert_asset(&asset(Space::Personal, 2, Some(200), Some(1)))
            .unwrap();
        store
            .upsert_asset(&asset(Space::Personal, 3, Some(300), Some(1)))
            .unwrap();
        store
            .upsert_asset(&asset(Space::Shared, 9, Some(999), Some(1)))
            .unwrap();

        let deleted = store
            .delete_assets_not_in(Space::Personal, &[1, 3])
            .unwrap();
        assert_eq!(deleted, 1);

        let ids: Vec<i64> = store
            .fetch_assets(Space::Personal, 0, 10)
            .unwrap()
            .iter()
            .map(|a| a.id)
            .collect();
        assert_eq!(ids, vec![3, 1]);
        // Shared space untouched by a Personal-space sweep.
        assert_eq!(store.asset_count(Space::Shared).unwrap(), 1);
    }

    /// Seeds `n` Personal rows with ids 1..=n plus one Shared row with id 1,
    /// so a sweep that ignores the space filter would be caught.
    fn seed_large_space(store: &Store, n: i64) {
        let rows: Vec<Asset> = (1..=n)
            .map(|id| asset(Space::Personal, id, Some(id), Some(1)))
            .chain(std::iter::once(asset(Space::Shared, 1, Some(1), Some(1))))
            .collect();
        store.upsert_assets(&rows).unwrap();
    }

    fn sorted_personal_ids(store: &Store) -> Vec<i64> {
        let mut ids: Vec<i64> = store
            .fetch_assets(Space::Personal, 0, u32::MAX)
            .unwrap()
            .iter()
            .map(|a| a.id)
            .collect();
        ids.sort_unstable();
        ids
    }

    /// A 40,000 item library must reconcile: the keep set is larger than
    /// SQLite's 32,766 bound variable limit, so binding one variable per id
    /// fails. Exactly the two ids absent from the keep set must go, and an id
    /// in the keep set that has no local row changes nothing.
    #[test]
    fn delete_assets_not_in_handles_a_keep_set_above_the_variable_limit() {
        let store = Store::open_in_memory().unwrap();
        seed_large_space(&store, 40_000);
        let keep: Vec<i64> = (1..=40_001)
            .filter(|id| *id != 20_000 && *id != 40_000)
            .collect();

        let deleted = store.delete_assets_not_in(Space::Personal, &keep).unwrap();

        assert_eq!(deleted, 2);
        let expected: Vec<i64> = (1..=39_999).filter(|id| *id != 20_000).collect();
        assert_eq!(sorted_personal_ids(&store), expected);
        assert_eq!(store.asset_count(Space::Shared).unwrap(), 1);
    }

    /// Permanent delete of more than 32,766 selected items must succeed and
    /// remove exactly the named rows, leaving the rest and other spaces alone.
    #[test]
    fn delete_assets_handles_a_delete_set_above_the_variable_limit() {
        let store = Store::open_in_memory().unwrap();
        seed_large_space(&store, 40_000);
        let doomed: Vec<i64> = (1..=35_000).collect();

        let deleted = store.delete_assets(Space::Personal, &doomed).unwrap();

        assert_eq!(deleted, 35_000);
        let expected: Vec<i64> = (35_001..=40_000).collect();
        assert_eq!(sorted_personal_ids(&store), expected);
        assert_eq!(store.asset_count(Space::Shared).unwrap(), 1);
    }

    #[test]
    fn delete_assets_not_in_with_an_empty_keep_list_removes_nothing() {
        let store = Store::open_in_memory().unwrap();
        store
            .upsert_asset(&asset(Space::Personal, 1, Some(100), Some(1)))
            .unwrap();
        store
            .upsert_asset(&asset(Space::Shared, 2, Some(200), Some(1)))
            .unwrap();

        let deleted = store.delete_assets_not_in(Space::Personal, &[]).unwrap();
        assert_eq!(deleted, 0);
        assert_eq!(store.asset_count(Space::Personal).unwrap(), 1);
        assert_eq!(store.asset_count(Space::Shared).unwrap(), 1);
    }

    // --- Quick Filter: filter_assets / filter_count ---------------------

    /// Builds an asset with an explicit media kind and rating on top of the
    /// base `asset` helper, so the filter tests can seed a mix of photos and
    /// videos at various star ratings without restating every field.
    fn filtered_asset(
        space: Space,
        id: i64,
        taken: Option<i64>,
        kind: MediaKind,
        rating: i32,
    ) -> Asset {
        Asset {
            media_kind: kind,
            rating,
            ..asset(space, id, taken, Some(1))
        }
    }

    /// The load-bearing invariant: an all-`None` filter must be identical to
    /// `fetch_assets`/`asset_count`, both in the rows it returns (order and
    /// windowing) and in the count, including the NULL-`taken_at`-last tiebreak
    /// ordering. If this ever drifts, switching a cleared filter back to the
    /// library would silently change what the user sees.
    #[test]
    fn filter_with_no_facets_equals_fetch_assets() {
        let store = Store::open_in_memory().unwrap();
        // A mix: two videos, several photos, tied taken_at, and an undated row.
        store
            .upsert_asset(&filtered_asset(
                Space::Personal,
                1,
                Some(100),
                MediaKind::Photo,
                0,
            ))
            .unwrap();
        store
            .upsert_asset(&filtered_asset(
                Space::Personal,
                2,
                Some(300),
                MediaKind::Video,
                5,
            ))
            .unwrap();
        store
            .upsert_asset(&filtered_asset(
                Space::Personal,
                3,
                Some(300),
                MediaKind::Photo,
                3,
            ))
            .unwrap();
        store
            .upsert_asset(&filtered_asset(
                Space::Personal,
                4,
                Some(200),
                MediaKind::Video,
                2,
            ))
            .unwrap();
        store
            .upsert_asset(&filtered_asset(
                Space::Personal,
                5,
                None,
                MediaKind::Photo,
                4,
            ))
            .unwrap();
        store
            .upsert_asset(&filtered_asset(
                Space::Shared,
                9,
                Some(999),
                MediaKind::Photo,
                5,
            ))
            .unwrap();

        // Full window.
        let filtered = store
            .filter_assets(Space::Personal, None, None, None, None, 0, 100)
            .unwrap();
        let plain = store.fetch_assets(Space::Personal, 0, 100).unwrap();
        let filtered_ids: Vec<i64> = filtered.iter().map(|a| a.id).collect();
        let plain_ids: Vec<i64> = plain.iter().map(|a| a.id).collect();
        assert_eq!(
            filtered_ids, plain_ids,
            "all-None filter must match fetch_assets row-for-row and in order"
        );

        // A mid-stream window must page identically too.
        let fw: Vec<i64> = store
            .filter_assets(Space::Personal, None, None, None, None, 1, 2)
            .unwrap()
            .iter()
            .map(|a| a.id)
            .collect();
        let pw: Vec<i64> = store
            .fetch_assets(Space::Personal, 1, 2)
            .unwrap()
            .iter()
            .map(|a| a.id)
            .collect();
        assert_eq!(
            fw, pw,
            "all-None filter must window identically to fetch_assets"
        );

        assert_eq!(
            store
                .filter_count(Space::Personal, None, None, None, None)
                .unwrap(),
            store.asset_count(Space::Personal).unwrap(),
            "all-None filter_count must equal asset_count"
        );
    }

    /// The media-kind facet returns only rows of that kind and nothing else.
    #[test]
    fn filter_by_media_kind_alone() {
        let store = Store::open_in_memory().unwrap();
        store
            .upsert_asset(&filtered_asset(
                Space::Personal,
                1,
                Some(100),
                MediaKind::Photo,
                0,
            ))
            .unwrap();
        store
            .upsert_asset(&filtered_asset(
                Space::Personal,
                2,
                Some(200),
                MediaKind::Video,
                0,
            ))
            .unwrap();
        store
            .upsert_asset(&filtered_asset(
                Space::Personal,
                3,
                Some(300),
                MediaKind::Photo,
                0,
            ))
            .unwrap();
        store
            .upsert_asset(&filtered_asset(
                Space::Personal,
                4,
                Some(400),
                MediaKind::Video,
                0,
            ))
            .unwrap();

        let videos: Vec<i64> = store
            .filter_assets(
                Space::Personal,
                Some(MediaKind::Video),
                None,
                None,
                None,
                0,
                100,
            )
            .unwrap()
            .iter()
            .map(|a| a.id)
            .collect();
        assert_eq!(videos, vec![4, 2], "only videos, newest first");
        assert_eq!(
            store
                .filter_count(Space::Personal, Some(MediaKind::Video), None, None, None)
                .unwrap(),
            2
        );

        let photos: Vec<i64> = store
            .filter_assets(
                Space::Personal,
                Some(MediaKind::Photo),
                None,
                None,
                None,
                0,
                100,
            )
            .unwrap()
            .iter()
            .map(|a| a.id)
            .collect();
        assert_eq!(photos, vec![3, 1]);
        assert_eq!(
            store
                .filter_count(Space::Personal, Some(MediaKind::Photo), None, None, None)
                .unwrap(),
            2
        );
    }

    /// The minimum-rating facet is inclusive (`rating >= min`) and drops
    /// everything below the floor, including unrated (rating 0) rows.
    #[test]
    fn filter_by_min_rating_alone() {
        let store = Store::open_in_memory().unwrap();
        for r in 0..=5 {
            // id encodes the rating; taken_at ascending with the rating so the
            // newest-first order is predictable.
            store
                .upsert_asset(&filtered_asset(
                    Space::Personal,
                    r as i64 + 1,
                    Some((r as i64 + 1) * 10),
                    MediaKind::Photo,
                    r,
                ))
                .unwrap();
        }
        let at_least_three: Vec<i32> = store
            .filter_assets(Space::Personal, None, None, None, Some(3), 0, 100)
            .unwrap()
            .iter()
            .map(|a| a.rating)
            .collect();
        assert_eq!(at_least_three, vec![5, 4, 3], "rating >= 3, newest first");
        assert_eq!(
            store
                .filter_count(Space::Personal, None, None, None, Some(3))
                .unwrap(),
            3
        );

        // A floor of 1 excludes only the unrated row.
        assert_eq!(
            store
                .filter_count(Space::Personal, None, None, None, Some(1))
                .unwrap(),
            5
        );
        // A floor of 0 keeps everything (matches all-None on the rating axis).
        assert_eq!(
            store
                .filter_count(Space::Personal, None, None, None, Some(0))
                .unwrap(),
            6
        );
    }

    /// The date facet applies an inclusive floor/ceiling on `taken_at`, and a
    /// bound in either direction excludes NULL-`taken_at` rows entirely.
    #[test]
    fn filter_by_date_range_alone_and_excludes_undated() {
        let store = Store::open_in_memory().unwrap();
        store
            .upsert_asset(&filtered_asset(
                Space::Personal,
                1,
                Some(100),
                MediaKind::Photo,
                0,
            ))
            .unwrap();
        store
            .upsert_asset(&filtered_asset(
                Space::Personal,
                2,
                Some(200),
                MediaKind::Photo,
                0,
            ))
            .unwrap();
        store
            .upsert_asset(&filtered_asset(
                Space::Personal,
                3,
                Some(300),
                MediaKind::Photo,
                0,
            ))
            .unwrap();
        store
            .upsert_asset(&filtered_asset(
                Space::Personal,
                4,
                None,
                MediaKind::Photo,
                0,
            ))
            .unwrap();

        // Inclusive both ends: [200, 300] keeps ids 2 and 3.
        let ranged: Vec<i64> = store
            .filter_assets(Space::Personal, None, Some(200), Some(300), None, 0, 100)
            .unwrap()
            .iter()
            .map(|a| a.id)
            .collect();
        assert_eq!(ranged, vec![3, 2]);
        assert_eq!(
            store
                .filter_count(Space::Personal, None, Some(200), Some(300), None)
                .unwrap(),
            2
        );

        // Floor only.
        assert_eq!(
            store
                .filter_count(Space::Personal, None, Some(200), None, None)
                .unwrap(),
            2
        );
        // Ceiling only.
        assert_eq!(
            store
                .filter_count(Space::Personal, None, None, Some(200), None)
                .unwrap(),
            2
        );

        // Any date bound drops the undated row (id 4): a floor of 0 would keep
        // every dated row but still exclude the NULL one.
        let with_floor = store
            .filter_count(Space::Personal, None, Some(0), None, None)
            .unwrap();
        assert_eq!(
            with_floor, 3,
            "undated row is excluded once a date bound is set"
        );
        // Whereas no date bound at all keeps the undated row.
        assert_eq!(
            store
                .filter_count(Space::Personal, None, None, None, None)
                .unwrap(),
            4
        );
    }

    /// All three facets combine as an AND: only rows satisfying media kind,
    /// date range, and rating floor simultaneously survive.
    #[test]
    fn filter_combined_facets_and_together() {
        let store = Store::open_in_memory().unwrap();
        // Target row: a highly-rated video inside the date window.
        store
            .upsert_asset(&filtered_asset(
                Space::Personal,
                1,
                Some(250),
                MediaKind::Video,
                5,
            ))
            .unwrap();
        // Right kind + rating, wrong (too-early) date.
        store
            .upsert_asset(&filtered_asset(
                Space::Personal,
                2,
                Some(100),
                MediaKind::Video,
                5,
            ))
            .unwrap();
        // Right date + rating, wrong kind (photo).
        store
            .upsert_asset(&filtered_asset(
                Space::Personal,
                3,
                Some(250),
                MediaKind::Photo,
                5,
            ))
            .unwrap();
        // Right kind + date, rating below the floor.
        store
            .upsert_asset(&filtered_asset(
                Space::Personal,
                4,
                Some(250),
                MediaKind::Video,
                2,
            ))
            .unwrap();
        // Another qualifying video later in the window.
        store
            .upsert_asset(&filtered_asset(
                Space::Personal,
                5,
                Some(280),
                MediaKind::Video,
                4,
            ))
            .unwrap();

        let got: Vec<i64> = store
            .filter_assets(
                Space::Personal,
                Some(MediaKind::Video),
                Some(200),
                Some(300),
                Some(4),
                0,
                100,
            )
            .unwrap()
            .iter()
            .map(|a| a.id)
            .collect();
        assert_eq!(
            got,
            vec![5, 1],
            "only videos rated >=4 taken in [200,300], newest first"
        );
        assert_eq!(
            store
                .filter_count(
                    Space::Personal,
                    Some(MediaKind::Video),
                    Some(200),
                    Some(300),
                    Some(4)
                )
                .unwrap(),
            2
        );
    }

    /// A filtered read pages by offset/limit with the same stable ordering as
    /// `fetch_assets`, so a windowed scroll over a filtered set neither skips
    /// nor duplicates a row, even with tied `taken_at`.
    #[test]
    fn filter_windowing_is_stable_with_ties() {
        let store = Store::open_in_memory().unwrap();
        // Six qualifying videos, three sharing taken_at=100 and three sharing 200.
        for id in 1..=3 {
            store
                .upsert_asset(&filtered_asset(
                    Space::Personal,
                    id,
                    Some(100),
                    MediaKind::Video,
                    5,
                ))
                .unwrap();
        }
        for id in 4..=6 {
            store
                .upsert_asset(&filtered_asset(
                    Space::Personal,
                    id,
                    Some(200),
                    MediaKind::Video,
                    5,
                ))
                .unwrap();
        }
        // A non-qualifying photo interleaved, to prove the filter holds across pages.
        store
            .upsert_asset(&filtered_asset(
                Space::Personal,
                7,
                Some(150),
                MediaKind::Photo,
                5,
            ))
            .unwrap();

        let mut seen: Vec<i64> = Vec::new();
        let mut offset = 0u32;
        loop {
            let page = store
                .filter_assets(
                    Space::Personal,
                    Some(MediaKind::Video),
                    None,
                    None,
                    None,
                    offset,
                    2,
                )
                .unwrap();
            if page.is_empty() {
                break;
            }
            seen.extend(page.iter().map(|a| a.id));
            offset += 2;
        }
        assert_eq!(
            seen,
            vec![6, 5, 4, 3, 2, 1],
            "filtered paging is stable and video-only"
        );
        let unique: std::collections::HashSet<i64> = seen.iter().copied().collect();
        assert_eq!(
            unique.len(),
            seen.len(),
            "no duplicates across filtered pages"
        );
    }

    /// The filter is space-scoped: a Personal filter never returns a Shared
    /// row, even one that would match every facet.
    #[test]
    fn filter_is_space_scoped() {
        let store = Store::open_in_memory().unwrap();
        store
            .upsert_asset(&filtered_asset(
                Space::Personal,
                1,
                Some(100),
                MediaKind::Video,
                5,
            ))
            .unwrap();
        store
            .upsert_asset(&filtered_asset(
                Space::Shared,
                1,
                Some(200),
                MediaKind::Video,
                5,
            ))
            .unwrap();

        let personal: Vec<i64> = store
            .filter_assets(
                Space::Personal,
                Some(MediaKind::Video),
                None,
                None,
                None,
                0,
                100,
            )
            .unwrap()
            .iter()
            .map(|a| a.id)
            .collect();
        assert_eq!(personal, vec![1]);
        assert_eq!(
            store
                .filter_count(Space::Personal, Some(MediaKind::Video), None, None, None)
                .unwrap(),
            1
        );
        assert_eq!(
            store
                .filter_count(Space::Shared, Some(MediaKind::Video), None, None, None)
                .unwrap(),
            1
        );
    }

    /// Trashed rows are excluded from every filtered read, exactly like
    /// `fetch_assets`/`asset_count`, so a Quick Filter never surfaces an item
    /// sitting in Recently Deleted.
    #[test]
    fn filter_excludes_trashed_rows() {
        let store = Store::open_in_memory().unwrap();
        store
            .upsert_asset(&filtered_asset(
                Space::Personal,
                1,
                Some(100),
                MediaKind::Video,
                5,
            ))
            .unwrap();
        store
            .upsert_asset(&filtered_asset(
                Space::Personal,
                2,
                Some(200),
                MediaKind::Video,
                5,
            ))
            .unwrap();
        flag_trashed(&store, 2, 5000);

        let got: Vec<i64> = store
            .filter_assets(
                Space::Personal,
                Some(MediaKind::Video),
                None,
                None,
                None,
                0,
                100,
            )
            .unwrap()
            .iter()
            .map(|a| a.id)
            .collect();
        assert_eq!(
            got,
            vec![1],
            "the trashed video must not appear in a filtered read"
        );
        assert_eq!(
            store
                .filter_count(Space::Personal, Some(MediaKind::Video), None, None, None)
                .unwrap(),
            1
        );
    }

    // --- Phase 2a: trash flag and trash queries -------------------------

    /// A freshly upserted asset is not trashed: it appears in the library
    /// grid (`fetch_assets`) and counts toward `asset_count`, and the trash is
    /// empty.
    #[test]
    fn new_asset_defaults_to_not_trashed() {
        let store = Store::open_in_memory().unwrap();
        store
            .upsert_asset(&asset(Space::Personal, 1, Some(100), Some(1)))
            .unwrap();
        assert_eq!(store.asset_count(Space::Personal).unwrap(), 1);
        assert_eq!(store.fetch_assets(Space::Personal, 0, 10).unwrap().len(), 1);
        assert_eq!(trashed_count(&store), 0);
    }

    /// CRITICAL invariant: a re-crawl (upsert on a conflicting (space,
    /// server_id)) must PRESERVE an asset's trash flag and trashed_at, never
    /// silently un-trash it back to the library.
    #[test]
    fn upsert_preserves_trash_flag_on_conflict() {
        let store = Store::open_in_memory().unwrap();
        store
            .upsert_asset(&asset(Space::Personal, 1, Some(100), Some(1)))
            .unwrap();
        flag_trashed(&store, 1, 9999);

        // A re-crawl reports the same item again with a new cache_key/version.
        let mut recrawled = asset(Space::Personal, 1, Some(100), Some(2));
        recrawled.cache_key = "ck1-new".into();
        store.upsert_asset(&recrawled).unwrap();

        // Still trashed: absent from the grid, present in the trash, with its
        // trashed_at intact.
        assert_eq!(store.asset_count(Space::Personal).unwrap(), 0);
        assert_eq!(trashed_count(&store), 1);
        let cache_key: String = store
            .conn
            .query_row(
                "SELECT cache_key FROM assets WHERE server_id = 1",
                [],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(
            cache_key, "ck1-new",
            "the re-crawl still updated other fields"
        );
        let trashed_at: Option<i64> = store
            .conn
            .query_row(
                "SELECT trashed_at FROM assets WHERE server_id = 1",
                [],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(
            trashed_at,
            Some(9999),
            "trashed_at must survive a re-crawl upsert"
        );
    }

    /// The batch upsert must preserve the trash flag too (the crawl/sync
    /// engine uses `upsert_assets`, not the single-row path).
    #[test]
    fn batch_upsert_preserves_trash_flag_on_conflict() {
        let store = Store::open_in_memory().unwrap();
        store
            .upsert_asset(&asset(Space::Personal, 1, Some(100), Some(1)))
            .unwrap();
        flag_trashed(&store, 1, 8888);

        let mut recrawled = asset(Space::Personal, 1, Some(100), Some(2));
        recrawled.cache_key = "ck1-batch".into();
        store.upsert_assets(&[recrawled]).unwrap();

        assert_eq!(trashed_count(&store), 1);
        assert_eq!(store.asset_count(Space::Personal).unwrap(), 0);
    }

    #[test]
    fn delete_assets_removes_only_the_named_rows_in_space() {
        let store = Store::open_in_memory().unwrap();
        store
            .upsert_asset(&asset(Space::Personal, 1, Some(100), Some(1)))
            .unwrap();
        store
            .upsert_asset(&asset(Space::Personal, 2, Some(200), Some(1)))
            .unwrap();
        store
            .upsert_asset(&asset(Space::Shared, 1, Some(100), Some(1)))
            .unwrap();

        let removed = store.delete_assets(Space::Personal, &[1]).unwrap();
        assert_eq!(removed, 1);
        let remaining: Vec<i64> = store
            .fetch_assets(Space::Personal, 0, 10)
            .unwrap()
            .iter()
            .map(|a| a.id)
            .collect();
        assert_eq!(remaining, vec![2]);
        assert_eq!(
            store.asset_count(Space::Shared).unwrap(),
            1,
            "Shared row with same server_id untouched"
        );
    }

    #[test]
    fn delete_assets_empty_ids_is_a_no_op() {
        let store = Store::open_in_memory().unwrap();
        store
            .upsert_asset(&asset(Space::Personal, 1, Some(100), Some(1)))
            .unwrap();
        assert_eq!(store.delete_assets(Space::Personal, &[]).unwrap(), 0);
        assert_eq!(store.asset_count(Space::Personal).unwrap(), 1);
    }

    // --- date_histogram --------------------------------------------------

    /// Buckets one asset per distinct calendar day, newest day first, and the
    /// counts sum to `asset_count`. Days are spaced far enough apart (one per
    /// week) that each lands in its own UTC-day bucket regardless of the exact
    /// time-of-day the epoch base falls on.
    #[test]
    fn date_histogram_buckets_by_day_newest_first() {
        let store = Store::open_in_memory().unwrap();
        let base = 1_479_513_600; // 2016-11-19 00:00:00 UTC
        let day = 86_400;
        // Three days, with 1, 2, and 3 assets respectively (ascending age).
        store
            .upsert_asset(&asset(
                Space::Personal,
                1,
                Some(base + 2 * 7 * day + 10),
                Some(1),
            ))
            .unwrap();
        store
            .upsert_asset(&asset(
                Space::Personal,
                2,
                Some(base + 7 * day + 20),
                Some(1),
            ))
            .unwrap();
        store
            .upsert_asset(&asset(
                Space::Personal,
                3,
                Some(base + 7 * day + 30),
                Some(1),
            ))
            .unwrap();
        store
            .upsert_asset(&asset(Space::Personal, 4, Some(base + 40), Some(1)))
            .unwrap();
        store
            .upsert_asset(&asset(Space::Personal, 5, Some(base + 50), Some(1)))
            .unwrap();
        store
            .upsert_asset(&asset(Space::Personal, 6, Some(base + 60), Some(1)))
            .unwrap();

        let hist = store.date_histogram(Space::Personal).unwrap();
        assert_eq!(hist.len(), 3, "three distinct days");
        // Newest day first.
        assert_eq!(hist[0].count, 1);
        assert_eq!(hist[1].count, 2);
        assert_eq!(hist[2].count, 3);
        assert!(hist[0].day_start > hist[1].day_start);
        assert!(hist[1].day_start > hist[2].day_start);
        // Every day_start is a UTC-midnight multiple of 86400.
        for b in &hist {
            assert_eq!(b.day_start % day, 0, "day_start must be a UTC-day boundary");
        }
        // Counts sum to asset_count.
        let sum: u32 = hist.iter().map(|b| b.count).sum();
        assert_eq!(u64::from(sum), store.asset_count(Space::Personal).unwrap());
    }

    /// The histogram is space-scoped and excludes trashed rows, exactly like
    /// `fetch_assets`/`asset_count`.
    #[test]
    fn date_histogram_is_space_scoped_and_excludes_trash() {
        let store = Store::open_in_memory().unwrap();
        let base = 1_479_513_600;
        store
            .upsert_asset(&asset(Space::Personal, 1, Some(base + 10), Some(1)))
            .unwrap();
        store
            .upsert_asset(&asset(Space::Personal, 2, Some(base + 20), Some(1)))
            .unwrap();
        store
            .upsert_asset(&asset(Space::Shared, 9, Some(base + 30), Some(1)))
            .unwrap();
        flag_trashed(&store, 2, 5000);

        let hist = store.date_histogram(Space::Personal).unwrap();
        let sum: u32 = hist.iter().map(|b| b.count).sum();
        assert_eq!(sum, 1, "trashed row excluded, Shared row not counted");
        assert_eq!(u64::from(sum), store.asset_count(Space::Personal).unwrap());
    }

    /// NULL-`taken_at` rows collapse into one trailing bucket with
    /// `day_start = UNKNOWN_DATE_DAY_START` (`i64::MIN`), appearing after
    /// every dated bucket, mirroring
    /// `fetch_assets` ordering those rows last.
    #[test]
    fn date_histogram_puts_null_taken_at_in_trailing_zero_bucket() {
        let store = Store::open_in_memory().unwrap();
        let base = 1_479_513_600;
        store
            .upsert_asset(&asset(Space::Personal, 1, Some(base + 10), Some(1)))
            .unwrap();
        store
            .upsert_asset(&asset(Space::Personal, 2, None, Some(1)))
            .unwrap();
        store
            .upsert_asset(&asset(Space::Personal, 3, None, Some(1)))
            .unwrap();

        let hist = store.date_histogram(Space::Personal).unwrap();
        assert_eq!(hist.len(), 2);
        assert_eq!(hist[0].count, 1, "the one dated row");
        assert!(hist[0].day_start > 0);
        assert_eq!(
            hist.last().unwrap().day_start,
            UNKNOWN_DATE_DAY_START,
            "Unknown Date bucket is last"
        );
        assert_eq!(hist.last().unwrap().count, 2);
    }

    /// Pre-1970 and epoch-adjacent timestamps bucket by floor division, so
    /// -86400..=-1 is the day before the epoch rather than sharing bucket 0
    /// with 1970-01-01, and the Unknown Date bucket never shares a key with
    /// any real day, including day 0.
    #[test]
    fn date_histogram_floors_negative_days_and_keeps_unknown_distinct_from_day_zero() {
        let store = Store::open_in_memory().unwrap();
        for (id, taken) in [
            (1, Some(-1)),
            (2, Some(-86_400)),
            (3, Some(0)),
            (4, Some(100)),
            (5, Some(86_399)),
            (6, Some(-86_401)),
            (7, None),
        ] {
            store
                .upsert_asset(&asset(Space::Personal, id, taken, Some(1)))
                .unwrap();
        }

        let hist = store.date_histogram(Space::Personal).unwrap();

        assert_eq!(
            hist,
            vec![
                DayCount {
                    day_start: 0,
                    count: 3
                },
                DayCount {
                    day_start: -86_400,
                    count: 2
                },
                DayCount {
                    day_start: -172_800,
                    count: 1
                },
                DayCount {
                    day_start: UNKNOWN_DATE_DAY_START,
                    count: 1
                },
            ]
        );
        let total: u32 = hist.iter().map(|b| b.count).sum();
        assert_eq!(
            u64::from(total),
            store.asset_count(Space::Personal).unwrap()
        );
    }

    /// A `taken_at` whose day start would fall below `i64::MIN` cannot be
    /// floored without overflow. Such rows are the oldest dated rows, so
    /// `fetch_assets` orders them directly before the NULL rows, and they join
    /// the trailing Unknown Date bucket. The histogram must not fail.
    #[test]
    fn date_histogram_puts_unfloorable_timestamps_in_the_unknown_bucket() {
        let store = Store::open_in_memory().unwrap();
        for (id, taken) in [
            (1, Some(1_479_513_610)),
            (2, Some(i64::MIN + 1)),
            (3, Some(i64::MIN)),
            (4, Some(LOWEST_FLOORABLE_TAKEN_AT)),
            (5, Some(LOWEST_FLOORABLE_TAKEN_AT - 1)),
            (6, None),
            (7, Some(i64::MAX)),
        ] {
            store
                .upsert_asset(&asset(Space::Personal, id, taken, Some(1)))
                .unwrap();
        }

        let hist = store.date_histogram(Space::Personal).unwrap();

        let last = hist.last().unwrap();
        assert_eq!(last.day_start, UNKNOWN_DATE_DAY_START);
        assert_eq!(last.count, 4, "ids 2, 3, 5 and the NULL row");
        assert!(hist
            .iter()
            .any(|b| b.day_start == LOWEST_FLOORABLE_TAKEN_AT && b.count == 1));
        let total: u32 = hist.iter().map(|b| b.count).sum();
        assert_eq!(
            u64::from(total),
            store.asset_count(Space::Personal).unwrap()
        );
    }

    /// An empty (or all-dated) space produces no Unknown Date bucket, and an
    /// empty space produces an empty histogram.
    #[test]
    fn date_histogram_omits_unknown_bucket_when_no_null_rows_and_is_empty_when_no_rows() {
        let store = Store::open_in_memory().unwrap();
        assert!(store.date_histogram(Space::Personal).unwrap().is_empty());
        store
            .upsert_asset(&asset(Space::Personal, 1, Some(1_479_513_610), Some(1)))
            .unwrap();
        let hist = store.date_histogram(Space::Personal).unwrap();
        assert_eq!(hist.len(), 1);
        assert!(
            hist.iter().all(|b| b.day_start != UNKNOWN_DATE_DAY_START),
            "no Unknown Date bucket when every row is dated"
        );
    }

    /// THE load-bearing invariant for the grid's (section, row) -> absolute
    /// index mapping: walking the histogram's prefix sums and reading each
    /// absolute index back through `fetch_assets` must return rows in the same
    /// day the bucket claims, with the bucket boundaries lining up exactly.
    /// This pages `fetch_assets` one row at a time and checks that the r-th row
    /// of bucket s lands at absolute index (prefix of s) + r and belongs to
    /// that bucket's day (dated buckets) or has a NULL taken_at (Unknown
    /// bucket). Uses ties within a day and multiple days to exercise the
    /// server_id tiebreak alongside the day boundaries.
    #[test]
    fn date_histogram_boundaries_line_up_with_fetch_assets() {
        let store = Store::open_in_memory().unwrap();
        let base = 1_479_513_600; // a UTC midnight
        let day = 86_400;
        // Day A (newest): 3 assets, two sharing a taken_at to force the tiebreak.
        store
            .upsert_asset(&asset(
                Space::Personal,
                10,
                Some(base + 2 * day + 500),
                Some(1),
            ))
            .unwrap();
        store
            .upsert_asset(&asset(
                Space::Personal,
                11,
                Some(base + 2 * day + 500),
                Some(1),
            ))
            .unwrap();
        store
            .upsert_asset(&asset(
                Space::Personal,
                12,
                Some(base + 2 * day + 100),
                Some(1),
            ))
            .unwrap();
        // Day B: 2 assets.
        store
            .upsert_asset(&asset(Space::Personal, 20, Some(base + day + 700), Some(1)))
            .unwrap();
        store
            .upsert_asset(&asset(Space::Personal, 21, Some(base + day + 10), Some(1)))
            .unwrap();
        // Day C (oldest dated): 1 asset.
        store
            .upsert_asset(&asset(Space::Personal, 30, Some(base + 42), Some(1)))
            .unwrap();
        // Two undated rows -> the trailing Unknown bucket.
        store
            .upsert_asset(&asset(Space::Personal, 40, None, Some(1)))
            .unwrap();
        store
            .upsert_asset(&asset(Space::Personal, 41, None, Some(1)))
            .unwrap();

        let hist = store.date_histogram(Space::Personal).unwrap();
        let total = store.asset_count(Space::Personal).unwrap();
        let sum: u32 = hist.iter().map(|b| b.count).sum();
        assert_eq!(u64::from(sum), total, "counts sum to asset_count");

        // Read the whole space back in one shot to index by absolute position.
        let all = store
            .fetch_assets(Space::Personal, 0, total as u32)
            .unwrap();
        assert_eq!(all.len() as u64, total);

        let mut prefix = 0u32;
        for bucket in &hist {
            for r in 0..bucket.count {
                let absolute = (prefix + r) as usize;
                let a = &all[absolute];
                if bucket.day_start == UNKNOWN_DATE_DAY_START {
                    assert!(
                        a.taken_at.is_none(),
                        "Unknown bucket row must have NULL taken_at"
                    );
                } else {
                    let row_day = a.taken_at.unwrap().div_euclid(day) * day;
                    assert_eq!(
                        row_day, bucket.day_start,
                        "row at absolute {absolute} must fall in the bucket's day"
                    );
                }
            }
            prefix += bucket.count;
        }
        assert_eq!(prefix, sum, "prefix walk covered exactly every row");
    }

    #[test]
    fn round_trip_preserves_all_fields() {
        let store = Store::open_in_memory().unwrap();
        let original = Asset {
            id: 77,
            unit_id: 55805,
            cache_key: "ck-round-trip".to_string(),
            filename: "IMG_0077.HEIC".to_string(),
            media_kind: MediaKind::Video,
            taken_at: Some(1_700_000_123),
            added_at: Some(1_700_000_500),
            width: Some(1920),
            height: Some(1080),
            file_size: Some(12_345_678),
            space: Space::Shared,
            server_version: Some(4),
            rating: 5,
            description: "clip from the trip".to_string(),
            camera: "Apple iPhone 12".to_string(),
            aperture: "f/1.8".to_string(),
            exposure_time: "1/60".to_string(),
            focal_length: "26 mm".to_string(),
            iso: "200".to_string(),
            lens: "iPhone 12 back camera".to_string(),
            duration: "30000".to_string(),
            framerate: "29.97".to_string(),
            video_codec: "hevc".to_string(),
            container_type: "mov".to_string(),
            latitude: Some(59.908775),
            longitude: Some(10.7447916666667),
        };
        store.upsert_asset(&original).unwrap();
        let page = store.fetch_assets(Space::Shared, 0, 10).unwrap();
        assert_eq!(page.len(), 1);
        let round_tripped = &page[0];
        assert_eq!(round_tripped.id, original.id);
        assert_eq!(round_tripped.unit_id, original.unit_id);
        assert_eq!(round_tripped.cache_key, original.cache_key);
        assert_eq!(round_tripped.filename, original.filename);
        assert_eq!(round_tripped.media_kind, original.media_kind);
        assert_eq!(round_tripped.taken_at, original.taken_at);
        assert_eq!(round_tripped.added_at, original.added_at);
        assert_eq!(round_tripped.width, original.width);
        assert_eq!(round_tripped.height, original.height);
        assert_eq!(round_tripped.file_size, original.file_size);
        assert_eq!(round_tripped.space, original.space);
        assert_eq!(round_tripped.server_version, original.server_version);
        // Media-enrichment fields (schema v3) round-trip too.
        assert_eq!(round_tripped.rating, original.rating);
        assert_eq!(round_tripped.description, original.description);
        assert_eq!(round_tripped.camera, original.camera);
        assert_eq!(round_tripped.aperture, original.aperture);
        assert_eq!(round_tripped.exposure_time, original.exposure_time);
        assert_eq!(round_tripped.focal_length, original.focal_length);
        assert_eq!(round_tripped.iso, original.iso);
        assert_eq!(round_tripped.lens, original.lens);
        assert_eq!(round_tripped.duration, original.duration);
        assert_eq!(round_tripped.framerate, original.framerate);
        assert_eq!(round_tripped.video_codec, original.video_codec);
        assert_eq!(round_tripped.container_type, original.container_type);
        // GPS columns (schema v4) round-trip too.
        assert_eq!(round_tripped.latitude, original.latitude);
        assert_eq!(round_tripped.longitude, original.longitude);
    }

    /// `located_assets` returns only the rows with BOTH latitude and longitude
    /// set, newest-first, and never the unlocated ones. It also round-trips the
    /// exact coordinates so the Map view plots real positions.
    #[test]
    fn located_assets_returns_only_located_rows_newest_first() {
        let store = Store::open_in_memory().unwrap();

        // Two located photos (different taken_at so order is unambiguous) and
        // one unlocated photo, all in Personal.
        let mut oslo = asset(Space::Personal, 1, Some(100), Some(1));
        oslo.latitude = Some(59.908775);
        oslo.longitude = Some(10.7447916666667);
        let mut paris = asset(Space::Personal, 2, Some(300), Some(1));
        paris.latitude = Some(48.8566);
        paris.longitude = Some(2.3522);
        let unlocated = asset(Space::Personal, 3, Some(200), Some(1)); // lat/lon None
        store.upsert_asset(&oslo).unwrap();
        store.upsert_asset(&paris).unwrap();
        store.upsert_asset(&unlocated).unwrap();

        let located = store.located_assets(Space::Personal).unwrap();
        let ids: Vec<i64> = located.iter().map(|a| a.id).collect();
        assert_eq!(ids, vec![2, 1], "only located rows, newest taken_at first");
        // Coordinates survive the round-trip exactly.
        assert_eq!(located[0].latitude, Some(48.8566));
        assert_eq!(located[0].longitude, Some(2.3522));
        assert_eq!(located[1].latitude, Some(59.908775));
        assert_eq!(located[1].longitude, Some(10.7447916666667));
    }

    /// A row with only ONE of latitude/longitude set is not "located": the Map
    /// view cannot plot half a coordinate, so `located_assets` requires both.
    #[test]
    fn located_assets_requires_both_coordinates() {
        let store = Store::open_in_memory().unwrap();
        let mut lat_only = asset(Space::Personal, 1, Some(100), Some(1));
        lat_only.latitude = Some(59.9);
        lat_only.longitude = None;
        let mut lon_only = asset(Space::Personal, 2, Some(200), Some(1));
        lon_only.latitude = None;
        lon_only.longitude = Some(10.7);
        store.upsert_asset(&lat_only).unwrap();
        store.upsert_asset(&lon_only).unwrap();

        assert!(
            store.located_assets(Space::Personal).unwrap().is_empty(),
            "a half-coordinate row is not located"
        );
    }

    /// An asset that carries no enrichment metadata (the common case, e.g. a
    /// re-crawl before values are populated, or a photo with empty EXIF) must
    /// round-trip through upsert+fetch with the neutral defaults intact, not
    /// error and not turn "" into NULL.
    #[test]
    fn metadata_defaults_round_trip_when_absent() {
        let store = Store::open_in_memory().unwrap();
        // The `asset` helper spreads `..Default::default()`, so it carries the
        // neutral metadata defaults already.
        store
            .upsert_asset(&asset(Space::Personal, 1, Some(100), Some(1)))
            .unwrap();
        let page = store.fetch_assets(Space::Personal, 0, 10).unwrap();
        assert_eq!(page.len(), 1);
        let a = &page[0];
        assert_eq!(a.rating, 0);
        assert_eq!(a.description, "");
        assert_eq!(a.camera, "");
        assert_eq!(a.iso, "");
        assert_eq!(a.duration, "");
        assert_eq!(a.framerate, "");
        assert_eq!(a.video_codec, "");
        assert_eq!(a.container_type, "");
    }

    /// A re-crawl updates the enrichment metadata in place (the fields ARE in
    /// the ON CONFLICT SET) while STILL preserving the trash flag (which is
    /// NOT). This pins both halves of the upsert contract at once: metadata
    /// refreshes, trash state is sacred.
    #[test]
    fn recrawl_updates_metadata_but_preserves_trash() {
        let store = Store::open_in_memory().unwrap();
        let mut a = asset(Space::Personal, 1, Some(100), Some(1));
        a.rating = 2;
        a.description = "old caption".to_string();
        store.upsert_asset(&a).unwrap();
        flag_trashed(&store, 1, 9999);

        // Re-crawl reports a higher rating and a new caption for the same item.
        let mut recrawled = asset(Space::Personal, 1, Some(100), Some(2));
        recrawled.rating = 5;
        recrawled.description = "new caption".to_string();
        recrawled.camera = "Apple iPhone 15".to_string();
        store.upsert_asset(&recrawled).unwrap();

        // Still trashed (not un-trashed by the re-crawl)...
        assert_eq!(store.asset_count(Space::Personal).unwrap(), 0);
        assert_eq!(trashed_count(&store), 1);
        // ...but the metadata reflects the re-crawl.
        let (rating, description, camera): (i64, String, String) = store
            .conn
            .query_row(
                "SELECT rating, description, camera FROM assets WHERE server_id = 1",
                [],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
            )
            .unwrap();
        assert_eq!(rating, 5, "re-crawl must refresh rating");
        assert_eq!(
            description, "new caption",
            "re-crawl must refresh description"
        );
        assert_eq!(camera, "Apple iPhone 15");
        let trashed_at: Option<i64> = store
            .conn
            .query_row(
                "SELECT trashed_at FROM assets WHERE server_id = 1",
                [],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(
            trashed_at,
            Some(9999),
            "trashed_at must survive a metadata re-crawl"
        );
    }
}

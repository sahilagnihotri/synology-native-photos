//! The UniFFI boundary crate exposing PhotosCore to Swift.

use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};

use models::{
    Album, ApiCapability, Asset, CertInfo, Connection, CoreError, CrawlProgress, DayCount,
    DiscoveryCollection, MediaKind, Person, Place, RecycleBinContents, RecycleBinStatus,
    RecycleItem, SearchFacets, SearchFilters, Session, SessionState, Space, Subject, Tag,
    ThumbnailData, ThumbnailSize, VideoPlaybackSource,
};
use persistence::Store;
use sync_engine::crawl::{Crawler, ProgressSink};
use sync_engine::delta::DeltaReconciler;
use sync_engine::{AssetPage, ListedPage, PageSource};
use synology_api::browse::CollectionFilter;
use synology_api::namespace::{browse_album_api, browse_item_api, normal_album_api};
use synology_api::Transport;

mod recycle_listing;
mod temp_sweep;

uniffi::setup_scaffolding!("photoscore");

/// The dedicated folder inside the Personal Photos library that edited copies
/// are uploaded into (created on demand via `create_parents`). Keeping edits in
/// their own clearly-named directory makes a saved edit obviously an ADDED
/// asset sitting next to the untouched originals, never a mutation of one.
const EDITED_PHOTOS_FOLDER: &str = "/home/Photos/Edited";

/// Subdirectory of `cache_dir` that holds downloaded originals.
const ORIGINALS_DIR: &str = "originals";

/// The thumbnails in the cache dir.
const THUMBS_DIR: &str = "thumbs";

/// How long a sign in waits for the list of API versions. It works without.
const SIGN_IN_PROBE_LIMIT: std::time::Duration = std::time::Duration::from_secs(5);

/// Trivial cross-boundary smoke function. Returns the core crate version.
/// Proves Swift can call into Rust over UniFFI before the full PhotosCore lands.
#[uniffi::export]
pub fn core_version() -> String {
    env!("CARGO_PKG_VERSION").to_string()
}

/// Implemented on the Swift side; called from Rust during crawl_space.
#[uniffi::export(callback_interface)]
pub trait FfiCrawlObserver: Send + Sync {
    fn on_progress(&self, progress: CrawlProgress);
}

/// Adapts synology-api's `list_items_page` onto the sync-engine `PageSource`
/// trait for one fixed transport/session/API-version triple. sync-engine
/// only ever sees this trait, never the HTTP client directly.
struct ApiPageSource {
    transport: Transport,
    sid: String,
    version: u32,
    syno_token: Option<String>,
    /// The account identity of the session these pages come from (see
    /// `account_identity`). `run_with_store` refuses to let a source write
    /// into an index bound to a different account.
    account: String,
    /// `PhotosCore::index_clear_due`: true once the user signed out while this
    /// source was in use.
    signed_out: Arc<AtomicBool>,
}

impl ApiPageSource {
    /// Stops a sync that outlived its sign out, also when the NAS never heard
    /// of the sign out and would go on answering.
    fn ensure_signed_in(&self) -> Result<(), CoreError> {
        if self.signed_out.load(Ordering::SeqCst) {
            return Err(CoreError::Auth {
                message: "signed out during the sync".into(),
            });
        }
        Ok(())
    }
}

#[async_trait::async_trait]
impl PageSource for ApiPageSource {
    async fn list_items(
        &self,
        space: Space,
        offset: u32,
        limit: u32,
    ) -> Result<AssetPage, CoreError> {
        let page = self.list_page(space, offset, limit).await?;
        Ok(AssetPage {
            assets: page.assets,
            total: page.total,
        })
    }

    /// Pages through `synology_api::list_items_page`, which keeps an item
    /// that cannot be decoded yet (no cache_key while DSM builds its
    /// thumbnail) as a skipped id instead of failing the whole page. The
    /// crawl and the reconcile page on `raw_count`, so such an item neither
    /// blocks them nor ends the listing early.
    async fn list_page(
        &self,
        space: Space,
        offset: u32,
        limit: u32,
    ) -> Result<ListedPage, CoreError> {
        self.ensure_signed_in()?;
        let page = synology_api::list_items_page(
            &self.transport,
            &self.sid,
            space,
            offset,
            limit,
            self.version,
            self.syno_token.as_deref(),
        )
        .await?;
        self.ensure_signed_in()?;
        // The Browse.Item list does not return a grand total on every DSM build; when
        // absent we treat a short page as the end. Report the running count as total so
        // the barrier still flips on the final short page (offset >= total holds). The
        // raw count decides this, never the number of decoded assets.
        let total = if page.raw_count < limit {
            (offset as u64) + page.raw_count as u64
        } else {
            (offset as u64) + limit as u64 + 1
        };
        Ok(ListedPage {
            assets: page.assets,
            total,
            raw_count: page.raw_count,
            skipped_ids: page.skipped_ids,
        })
    }
}

/// Adapts the UniFFI callback interface onto sync-engine's internal
/// `ProgressSink`, so sync-engine stays free of UniFFI concerns.
struct ObserverSink {
    observer: Box<dyn FfiCrawlObserver>,
}
impl ProgressSink for ObserverSink {
    fn emit(&self, progress: CrawlProgress) {
        self.observer.on_progress(progress);
    }
}

/// Post-login connection state held inside the core.
struct Live {
    transport: Transport,
    session: Session,
    connection: Connection,
    capabilities: Vec<ApiCapability>,
    /// `account_identity` of this session, the same value the index was
    /// bound to just before this `Live` was set.
    account: String,
}

/// The single UniFFI-exported facade. Swift holds one instance per app run.
///
/// `Store` wraps a `rusqlite::Connection`, whose internal statement cache uses
/// a `RefCell` and so is not `Sync`. UniFFI objects are shared across threads
/// as `Arc<Self>`, so `store` is held behind a `Mutex` (like `live`) rather
/// than bare, to satisfy `Send + Sync` and to make the cross-thread access
/// pattern explicit rather than accidental.
///
/// Because `Store` is not `Sync`, `&Store` is not `Send` either, so a
/// `Crawler`/`DeltaReconciler` borrowing it can never be held across an
/// `.await` inside a future the tokio `async_runtime` binding requires to be
/// `Send` (uniffi's exported async methods must return a `Send` future).
/// `crawl_space`/`reconcile_delta` route around this by taking the `Store`
/// *out* of the mutex by value and moving it onto a dedicated blocking
/// thread (`spawn_blocking`), where the whole crawl - including its
/// internal network awaits - runs synchronously via `Handle::block_on`; the
/// owned `Store` is moved back into the mutex once the blocking task
/// returns, even if the crawl itself panicked partway through (the panic is
/// caught on the blocking thread and turned into an ordinary error, see
/// `run_with_store`), so a single bad crawl can never leave the core
/// permanently unusable. The mutex guard itself is only ever held for the
/// instant of the swap, never across any `.await`.
#[derive(uniffi::Object)]
pub struct PhotosCore {
    /// `Option` so `run_with_store` can `take()` the owned `Store` out for
    /// the duration of a blocking-thread crawl and put it back afterward,
    /// without ever holding the mutex guard itself across an `.await`.
    /// Empty (`None`) while a crawl/reconcile is running on its blocking
    /// thread, which can take minutes.
    store: Mutex<Option<Store>>,
    /// A second connection to the same database, for the reads that come
    /// while a crawl or reconcile has `store` out (see `read_index`). WAL lets
    /// it read the last committed state while the sync writes. Lock order:
    /// `store`, then this.
    reader: Mutex<Store>,
    cache_dir: String,
    live: Mutex<Option<Live>>,
    /// Serializes every delete-path MUTATION (delete_assets,
    /// restore_recently_deleted, empty_recently_deleted) so they never
    /// interleave. This is a `tokio::Mutex`, not the std `Mutex` that guards
    /// `store`: it is deliberately held across `.await` points for the whole
    /// operation, so a restore and an empty of the same recycle-bin items can
    /// never race. Acquired exactly once per public call.
    trash_lock: tokio::sync::Mutex<()>,
    /// Local row removals for deletes the NAS confirmed while a crawl or
    /// reconcile held the store, or whose local removal failed. Applied by
    /// `apply_pending_local_deletes` from `return_store`, the grid reads and
    /// `delete_assets`. Lock order: `store`, then this.
    pending_local_deletes: Mutex<Vec<(Space, Vec<i64>)>>,
    /// Set when the last drain left removals queued; grid reads then skip
    /// the retry until a hand back or a delete drains again.
    pending_drain_failed: AtomicBool,
    /// A sign out or a switch of account has not cleared the index and the
    /// caches yet, because a sync had the store
    /// or because clearing failed. Until it is done no sync starts and nobody
    /// signs in. `clear_marker` keeps it across a restart.
    index_clear_due: Arc<AtomicBool>,
    clear_marker: std::path::PathBuf,
    /// The walk that a recycle bin listing in progress pages through. Never
    /// read by a restore or delete. Lock order: `live`, then this.
    recycle_listing: recycle_listing::RecycleListing,
}

#[uniffi::export(async_runtime = "tokio")]
impl PhotosCore {
    /// Construct with a local DB directory. Opens/creates SQLite + runs migrations.
    #[uniffi::constructor]
    pub fn new(db_dir: String, cache_dir: String) -> Result<Arc<Self>, CoreError> {
        let db_path = std::path::Path::new(&db_dir).join("photos.sqlite");
        let store = Store::open_at(&db_path)?;
        let reader = Store::open_at(&db_path)?;
        let clear_marker = std::path::Path::new(&db_dir).join(CLEAR_MARKER);
        let clear_due = clear_marker.exists();
        // Originals that old builds left in the system temp folder.
        temp_sweep::start(std::path::Path::new(&db_dir));
        // Downloads that a crash cut off.
        let cache = std::path::Path::new(&cache_dir);
        temp_sweep::start_partial([cache.join(ORIGINALS_DIR), cache.join(THUMBS_DIR)]);
        let core = PhotosCore {
            store: Mutex::new(Some(store)),
            reader: Mutex::new(reader),
            cache_dir,
            live: Mutex::new(None),
            trash_lock: tokio::sync::Mutex::new(()),
            pending_local_deletes: Mutex::new(Vec::new()),
            pending_drain_failed: AtomicBool::new(false),
            index_clear_due: Arc::new(AtomicBool::new(clear_due)),
            clear_marker,
            recycle_listing: Default::default(),
        };
        if clear_due {
            // A sign out of the last run did not get to it. If it fails again
            // the next sign in repeats it and reports the error.
            let _ = core.clear_index();
        }
        Ok(Arc::new(core))
    }

    /// Log in against `connection` with the given credentials.
    ///
    /// `otp_code` and `device_token` are forwarded to `synology_api::login`
    /// untouched:
    /// - `otp_code = None` omits the param entirely, so an account with 2FA
    ///   enabled answers with `CoreError::OtpRequired` (see
    ///   `synology_api::auth`), which the Swift UI is expected to catch,
    ///   prompt for a code, and retry with `otp_code = Some(code)`.
    /// - `device_token` should be the value previously returned on
    ///   `Session.device_did` from an earlier login on this host+account
    ///   (the caller/UI is responsible for persisting it, e.g. Keychain).
    ///   Passing it lets a trusted device skip OTP; DSM rejecting a stale
    ///   token falls back to the same `CoreError::OtpRequired` as no token
    ///   at all (fail-closed, see `synology_api::auth` doc comment).
    ///
    /// On success, replaces any previously held `Live` state with a fresh
    /// transport/session pair and the API versions the NAS offers. If those
    /// cannot be read, every call uses its default version until the next start. The returned `Session`
    /// carries any device token DSM minted/confirmed in `device_did`; the
    /// caller is expected to persist it for a future `device_token` login.
    pub async fn login(
        &self,
        connection: Connection,
        username: String,
        password: String,
        otp_code: Option<String>,
        device_token: Option<String>,
    ) -> Result<Session, CoreError> {
        let transport = Transport::new(&connection)?;
        // Before the network call, which spends the one time code (AV-4).
        self.wait_for_index(&account_identity(&transport, &username))
            .await?;
        let session = synology_api::login(
            &transport,
            &username,
            &password,
            otp_code.as_deref(),
            device_token.as_deref(),
        )
        .await?;
        let capabilities = match tokio::time::timeout(
            SIGN_IN_PROBE_LIMIT,
            synology_api::probe_capabilities(&transport),
        )
        .await
        {
            Ok(Ok(capabilities)) => capabilities,
            _ => Vec::new(),
        };
        // From here to the new `live` nothing may wait: the index already
        // belongs to this account while no session of it is in place.
        let account = match self.bind_index_to_account(&transport, &username) {
            Ok(account) => account,
            Err(e) => {
                // Nobody will hold this session, so do not leave it open.
                let _ = synology_api::logout(&transport, &session.sid).await;
                return Err(e);
            }
        };
        let mut guard = self.live.lock().expect("live mutex poisoned");
        *guard = Some(Live {
            transport,
            session: session.clone(),
            connection,
            capabilities,
            account,
        });
        self.recycle_listing.forget();
        Ok(session)
    }

    /// Fetches the TLS certificate presented by `host` for trust-on-first-use
    /// approval, without ever trusting it for a real request (see
    /// `synology_api::fetch_server_cert_der` for exactly what is and is not
    /// relaxed during this one-shot probe).
    ///
    /// This is a standalone, session-free call: it can be made before
    /// `login` (indeed, that is the intended flow) to let the UI show the
    /// user the server's fingerprint + subject and get their approval before
    /// ever sending credentials anywhere. Approving means storing the
    /// returned `CertInfo.der` (Keychain or app config) and passing it as
    /// `Connection.pinned_cert_der` on the `Connection` used for `login`.
    pub async fn fetch_certificate(&self, host: String) -> Result<CertInfo, CoreError> {
        synology_api::fetch_server_cert_der(&host).await
    }

    /// Rebuild `Live` state from a previously stored `Session` (e.g. loaded
    /// from the Keychain) without re-running the login handshake.
    ///
    /// Probes capabilities (`SYNO.API.Info`, which DSM answers anonymously),
    /// then validates the session with one authenticated one item
    /// `Browse.Item` list in the personal space. A failure that maps to
    /// `CoreError::Auth` or `CoreError::OtpRequired` means the stored session
    /// is no longer accepted by DSM, so this reports `SessionState::Expired`
    /// rather than an error the caller has to handle as failure; the UI can
    /// react by sending the user back through `login`. Any other error (for
    /// example a network failure) is fail closed and propagated as is.
    pub async fn restore_session(
        &self,
        connection: Connection,
        session: Session,
    ) -> Result<SessionState, CoreError> {
        let transport = Transport::new(&connection)?;
        self.wait_for_index(&account_identity(&transport, &session.username))
            .await?;
        // SYNO.API.Info answers anonymously, so a successful probe says
        // nothing about the saved sid. Prove the session with one
        // authenticated one item list before reporting it Valid; DSM answers
        // a dead sid there with 106/107/119, which maps to Auth.
        let probed = match synology_api::probe_capabilities(&transport).await {
            Ok(caps) => {
                let version =
                    synology_api::pin_version(&caps, "SYNO.Foto.Browse.Item", 2).unwrap_or(2);
                synology_api::list_items_page(
                    &transport,
                    &session.sid,
                    Space::Personal,
                    0,
                    1,
                    version,
                    session.syno_token.as_deref(),
                )
                .await
                .map(|_| caps)
            }
            Err(e) => Err(e),
        };
        match probed {
            Ok(caps) => {
                let account = self.bind_index_to_account(&transport, &session.username)?;
                let mut guard = self.live.lock().expect("live mutex poisoned");
                *guard = Some(Live {
                    transport,
                    session,
                    connection,
                    capabilities: caps,
                    account,
                });
                self.recycle_listing.forget();
                Ok(SessionState::Valid)
            }
            Err(CoreError::Auth { .. }) | Err(CoreError::OtpRequired) => Ok(SessionState::Expired),
            Err(other) => Err(other),
        }
    }

    /// Sign out: best-effort server-side logout, then unconditionally drop
    /// `Live`, clear the per-account thumbnail and original caches, and drop
    /// any queued local row removals (asset ids are per NAS, so a queued id
    /// must never reach the next account's index).
    ///
    /// Idempotent by construction: if no session is held, `taken` is `None`,
    /// the server logout call is skipped, and clearing an already-empty (or
    /// absent) cache dir is a no-op, so calling `sign_out` with nothing to
    /// sign out of always succeeds.
    pub async fn sign_out(&self) -> Result<(), CoreError> {
        // The index goes too, and both go first, so that a NAS that cannot be
        // reached does not hold them up. A session that only expired keeps its index, so
        // this is never called for one. A running sync has the index: it stops
        // at its next page, and `return_store` clears. `Err` means that the
        // clear failed. All else is done then, and the next start and the next
        // sign in repeat it. (Not in the doc comment above on purpose: a change
        // there changes the checksum in the bindings of every platform.)
        let taken = {
            let mut guard = self.live.lock().expect("live mutex poisoned");
            self.recycle_listing.forget();
            guard.take()
        };
        let cleared = self.clear_index();
        if let Some(live) = taken {
            // Nothing is cleared after this wait: the app may end during it, and
            // somebody else may be signed in by then.
            let _ = synology_api::logout(&live.transport, &live.session.sid).await;
        }
        cleared
    }

    /// End a session other than the live one on the NAS, for example a
    /// remembered session that a new sign in replaced. Touches neither `Live`
    /// nor any cache. A session the NAS no longer knows counts as ended.
    pub async fn end_session(
        &self,
        connection: Connection,
        session: Session,
    ) -> Result<(), CoreError> {
        synology_api::logout(&Transport::new(&connection)?, &session.sid).await
    }

    /// Probe `SYNO.API.Info` over the live session and cache the discovered
    /// capability set into `Live.capabilities` for later version pinning
    /// (Tasks 36/37 read it via `pin_version`).
    ///
    /// Fails closed with `CoreError::Auth` if no session is held rather than
    /// panicking: a caller that never logged in gets an error to handle, not
    /// a crash.
    ///
    /// A fresh `Transport` is rebuilt from the stored `Connection` inside the
    /// lock, then the lock is dropped before the `.await` so the std `Mutex`
    /// guard is never held across an await point.
    pub async fn probe_capabilities(&self) -> Result<Vec<ApiCapability>, CoreError> {
        let transport = {
            let guard = self.live.lock().expect("live mutex poisoned");
            match guard.as_ref() {
                Some(live) => Transport::new(&live.connection)?,
                None => {
                    return Err(CoreError::Auth {
                        message: "not logged in".into(),
                    })
                }
            }
        };
        let caps = synology_api::probe_capabilities(&transport).await?;
        if let Some(live) = self.live.lock().expect("live mutex poisoned").as_mut() {
            live.capabilities = caps.clone();
        }
        Ok(caps)
    }

    /// Drives a resumable full crawl of `space` to completion (or until
    /// interrupted by an error), reporting `CrawlProgress` to `observer`
    /// after every page via `ObserverSink`.
    ///
    /// Requires a live session: fails closed with `CoreError::Auth` if
    /// `login`/`restore_session` has not populated `Live`. `page_source_for`
    /// takes the `live` std `Mutex` guard only long enough to clone the
    /// transport/sid/version it needs and drops it before returning, well
    /// before any `.await` here runs.
    ///
    /// The crawl itself runs via `run_with_store` (see its doc comment):
    /// the `store` mutex is only ever locked for the instant needed to move
    /// the `Store` out and back in, never across an `.await`.
    pub async fn crawl_space(
        &self,
        space: Space,
        observer: Box<dyn FfiCrawlObserver>,
    ) -> Result<CrawlProgress, CoreError> {
        let source = self.page_source_for(space)?;
        self.crawl_with_source(space, source, observer).await
    }

    /// Runs delta reconciliation (new/changed/deleted) for `space` against
    /// the live session. Same auth and lock discipline as `crawl_space`.
    pub async fn reconcile_delta(&self, space: Space) -> Result<CrawlProgress, CoreError> {
        let source = self.page_source_for(space)?;
        self.reconcile_with_source(space, source).await
    }

    /// Reads back the persisted crawl progress for `space` with no network
    /// access at all. A plain sync `fn` (per the brief's signature); it
    /// works during a crawl too (see `read_index`).
    pub fn crawl_progress(&self, space: Space) -> Result<CrawlProgress, CoreError> {
        self.read_index(|store| store.crawl_progress(space))
    }

    /// Local-only asset count for `space`; used by tests and diagnostics.
    pub fn asset_count(&self, space: Space) -> Result<u64, CoreError> {
        self.read_index(|store| store.asset_count(space))
    }

    /// Windowed local read of assets in `space`, newest-first, for the grid's
    /// scrolling. No network access at all: this is a plain sync `fn`.
    /// During a crawl it returns what the crawl has stored so far (see
    /// `read_index`).
    pub fn fetch_assets(
        &self,
        space: Space,
        offset: u32,
        limit: u32,
    ) -> Result<Vec<Asset>, CoreError> {
        self.read_index(|store| store.fetch_assets(space, offset, limit))
    }

    /// Local-only read of every asset in `space` that carries a GPS coordinate
    /// (both latitude and longitude present), newest-first. Backs the future
    /// Map view, which plots the located subset. Deliberately not windowed: the
    /// located subset is small relative to the full library and the map needs
    /// them all at once to cluster. No network access at all; same lock
    /// discipline as `fetch_assets`.
    pub fn located_assets(&self, space: Space) -> Result<Vec<Asset>, CoreError> {
        self.read_index(|store| store.located_assets(space))
    }

    /// Windowed local read of assets in `space` matching the Quick Filter
    /// facets (media kind, a `taken_at` floor/ceiling in unix seconds, and a
    /// minimum star rating), newest-first with the exact same ordering as
    /// `fetch_assets` so a filtered scroll pages stably. Every facet is
    /// optional; passing all `None` returns exactly what `fetch_assets` returns
    /// for the same window. No network access at all: this only ever locks
    /// `store` for the duration of the read, same discipline as `fetch_assets`.
    ///
    /// This is a COMPOUND, local-index filter over the facets the local index
    /// carries (`media_kind`, `taken_at`, `rating`). People, Geolocation, and
    /// Favorites are deliberately not folded in here: they are server-side
    /// clusters with their own sidebar destinations (`fetch_assets_for`), not
    /// local-index columns.
    // Exported over UniFFI as flat optional filters; bundling them into a
    // struct would change the Swift API for no gain.
    #[allow(clippy::too_many_arguments)]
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
        self.read_index(|store| {
            store.filter_assets(
                space,
                media_kind,
                taken_after,
                taken_before,
                min_rating,
                offset,
                limit,
            )
        })
    }

    /// Local-only count of assets in `space` matching the same Quick Filter
    /// facets as `filter_assets`; with all facets `None` this equals
    /// `asset_count`. Lets the grid size a filtered result set for windowing
    /// and readiness without paging the rows. No network access; same lock
    /// discipline as `fetch_assets`/`asset_count`.
    pub fn filter_count(
        &self,
        space: Space,
        media_kind: Option<MediaKind>,
        taken_after: Option<i64>,
        taken_before: Option<i64>,
        min_rating: Option<u8>,
    ) -> Result<u64, CoreError> {
        self.read_index(|store| {
            store.filter_count(space, media_kind, taken_after, taken_before, min_rating)
        })
    }

    /// Local-only date histogram for `space`: one bucket per calendar day
    /// (newest first) plus a trailing Unknown Date bucket for undated rows,
    /// with counts summing to `asset_count` and lining up with `fetch_assets`'
    /// ordering exactly (see `persistence::Store::date_histogram`). No network
    /// access; same lock discipline as `fetch_assets`/`asset_count`, so the
    /// grid can read the section structure cheaply without paging the library.
    pub fn date_histogram(&self, space: Space) -> Result<Vec<DayCount>, CoreError> {
        self.read_index(|store| store.date_histogram(space))
    }

    /// Local read of every album in `space`, ordered by name. No network
    /// access; same lock discipline as `fetch_assets`/`asset_count`.
    ///
    /// Not currently wired to anything crawling albums into the local
    /// index (nothing populates the `albums` table yet), so this always
    /// returns whatever was upserted by a prior test/tool run, typically
    /// empty. The user-visible Albums sidebar reads the live NAS-backed
    /// `fetch_albums` below instead, matching the discovery-browse
    /// collections (no local index for those either).
    pub fn fetch_local_albums(&self, space: Space) -> Result<Vec<Album>, CoreError> {
        self.read_index(|store| store.fetch_albums(space))
    }

    /// Lists albums (`SYNO.Foto.Browse.Album`), a live network call every
    /// time: same discipline as `fetch_people`/`fetch_tags`/etc, there is no
    /// local index for the live NAS album list in this pass. Personal space
    /// only, matching every other discovery-browse lister in this facade.
    /// Requires a live session; fails closed with `CoreError::Auth`
    /// otherwise.
    pub async fn fetch_albums(&self, offset: u32, limit: u32) -> Result<Vec<Album>, CoreError> {
        let (transport, sid, version, syno_token) =
            self.discovery_call_context("SYNO.Foto.Browse.Album")?;
        synology_api::list_albums(
            &transport,
            &sid,
            Space::Personal,
            offset,
            limit,
            version,
            syno_token.as_deref(),
        )
        .await
    }

    /// Creates an empty album in Personal space and returns it.
    pub async fn create_album(&self, name: String) -> Result<Album, CoreError> {
        let space = Space::Personal;
        let (transport, sid, version, syno_token) =
            self.write_call_context(normal_album_api(space), 1)?;
        synology_api::create_album(
            &transport,
            &sid,
            space,
            &name,
            version,
            syno_token.as_deref(),
        )
        .await
    }

    /// Adds photos to an album. The photos themselves do not change. A long
    /// list goes out in parts, so after an error some may already be added.
    pub async fn add_to_album(&self, album_id: i64, asset_ids: Vec<i64>) -> Result<(), CoreError> {
        let space = Space::Personal;
        let (transport, sid, version, syno_token) =
            self.write_call_context(normal_album_api(space), 1)?;
        for part in asset_ids.chunks(WRITE_BATCH) {
            synology_api::add_items(
                &transport,
                &sid,
                space,
                album_id,
                part,
                version,
                syno_token.as_deref(),
            )
            .await?;
        }
        Ok(())
    }

    /// Takes photos out of an album. They stay in the library. After an error
    /// some may already be out, as in `add_to_album`.
    pub async fn remove_from_album(
        &self,
        album_id: i64,
        asset_ids: Vec<i64>,
    ) -> Result<(), CoreError> {
        let space = Space::Personal;
        let (transport, sid, version, syno_token) =
            self.write_call_context(normal_album_api(space), 1)?;
        for part in asset_ids.chunks(WRITE_BATCH) {
            synology_api::remove_items(
                &transport,
                &sid,
                space,
                album_id,
                part,
                version,
                syno_token.as_deref(),
            )
            .await?;
        }
        Ok(())
    }

    /// Deletes an album. Every photo in it stays in the library.
    pub async fn delete_album(&self, album_id: i64) -> Result<(), CoreError> {
        let space = Space::Personal;
        let (transport, sid, version, syno_token) =
            self.write_call_context(browse_album_api(space), 1)?;
        synology_api::delete_album(
            &transport,
            &sid,
            space,
            album_id,
            version,
            syno_token.as_deref(),
        )
        .await
    }

    /// Marks photos of Personal space as favorites, or no longer. The flag is
    /// kept by Synology Photos, the files do not change. An older Synology
    /// Photos without this call gives `CoreError::CapabilityUnavailable`.
    /// After an error some may already be changed, as in `add_to_album`.
    pub async fn set_favorite(&self, asset_ids: Vec<i64>, favorite: bool) -> Result<(), CoreError> {
        let space = Space::Personal;
        let api = browse_item_api(space);
        let wanted = synology_api::SET_FAVORITE_VERSION;
        let (transport, sid, version, syno_token) = self.write_call_context(api, wanted)?;
        if version < wanted {
            return Err(CoreError::CapabilityUnavailable { api: api.into() });
        }
        for part in asset_ids.chunks(WRITE_BATCH) {
            synology_api::set_favorite(
                &transport,
                &sid,
                space,
                part,
                favorite,
                version,
                syno_token.as_deref(),
            )
            .await?;
        }
        Ok(())
    }

    /// Lists People (`SYNO.Foto.Browse.Person`), a live network call every
    /// time: unlike `fetch_assets`/`fetch_albums`, discovery-browse
    /// collections have no local index in this pass, so this always hits
    /// the NAS. Requires a live session; fails closed with `CoreError::Auth`
    /// otherwise.
    pub async fn fetch_people(&self, offset: u32, limit: u32) -> Result<Vec<Person>, CoreError> {
        let (transport, sid, version, syno_token) =
            self.discovery_call_context("SYNO.Foto.Browse.Person")?;
        synology_api::list_people(
            &transport,
            &sid,
            offset,
            limit,
            version,
            syno_token.as_deref(),
        )
        .await
    }

    /// Lists Places (`SYNO.Foto.Browse.Geocoding`). Same live-call and auth
    /// discipline as `fetch_people`.
    pub async fn fetch_places(&self, offset: u32, limit: u32) -> Result<Vec<Place>, CoreError> {
        let (transport, sid, version, syno_token) =
            self.discovery_call_context("SYNO.Foto.Browse.Geocoding")?;
        synology_api::list_places(
            &transport,
            &sid,
            offset,
            limit,
            version,
            syno_token.as_deref(),
        )
        .await
    }

    /// Lists Subjects (`SYNO.Foto.Browse.Concept`). Same live-call and auth
    /// discipline as `fetch_people`.
    pub async fn fetch_subjects(&self, offset: u32, limit: u32) -> Result<Vec<Subject>, CoreError> {
        let (transport, sid, version, syno_token) =
            self.discovery_call_context("SYNO.Foto.Browse.Concept")?;
        synology_api::list_subjects(
            &transport,
            &sid,
            offset,
            limit,
            version,
            syno_token.as_deref(),
        )
        .await
    }

    /// Lists Tags (`SYNO.Foto.Browse.GeneralTag`). Same live-call and auth
    /// discipline as `fetch_people`.
    pub async fn fetch_tags(&self, offset: u32, limit: u32) -> Result<Vec<Tag>, CoreError> {
        let (transport, sid, version, syno_token) =
            self.discovery_call_context("SYNO.Foto.Browse.GeneralTag")?;
        synology_api::list_tags(
            &transport,
            &sid,
            offset,
            limit,
            version,
            syno_token.as_deref(),
        )
        .await
    }

    /// Fetches the photos belonging to one discovery-browse `collection`
    /// (a person, place, tag, subject, album, or the user's favorites), windowed
    /// the same way `fetch_assets` windows the library grid. Unlike
    /// `fetch_assets`, this always hits the NAS directly (no local index
    /// for discovery collections yet), but keeps the same unit_id/token
    /// invariants every other browse call in this crate relies on.
    ///
    /// Requires a live session; fails closed with `CoreError::Auth`
    /// otherwise. Personal space only, matching
    /// `synology_api::browse::CollectionFilter`'s own scope.
    pub async fn fetch_assets_for(
        &self,
        collection: DiscoveryCollection,
        offset: u32,
        limit: u32,
    ) -> Result<Vec<Asset>, CoreError> {
        let filter = match collection {
            DiscoveryCollection::Person { id } => CollectionFilter::Person(id),
            DiscoveryCollection::Place { id } => CollectionFilter::Place(id),
            DiscoveryCollection::Tag { id } => CollectionFilter::Tag(id),
            DiscoveryCollection::Favorites => CollectionFilter::Favorites,
            DiscoveryCollection::Album { id } => CollectionFilter::Album(id),
            DiscoveryCollection::Subject { id } => CollectionFilter::Subject(id),
        };
        let api = "SYNO.Foto.Browse.Item";
        let (transport, sid, version, syno_token) =
            self.write_call_context(api, filter.desired_version())?;
        // An older version does not know this filter, so say what is missing
        // instead of sending a request that can only fail or list too much.
        if version < filter.desired_version() {
            return Err(CoreError::CapabilityUnavailable { api: api.into() });
        }
        synology_api::list_items_filtered(
            &transport,
            &sid,
            filter,
            offset,
            limit,
            version,
            syno_token.as_deref(),
        )
        .await
    }

    /// SERVER-side People/Geolocation + date filter over the library, windowed
    /// live the same way `fetch_assets_for` windows a discovery collection: a
    /// single `SYNO.Foto.Browse.Item method=list` request that AND-combines any
    /// of a `person_id`, a `geocoding_id`, and a `start_time`/`end_time`
    /// taken-at range (all unix-second / cluster-id integers, all optional and
    /// only the set ones sent). This backs the library Quick Filter whenever a
    /// People or Geolocation facet is chosen: those are Browse.Item query params
    /// on the NAS, not local-index columns, so they cannot go through the local
    /// `filter_assets` path (which stays the accurate route for file type +
    /// rating + date with no person/geo). See `synology_api::filter_items` for
    /// the real-NAS verification and why `type` is never sent (file type stays
    /// local).
    ///
    /// Always a live NAS call, no local index. Uses the `Browse.Item` pinned
    /// version (v2+, like the discovery path), via `discovery_call_context`.
    /// Requires a live session; fails closed with `CoreError::Auth` otherwise.
    #[allow(clippy::too_many_arguments)]
    pub async fn filter_items_remote(
        &self,
        space: Space,
        start_time: Option<i64>,
        end_time: Option<i64>,
        person_id: Option<i64>,
        geocoding_id: Option<i64>,
        offset: u32,
        limit: u32,
    ) -> Result<Vec<Asset>, CoreError> {
        let (transport, sid, version, syno_token) =
            self.discovery_call_context(browse_item_api(space))?;
        synology_api::filter_items(
            &transport,
            &sid,
            space,
            start_time,
            end_time,
            person_id,
            geocoding_id,
            offset,
            limit,
            version,
            syno_token.as_deref(),
        )
        .await
    }

    /// Keyword search (`SYNO.Foto.Search.Search`, method `list_item`),
    /// windowed the same way `fetch_assets_for` windows a discovery
    /// collection: always a live NAS call, no local index. Personal space
    /// only, matching the confirmed real-NAS scope (see the search plan
    /// doc for the probe transcript). An empty or no-match keyword
    /// resolves to an empty `Vec`, not an error; the caller (the app's
    /// empty-state UI) treats that as "no results", never as a failure.
    ///
    /// Requires a live session; fails closed with `CoreError::Auth`
    /// otherwise.
    pub async fn search_assets(
        &self,
        keyword: String,
        offset: u32,
        limit: u32,
    ) -> Result<Vec<Asset>, CoreError> {
        let (transport, sid, version, syno_token) =
            self.discovery_call_context("SYNO.Foto.Search.Search")?;
        synology_api::search(
            &transport,
            &sid,
            &keyword,
            offset,
            limit,
            version,
            syno_token.as_deref(),
        )
        .await
    }

    /// Same as `search_assets`, but additionally narrows results to
    /// `filters.start_time`/`filters.end_time` (unix seconds), the one
    /// confirmed-working facet filter on `Search.Search list_item` -- see
    /// `models::SearchFilters`'s doc comment for the probe that ruled every
    /// camera/aperture/geocoding/media-type candidate out. A default
    /// `SearchFilters` (both fields `None`) behaves exactly like
    /// `search_assets`.
    ///
    /// Requires a live session; fails closed with `CoreError::Auth`
    /// otherwise.
    pub async fn search_assets_filtered(
        &self,
        keyword: String,
        filters: SearchFilters,
        offset: u32,
        limit: u32,
    ) -> Result<Vec<Asset>, CoreError> {
        let (transport, sid, version, syno_token) =
            self.discovery_call_context("SYNO.Foto.Search.Search")?;
        synology_api::search_filtered(
            &transport,
            &sid,
            &keyword,
            &filters,
            offset,
            limit,
            version,
            syno_token.as_deref(),
        )
        .await
    }

    /// Fetches the search facet catalog (`SYNO.Foto.Search.Filter`,
    /// `method=list`): camera, aperture, and geocoding facets for display,
    /// plus the media-type list. See `models::SearchFacets`'s doc comment
    /// for why these are shown but not (yet) filterable -- only the date
    /// range on `search_assets_filtered` is a real working filter on this
    /// NAS.
    ///
    /// A live network call every time, same discipline as
    /// `fetch_people`/`fetch_places`/etc: no local index for the facet
    /// catalog. Requires a live session; fails closed with `CoreError::Auth`
    /// otherwise.
    pub async fn fetch_search_facets(&self) -> Result<SearchFacets, CoreError> {
        let (transport, sid, _version, syno_token) =
            self.discovery_call_context("SYNO.Foto.Search.Filter")?;
        synology_api::search_facets(&transport, &sid, syno_token.as_deref()).await
    }

    /// Fetches a thumbnail for `unit_id` at `size`, served from a
    /// composite-key on-disk cache whenever possible.
    ///
    /// `unit_id` MUST be `Asset.unit_id` (from `additional.thumbnail.unit_id`
    /// on the browse response), NOT `Asset.id`. The Synology thumbnail
    /// endpoint keys on unit_id; sending the browse item id returns an html
    /// error page instead of image bytes, which is the root cause of a
    /// previous blank-thumbnail bug. Callers (the Swift ThumbnailCache) pass
    /// `asset.unitId`.
    ///
    /// The cache path is `{cache_dir}/thumbs/{hex_digest}.jpg`, where
    /// `hex_digest` is a hash of `(space, unit_id, size, cache_key)`. Hashing
    /// the composite key rather than interpolating any of its parts (in
    /// particular the NAS-supplied `cache_key`) directly into the filename
    /// means the filename is always a fixed-length hex string: no path
    /// separator, no `..`, no length blowup can ever reach the filesystem,
    /// even if `cache_key` were ever malformed or unexpectedly large. A
    /// changed `cache_key` still hashes to a different digest, so this keeps
    /// the same invalidation property as before: whenever the server-side
    /// asset changes and the NAS mints a new cache_key, the new call produces
    /// a different path and can never be served a stale file.
    ///
    /// On a cache hit, this returns entirely from disk with no network
    /// access. On a miss, `live` is locked only long enough to clone the
    /// transport/sid/version triple it needs; the guard is dropped before the
    /// `fetch_thumbnail` `.await`, matching the discipline used by
    /// `page_source_for`/`crawl_space` elsewhere in this file. The fetched
    /// bytes are written atomically (temp file in the same directory, then
    /// renamed into place) so a concurrent reader/writer or a symlink planted
    /// at the target path can never observe a partial write or be written
    /// through.
    ///
    /// Fails closed with `CoreError::Auth` if no session is held.
    pub async fn thumbnail(
        &self,
        space: Space,
        unit_id: i64,
        cache_key: String,
        size: ThumbnailSize,
    ) -> Result<ThumbnailData, CoreError> {
        let dir = std::path::Path::new(&self.cache_dir).join(THUMBS_DIR);
        let path = dir.join(format!(
            "{}.jpg",
            cache_digest(&[
                space_tag(space),
                &unit_id.to_string(),
                size_tag(size),
                &cache_key
            ])
        ));
        if path.exists() {
            let bytes = std::fs::read(&path).map_err(|e| CoreError::Storage {
                message: e.to_string(),
            })?;
            return Ok(ThumbnailData {
                cached_path: path.to_string_lossy().into(),
                bytes,
            });
        }

        let (transport, sid, version, syno_token, account) = {
            let guard = self.live.lock().expect("live mutex poisoned");
            let live = guard.as_ref().ok_or(CoreError::Auth {
                message: "not logged in".into(),
            })?;
            let api = match space {
                Space::Personal => "SYNO.Foto.Thumbnail",
                Space::Shared => "SYNO.FotoTeam.Thumbnail",
            };
            let version = synology_api::pin_version(&live.capabilities, api, 2).unwrap_or(2);
            (
                Transport::new(&live.connection)?,
                live.session.sid.clone(),
                version,
                live.session.syno_token.clone(),
                live.account.clone(),
            )
        };

        let bytes = synology_api::fetch_thumbnail(
            &transport,
            &sid,
            space,
            unit_id,
            &cache_key,
            size,
            version,
            syno_token.as_deref(),
        )
        .await?;
        self.keep_in_cache(CacheFile::holding(&dir, &bytes)?, &path, &account)?;
        Ok(ThumbnailData {
            cached_path: path.to_string_lossy().into(),
            bytes,
        })
    }

    /// Downloads the original full-resolution bytes for `unit_id` into the
    /// `originals` cache dir (emptied on sign out and on an account switch)
    /// and returns its absolute path. Read-only: never writes
    /// anything back to the NAS.
    ///
    /// `unit_id` MUST be `Asset.unit_id`, not `Asset.id`, for the same
    /// reason as `thumbnail` above: the download endpoint keys on unit_id.
    ///
    /// Same lock discipline as `thumbnail`: `live` is locked only long enough
    /// to clone the transport/sid/version triple, then dropped before the
    /// network `.await`. The destination filename is a hash of
    /// `(unit_id, cache_key)` for the same path-safety reason as `thumbnail`
    /// (the NAS-supplied `cache_key` never appears literally in a path), and
    /// the bytes are written atomically (temp file, then renamed into place).
    ///
    /// Fails closed with `CoreError::Auth` if no session is held.
    pub async fn download_original(
        &self,
        space: Space,
        unit_id: i64,
        cache_key: String,
    ) -> Result<String, CoreError> {
        let (transport, sid, version, syno_token, account) = {
            let guard = self.live.lock().expect("live mutex poisoned");
            let live = guard.as_ref().ok_or(CoreError::Auth {
                message: "not logged in".into(),
            })?;
            let api = match space {
                Space::Personal => "SYNO.Foto.Download",
                Space::Shared => "SYNO.FotoTeam.Download",
            };
            let version = synology_api::pin_version(&live.capabilities, api, 2).unwrap_or(2);
            (
                Transport::new(&live.connection)?,
                live.session.sid.clone(),
                version,
                live.session.syno_token.clone(),
                live.account.clone(),
            )
        };

        let dir = std::path::Path::new(&self.cache_dir).join(ORIGINALS_DIR);
        let path = dir.join(format!(
            "syno-orig-{}",
            cache_digest(&[&unit_id.to_string(), &cache_key])
        ));
        // Straight to disk: a video can be larger than the memory. Dropping
        // `target` before `persist` removes the partial file.
        let mut target = CacheFile::create(&dir)?;
        synology_api::download_original(
            &transport,
            &sid,
            space,
            unit_id,
            &cache_key,
            version,
            syno_token.as_deref(),
            target.file(),
        )
        .await?;
        self.keep_in_cache(target, &path, &account)?;
        Ok(path.to_string_lossy().into())
    }

    /// Resolves how the detail viewer should play back `asset` (a video,
    /// including the motion `.MOV` component of a Live Photo, which now
    /// classifies as `MediaKind::Video` via its `live_type` -- see
    /// `models::VideoPlaybackSource`'s doc comment).
    ///
    /// READ-ONLY PROBE FINDING (verified against the real NAS): SYNO.API.Info
    /// genuinely advertises `SYNO.Foto.Streaming` (and `SYNO.FotoTeam.Streaming`),
    /// versions 1-2, so the API exists on this DSM build. However every
    /// plausible method name tried against it (`stream`, `get`, `open`,
    /// `download`, `video`, `play`, `list`, `stream_get`, `get_stream`) answered
    /// with Synology error 103 ("no such method"), so no working streaming
    /// call was found. Per the feature brief's "correctness over cleverness"
    /// directive, this always returns `VideoPlaybackSource::LocalFile` today,
    /// downloading the asset's original bytes exactly the way
    /// `download_original` already does for still photos (same cache
    /// directory, same atomic-write discipline, same unit_id/cache_key
    /// contract) and handing back the local path for `AVPlayer` to open
    /// directly. `VideoPlaybackSource::Url` is reserved for whenever a real
    /// Streaming method is found; no code path produces it yet.
    ///
    /// Same lock discipline and auth-fail-closed behavior as
    /// `download_original`, which this delegates to internally.
    pub async fn video_playback_source(
        &self,
        space: Space,
        asset: Asset,
    ) -> Result<VideoPlaybackSource, CoreError> {
        let path = self
            .download_original(space, asset.unit_id, asset.cache_key)
            .await?;
        Ok(VideoPlaybackSource::LocalFile { path })
    }

    /// NON-DESTRUCTIVE EDIT SAVE: uploads the already-rendered edited JPEG
    /// `jpeg` as a BRAND-NEW file named `filename` into a dedicated
    /// `/home/Photos/Edited` folder inside the Personal Photos library, then
    /// triggers ONE Photos re-index so the new photo is picked up and appears
    /// in the library.
    ///
    /// SAFETY (the whole point of the edit feature): this ONLY ever adds a new
    /// file. It never downloads-to-mutate, never overwrites, and never deletes
    /// the original the edit was derived from. `upload_file` pins
    /// `overwrite=false`, so even a name collision fails closed rather than
    /// clobbering an existing file, and the original NAS asset is never named
    /// in any request here. Landing the copy in an obviously-named `Edited`
    /// folder makes it plainly an ADDED asset, not a changed one.
    ///
    /// FAIL CLOSED on the upload only: if the upload fails, the re-index is
    /// never sent (there is nothing new to index) and the error propagates.
    /// The re-index is best effort: if only it fails, the file is already
    /// safely uploaded, so the save still succeeds (a retry could only
    /// collide with or duplicate the upload) and the failure is logged; a
    /// later re-index picks the file up. There is no local index row to
    /// write here: the new photo only enters the local mirror when a
    /// subsequent crawl re-reads the library.
    ///
    /// Reuses `recycle_call_context` for the session basics (transport + sid +
    /// syno_token); like the File Station recycle calls, both the upload and
    /// the re-index carry their own fixed API versions, so no capability-pinned
    /// version needs resolving. Requires a live session; fails closed with
    /// `CoreError::Auth` if none is held.
    pub async fn save_edited_photo(
        &self,
        filename: String,
        jpeg: Vec<u8>,
    ) -> Result<(), CoreError> {
        let (transport, sid, syno_token) = self.recycle_call_context()?;
        synology_api::upload_file(
            &transport,
            &sid,
            syno_token.as_deref(),
            EDITED_PHOTOS_FOLDER,
            &filename,
            &jpeg,
        )
        .await?;
        // The edit is now safely on the NAS. A failed re-index must not fail
        // the save: a retry would re-upload the same name (refused, since
        // overwrite=false) or add a duplicate. The next re-index (a restore
        // or the NAS's own indexing) picks the file up.
        if let Err(e) = synology_api::trigger_reindex(&transport, &sid, syno_token.as_deref()).await
        {
            tracing::warn!("edited photo {filename} uploaded, but the re-index failed: {e}");
        }
        Ok(())
    }

    // --- Phase 2b: real delete + DSM recycle bin ------------------------
    //
    // The everyday delete now REMOVES the item from the Synology Photos
    // library outright (`SYNO.Foto.Browse.Item` `method=delete`), so it
    // disappears from Synology Photos everywhere (web app, phone), and the
    // physical original lands in the DSM home recycle bin at its mirrored
    // path, recoverable for the recycle bin's retention window. "Recently
    // Deleted" is that recycle bin, browsed/restored/emptied through DSM File
    // Station (`synology_api::recycle`). This replaced an older app-managed
    // trash-album flow, which has been removed.

    /// EVERYDAY DELETE: permanently removes `asset_ids` from the Synology
    /// Photos library via the real Foto delete verb, which lands each
    /// original in the DSM home recycle bin (recoverable). On server success,
    /// and only then, removes those rows from the local index so they leave
    /// the grid immediately.
    ///
    /// FAIL CLOSED: on any error from the server delete, the local mirror is
    /// left completely unchanged. An empty `asset_ids` is a no-op with no
    /// network call. Serialized with every other mutating operation via
    /// `trash_lock`. Requires a live session (fails closed with
    /// `CoreError::Auth`).
    ///
    /// ATOMICITY: the server delete and the local row removal are each
    /// transactional but not jointly atomic; the only failure window
    /// ("deleted on the NAS, local row still present") is the safe direction
    /// (the item lingers in the grid until the next reconcile/crawl drops it)
    /// and self-heals, never resurrecting a deleted asset. Once the server
    /// delete succeeded the call returns `Ok` even if the local removal
    /// fails or the store is busy: the removal is queued instead.
    pub async fn delete_assets(&self, space: Space, asset_ids: Vec<i64>) -> Result<(), CoreError> {
        if asset_ids.is_empty() {
            return Ok(());
        }
        let asked_by = self.live_account();
        let _lock = self.trash_lock.lock().await;
        let _change = self.recycle_listing.change();
        let mut ids = asset_ids;
        ids.sort_unstable();
        ids.dedup();
        let (transport, sid, version, syno_token) =
            self.write_call_context(browse_item_api(space), 7)?;
        self.ensure_account_is_still(&asked_by)?;
        let account = asked_by;
        // VC-3: ids still queued for a local removal were already deleted on
        // the NAS. Never send them again; apply the queue while the store is
        // here, and stop with no network call when nothing else is left.
        let already_gone: std::collections::HashSet<i64> = {
            let guard = self.store.lock().expect("store mutex poisoned");
            let queued = self
                .pending_local_deletes
                .lock()
                .expect("pending deletes mutex poisoned")
                .iter()
                .filter(|(s, _)| *s == space)
                .flat_map(|(_, queued)| queued.iter().copied())
                .collect();
            if let Some(store) = guard.as_ref() {
                self.apply_pending_local_deletes(store, false);
            }
            queued
        };
        ids.retain(|id| !already_gone.contains(id));
        if ids.is_empty() {
            return Ok(());
        }
        // With the home recycle bin off, the Foto delete is permanent. Refuse
        // here, not only in the UI, so no caller can lose an original. Read
        // live every call (the user can flip it in DSM). `Unknown` (a
        // non-admin account) still proceeds: the UI warns before it.
        let bin = synology_api::recycle_bin_status(&transport, &sid, syno_token.as_deref()).await?;
        if bin == RecycleBinStatus::Disabled {
            return Err(CoreError::CapabilityUnavailable {
                api: "the DSM home recycle bin (it is off, so a delete would be permanent; \
                      nothing was deleted)"
                    .to_string(),
            });
        }
        synology_api::permanent_delete(
            &transport,
            &sid,
            space,
            &ids,
            version,
            syno_token.as_deref(),
        )
        .await?;
        // Confirmed gone from the NAS; drop the local rows entirely. The NAS
        // delete already happened, so a local problem must not report the
        // delete as failed (a retry would fail on the server for ids that
        // are gone). If a crawl or reconcile holds the store, or the local
        // removal itself fails, queue the removal; the next grid read,
        // delete or store hand back that finds the store applies it (VC-3),
        // and the next reconcile drops the rows either way.
        //
        // VC-1: the ids belong to the account this call started with. If a
        // sign out or a sign in as someone else happened while the NAS call
        // ran, the index (and the queue) may now be another account's, so
        // touch neither. Checked under the store guard, which
        // `bind_index_to_account` holds while it clears the queue and before
        // it sets the new `Live`, so a removal can never be queued for the
        // old account after that clear. Lock order: `store`, then `live`.
        let guard = self.store.lock().expect("store mutex poisoned");
        if account.is_none() || self.live_account() != account {
            tracing::warn!(
                "deleted {} item(s) on the NAS, but the account changed during the call; \
                 the local index is left to the next sync",
                ids.len()
            );
            return Ok(());
        }
        let removed = match guard.as_ref() {
            Some(store) => match store.delete_assets(space, &ids) {
                Ok(_) => true,
                Err(e) => {
                    tracing::warn!(
                        "deleted {} item(s) on the NAS, but removing the local rows failed, \
                         queued for the next sync: {e}",
                        ids.len()
                    );
                    false
                }
            },
            None => {
                // A sync has the store. Take the rows out of the grid now;
                // the queue repeats it after the sync, which may have listed
                // the photos before they were deleted.
                let reader = self.reader.lock().expect("reader mutex poisoned");
                if let Err(e) = reader.delete_assets(space, &ids) {
                    tracing::warn!("local rows of a delete stay until the sync ends: {e}");
                }
                false
            }
        };
        if !removed {
            self.pending_local_deletes
                .lock()
                .expect("pending deletes mutex poisoned")
                .push((space, ids));
        }
        Ok(())
    }

    /// Lists the DSM home recycle bin's Photos tree (the "Recently Deleted"
    /// view), most-recently-deleted first, windowed by `offset`/`limit`. This
    /// is a File Station read against the live NAS (there is no local mirror
    /// of the recycle bin), so it needs a live session and makes network
    /// calls; an absent recycle folder returns an empty list, not an error.
    /// Fails closed with `CoreError::Auth` if no session is held.
    pub async fn fetch_recently_deleted(
        &self,
        offset: u32,
        limit: u32,
    ) -> Result<Vec<RecycleItem>, CoreError> {
        // Before the session is read: a sign in or out from here on ends the
        // ticket, so a walk with the old session is never kept.
        let ticket = (offset == 0).then(|| self.recycle_listing.begin());
        let (transport, sid, syno_token) = self.recycle_call_context()?;
        if ticket.is_none() {
            if let Some(page) = self.recycle_listing.page(&sid, offset, limit) {
                return Ok(page);
            }
        }
        let items = synology_api::walk_recycle_photos(&transport, &sid, syno_token.as_deref())
            .await?
            .items;
        let page = synology_api::recycle_page(&items, offset, limit);
        // A short page is the whole bin, there is nothing left to page.
        if let Some(ticket) = ticket.filter(|_| page.len() == limit as usize) {
            self.recycle_listing.keep(ticket, &sid, items);
        }
        Ok(page)
    }

    /// Everything `fetch_recently_deleted` lists, read fresh from the NAS in
    /// one piece, and whether that is the whole recycle bin. For the undo of a
    /// delete, which must not pick a file from a list with gaps.
    pub async fn recycle_bin_contents(&self) -> Result<RecycleBinContents, CoreError> {
        let (transport, sid, syno_token) = self.recycle_call_context()?;
        synology_api::walk_recycle_photos(&transport, &sid, syno_token.as_deref()).await
    }

    /// Whether the DSM recycle bin for user home folders is on, read live
    /// from the NAS every call (the user can flip it in DSM at any time). The
    /// everyday delete is only recoverable while this is `Enabled`; the UI
    /// asks before every delete. `Unknown` when DSM refuses or omits the
    /// setting (expected for a non-admin account). Fails closed with
    /// `CoreError::Auth` if no session is held.
    pub async fn recycle_bin_status(&self) -> Result<RecycleBinStatus, CoreError> {
        let (transport, sid, syno_token) = self.recycle_call_context()?;
        synology_api::recycle_bin_status(&transport, &sid, syno_token.as_deref()).await
    }

    /// RESTORE: moves each of `recycle_paths` back out of the recycle bin to
    /// its original library location (File Station move), then triggers ONE
    /// Photos re-index so the restored files reappear in the library.
    ///
    /// FAIL CLOSED and stop on the first error: if a move fails, no re-index
    /// is triggered and the error is returned (reporting how many items were
    /// restored before the failure when partial progress was made). Any file
    /// already moved before the failure stays restored on disk and is picked
    /// up by the next successful re-index or crawl. An empty `recycle_paths`
    /// is a no-op. Serialized via `trash_lock`; requires a live session. Every
    /// path is checked to lie inside the recycle bin before the first move.
    pub async fn restore_recently_deleted(
        &self,
        recycle_paths: Vec<String>,
    ) -> Result<(), CoreError> {
        if recycle_paths.is_empty() {
            return Ok(());
        }
        for path in &recycle_paths {
            synology_api::ensure_recycle_photos_path(path)?;
        }
        let asked_by = self.live_account();
        let _lock = self.trash_lock.lock().await;
        let _change = self.recycle_listing.change();
        let (transport, sid, syno_token) = self.recycle_call_context()?;
        self.ensure_account_is_still(&asked_by)?;
        self.drop_pending_local_deletes();
        let total = recycle_paths.len();
        for (restored, path) in recycle_paths.iter().enumerate() {
            if let Err(e) =
                synology_api::restore_recycle_item(&transport, &sid, syno_token.as_deref(), path)
                    .await
            {
                return Err(with_partial_progress(e, "restored", restored, total));
            }
        }
        // All moves confirmed; re-index once so Photos picks the files back up.
        synology_api::trigger_reindex(&transport, &sid, syno_token.as_deref()).await
    }

    /// EMPTY (permanent): unrecoverably deletes each of `recycle_paths` from
    /// the DSM recycle bin (File Station delete). This is the point of no
    /// return; the caller (UI) must confirm first. Stops and fails closed on
    /// the first error. An empty `recycle_paths` is a no-op. Serialized via
    /// `trash_lock`; requires a live session. Every path is checked to lie
    /// inside the recycle bin BEFORE the first delete, so one bad path in a
    /// batch deletes nothing at all.
    pub async fn empty_recently_deleted(
        &self,
        recycle_paths: Vec<String>,
    ) -> Result<(), CoreError> {
        if recycle_paths.is_empty() {
            return Ok(());
        }
        for path in &recycle_paths {
            synology_api::ensure_recycle_photos_path(path)?;
        }
        let asked_by = self.live_account();
        let _lock = self.trash_lock.lock().await;
        let _change = self.recycle_listing.change();
        let (transport, sid, syno_token) = self.recycle_call_context()?;
        self.ensure_account_is_still(&asked_by)?;
        let total = recycle_paths.len();
        for (deleted, path) in recycle_paths.iter().enumerate() {
            synology_api::delete_recycle_item(&transport, &sid, syno_token.as_deref(), path)
                .await
                .map_err(|e| with_partial_progress(e, "permanently deleted", deleted, total))?;
        }
        Ok(())
    }

    /// Fetches a thumbnail for one recycled file (by its recycle path) for the
    /// Recently Deleted grid. Returns the raw image bytes; `size` is passed
    /// through to File Station's own scale keyword. A JSON error from the NAS
    /// maps to a `CoreError` (never returned as bogus image bytes), which the
    /// UI can treat as "show a placeholder". Requires a live session.
    pub async fn recycle_thumbnail(
        &self,
        recycle_path: String,
        size: String,
    ) -> Result<Vec<u8>, CoreError> {
        let (transport, sid, syno_token) = self.recycle_call_context()?;
        synology_api::recycle_thumbnail(
            &transport,
            &sid,
            syno_token.as_deref(),
            &recycle_path,
            &size,
        )
        .await
    }
}

/// Maps a `ThumbnailSize` to its stable path-tag string. No injection
/// surface: values come from a closed enum, never from NAS-supplied data.
fn size_tag(size: ThumbnailSize) -> &'static str {
    match size {
        ThumbnailSize::Sm => "sm",
        ThumbnailSize::M => "m",
        ThumbnailSize::Xl => "xl",
        ThumbnailSize::Preview => "preview",
    }
}

/// Maps a `Space` to its stable path-tag string. No injection surface: values
/// come from a closed enum, never from NAS-supplied data.
fn space_tag(space: Space) -> &'static str {
    match space {
        Space::Personal => "personal",
        Space::Shared => "shared",
    }
}

/// Hashes a composite cache key (any number of string parts, e.g. `space`,
/// `asset_id`, `size`, `cache_key`) into a fixed-length hex digest suitable
/// for use as a filename.
///
/// This is the sole defense against path traversal in the disk cache: none
/// of the input parts (in particular the NAS-supplied `cache_key`, which is
/// otherwise unsanitized) ever appear literally in the resulting path. A `/`,
/// a `..` segment, or an absurdly long value in any part changes the digest
/// but can never itself reach the filesystem, because the digest is always
/// exactly 16 lowercase hex characters. Two composite keys that differ in any
/// part hash to different digests (barring a hash collision), which
/// preserves the existing cache invalidation property: a changed `cache_key`
/// still produces a different cache path and is always treated as a miss.
///
/// Uses `std::collections::hash_map::DefaultHasher`, which is fine here: this
/// is a cache filename, not a cryptographic or adversarial-collision
/// context, and the parts are delimited (hashed one at a time with a
/// separator) so distinct part boundaries can't be confused with each other.
fn cache_digest(parts: &[&str]) -> String {
    use std::collections::hash_map::DefaultHasher;
    use std::hash::{Hash, Hasher};
    let mut hasher = DefaultHasher::new();
    for part in parts {
        part.hash(&mut hasher);
        0u8.hash(&mut hasher); // separator so ("ab","c") != ("a","bc")
    }
    format!("{:016x}", hasher.finish())
}

/// Whether a rename failed because another handle holds the target open:
/// 5 is ERROR_ACCESS_DENIED (what replacing an open file reports) and 32 is
/// ERROR_SHARING_VIOLATION.
#[cfg(windows)]
fn is_file_in_use(error: &std::io::Error) -> bool {
    matches!(error.raw_os_error(), Some(5 | 32))
}

/// True when `path` is a regular file (never a link) with the same bytes as
/// `other`. Reads piece by piece, because a video can be large.
#[cfg(windows)]
fn same_content(path: &std::path::Path, other: &std::path::Path) -> bool {
    use std::io::{BufRead, BufReader};
    let same = || -> std::io::Result<bool> {
        let (a, b) = (std::fs::symlink_metadata(path)?, std::fs::metadata(other)?);
        if !a.is_file() || a.len() != b.len() {
            return Ok(false);
        }
        let mut a = BufReader::new(std::fs::File::open(path)?);
        let mut b = BufReader::new(std::fs::File::open(other)?);
        loop {
            let (x, y) = (a.fill_buf()?, b.fill_buf()?);
            let n = x.len().min(y.len());
            if n == 0 {
                return Ok(x.len() == y.len());
            }
            if x[..n] != y[..n] {
                return Ok(false);
            }
            a.consume(n);
            b.consume(n);
        }
    };
    same().unwrap_or(false)
}

/// Removes the cache directory `dir`. On Windows a file that is open in a
/// viewer cannot be deleted and `remove_dir_all` stops there, so the other
/// files of the signed out account are then removed one by one. An error means
/// that something is left.
fn clear_cache_dir(dir: &std::path::Path) -> std::io::Result<()> {
    let mut removed = Ok(());
    // A thumbnail that arrives right now can put a file into the folder while
    // it is being removed, so that is tried again.
    for _ in 0..3 {
        removed = match std::fs::remove_dir_all(dir) {
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(()),
            other => other,
        };
        if removed.is_ok() {
            break;
        }
        #[cfg(windows)]
        for entry in std::fs::read_dir(dir).into_iter().flatten().flatten() {
            let _ = std::fs::remove_file(entry.path());
        }
    }
    removed
}

fn storage_err(e: std::io::Error) -> CoreError {
    CoreError::Storage {
        message: e.to_string(),
    }
}

/// A new file in a cache dir under a temporary name. `persist` gives it its
/// final name; dropped before that (an error, a cancelled call), it is removed.
///
/// A rename within one directory is atomic, so a reader of the final name sees
/// the complete old file or the complete new one. The temporary name is always
/// new (`create_new`), and the rename replaces a symlink at the final name
/// instead of writing through it.
struct CacheFile {
    /// `None` only once it is closed.
    file: Option<std::fs::File>,
    tmp_path: std::path::PathBuf,
}

impl CacheFile {
    fn create(dir: &std::path::Path) -> Result<Self, CoreError> {
        std::fs::create_dir_all(dir).map_err(storage_err)?;
        // The clock alone is not unique: concurrent writers in one process read
        // the same tick and collided on `create_new`. A process wide counter
        // makes every name in this process distinct; the pid separates processes
        // and the clock separates runs of a reused pid.
        static TEMP_SEQ: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);
        let seq = TEMP_SEQ.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
        let tmp_path = dir.join(format!(
            "{}{}-{}-{seq}",
            temp_sweep::PARTIAL_PREFIX,
            std::process::id(),
            cache_digest(&[&std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap_or_default()
                .as_nanos()
                .to_string()])
        ));
        let file = std::fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .open(&tmp_path)
            .map_err(storage_err)?;
        Ok(CacheFile {
            file: Some(file),
            tmp_path,
        })
    }

    /// A new cache file with `bytes` in it.
    fn holding(dir: &std::path::Path, bytes: &[u8]) -> Result<Self, CoreError> {
        use std::io::Write;
        let mut target = CacheFile::create(dir)?;
        target.file().write_all(bytes).map_err(storage_err)?;
        Ok(target)
    }

    fn file(&mut self) -> &mut std::fs::File {
        self.file.as_mut().expect("open until persist")
    }

    fn persist(mut self, final_path: &std::path::Path) -> Result<(), CoreError> {
        self.file().sync_all().map_err(storage_err)?;
        drop(self.file.take());
        let Err(e) = std::fs::rename(&self.tmp_path, final_path) else {
            return Ok(());
        };
        // Windows refuses to replace a file another reader holds open (a video
        // that is playing, an image being decoded). When that file already holds
        // exactly these bytes there is nothing to write, so use it. The contents
        // are compared because an equal name and size do not prove an equal file.
        #[cfg(windows)]
        if is_file_in_use(&e) && same_content(final_path, &self.tmp_path) {
            return Ok(());
        }
        Err(storage_err(e))
    }
}

impl Drop for CacheFile {
    /// After a successful `persist` the temporary name no longer exists.
    fn drop(&mut self) {
        drop(self.file.take());
        let _ = std::fs::remove_file(&self.tmp_path);
    }
}

/// Adds "{verb} {done} of {total} item(s) before failing" to `e` when a batch
/// stopped part way, KEEPING its variant so the UI still reacts to the kind
/// (an Auth failure sends the user to sign in, a Network one can be retried).
/// Variants without a text field (`OtpRequired`, `WriteRefused`) cannot carry
/// the count and are returned unchanged; `CapabilityUnavailable` names an API
/// and is left alone too. `done == 0` is returned unchanged.
fn with_partial_progress(e: CoreError, verb: &str, done: usize, total: usize) -> CoreError {
    if done == 0 {
        return e;
    }
    let note =
        |message: String| format!("{verb} {done} of {total} item(s) before failing: {message}");
    match e {
        CoreError::Auth { message } => CoreError::Auth {
            message: note(message),
        },
        CoreError::Network { message } => CoreError::Network {
            message: note(message),
        },
        CoreError::Decode { message } => CoreError::Decode {
            message: note(message),
        },
        CoreError::UnexpectedResponse { message } => CoreError::UnexpectedResponse {
            message: note(message),
        },
        CoreError::Storage { message } => CoreError::Storage {
            message: note(message),
        },
        other @ (CoreError::OtpRequired
        | CoreError::WriteRefused
        | CoreError::CapabilityUnavailable { .. }) => other,
    }
}

/// The identity the local index is bound to: the normalized base URL plus
/// the username, both lowercased (DSM user names ignore case).
fn account_identity(transport: &Transport, username: &str) -> String {
    format!(
        "{}|{}",
        transport.base_url().to_ascii_lowercase(),
        username.to_lowercase()
    )
}

/// The most photos in one request of a change to many photos.
const WRITE_BATCH: usize = 500;

/// How long a sign in to another account waits for the sync of the previous one.
const BUSY_WAIT: std::time::Duration =
    std::time::Duration::from_secs(if cfg!(test) { 1 } else { 15 });

/// Present in the database folder while a sign out still has to clear the index.
const CLEAR_MARKER: &str = "index-clear-due";

/// The `store` mutex holds `None` while a crawl/reconcile has taken the
/// `Store` out to run on its blocking thread. Reads use the second connection
/// then (`read_index`). A second sync, or a sign in to another account, gets
/// this clear, fail-closed error.
fn store_busy_err() -> CoreError {
    CoreError::Storage {
        message: "store busy: a crawl or reconcile is in progress".into(),
    }
}

impl PhotosCore {
    /// Runs a local read. While a sync has the store out it goes to the second
    /// connection and sees what the sync has committed so far, so the grid
    /// stays usable during a long crawl. The store guard is held for the read,
    /// so the sync's hand back waits for it and no read sees a half done switch
    /// of the account.
    fn read_index<T>(
        &self,
        read: impl FnOnce(&Store) -> Result<T, CoreError>,
    ) -> Result<T, CoreError> {
        let guard = self.store.lock().expect("store mutex poisoned");
        match guard.as_ref() {
            Some(store) => {
                self.apply_pending_local_deletes(store, true);
                read(store)
            }
            None => read(&self.reader.lock().expect("reader mutex poisoned")),
        }
    }

    /// Waits until the index can belong to `identity`: at once when no sync is
    /// running or the index is already this account's, otherwise until the sync
    /// of the previous account ends. Called before a sign in spends a one time
    /// code. A sync whose session was signed out fails at its next page, so the
    /// wait is short; after `BUSY_WAIT` it gives up with store busy.
    async fn wait_for_index(&self, identity: &str) -> Result<(), CoreError> {
        let start = std::time::Instant::now();
        loop {
            if self.store.lock().expect("store mutex poisoned").is_some()
                || self.reads_index_of(identity)?
            {
                return Ok(());
            }
            if start.elapsed() >= BUSY_WAIT {
                return Err(store_busy_err());
            }
            tokio::time::sleep(std::time::Duration::from_millis(50)).await;
        }
    }

    /// Whether the index is `identity`'s and stays so. One that a sign out
    /// still has to clear is nobody's.
    fn reads_index_of(&self, identity: &str) -> Result<bool, CoreError> {
        if self.index_clear_due.load(Ordering::SeqCst) {
            return Ok(false);
        }
        let reader = self.reader.lock().expect("reader mutex poisoned");
        Ok(reader.account_identity()?.as_deref() == Some(identity))
    }

    /// Builds an `ApiPageSource` bound to the currently live session for
    /// `space`, pinning the browse-item API version from the cached
    /// capability set (falling back to `1` if capabilities were never
    /// probed). Locks `live` only long enough to clone what is needed; the
    /// guard is dropped before returning, well before any caller `.await`s
    /// the resulting source's `list_items`.
    fn page_source_for(&self, _space: Space) -> Result<ApiPageSource, CoreError> {
        let guard = self.live.lock().expect("live mutex poisoned");
        let live = guard.as_ref().ok_or(CoreError::Auth {
            message: "not logged in".into(),
        })?;
        // Browse.Item list must be version 2 or higher: the enriched
        // ITEM_ADDITIONAL (exif/description/rating/video_meta) is rejected with
        // error 120 at version 1 (verified against the real NAS).
        let version = synology_api::pin_version(&live.capabilities, "SYNO.Foto.Browse.Item", 2)
            .or_else(|_| {
                synology_api::pin_version(&live.capabilities, "SYNO.FotoTeam.Browse.Item", 2)
            })
            .unwrap_or(2);
        Ok(ApiPageSource {
            transport: Transport::new(&live.connection)?,
            sid: live.session.sid.clone(),
            version,
            syno_token: live.session.syno_token.clone(),
            account: live.account.clone(),
            signed_out: self.index_clear_due.clone(),
        })
    }

    /// The crawl body of `crawl_space`, split out so a test can hand it a
    /// source built from an earlier session.
    async fn crawl_with_source(
        &self,
        space: Space,
        source: ApiPageSource,
        observer: Box<dyn FfiCrawlObserver>,
    ) -> Result<CrawlProgress, CoreError> {
        let account = source.account.clone();
        let sink = ObserverSink { observer };
        self.run_with_store(account, move |store| {
            Box::pin(async move {
                let crawler = Crawler::new(store, &source, 200);
                crawler.crawl_space(space, &sink).await
            })
        })
        .await
    }

    /// The reconcile body of `reconcile_delta`, split out for the same
    /// reason as `crawl_with_source`.
    async fn reconcile_with_source(
        &self,
        space: Space,
        source: ApiPageSource,
    ) -> Result<CrawlProgress, CoreError> {
        let account = source.account.clone();
        self.run_with_store(account, move |store| {
            Box::pin(async move {
                let reconciler = DeltaReconciler::new(store, &source, 200);
                reconciler.reconcile(space).await
            })
        })
        .await
    }

    /// Builds the `(transport, sid, version, syno_token)` tuple every
    /// discovery-browse facade method (`fetch_people`/`fetch_places`/
    /// `fetch_subjects`/`fetch_tags`/`fetch_assets_for`) needs, pinning
    /// `api`'s version from the cached capability set the same way
    /// `page_source_for` does for `SYNO.Foto.Browse.Item`. Falls back to `1`
    /// if `api` was never probed (matching `page_source_for`'s own
    /// fallback) rather than failing closed on a capability-probe gap alone;
    /// a genuinely absent/removed API still surfaces as whatever error the
    /// request itself returns.
    ///
    /// Locks `live` only long enough to clone what is needed; the guard is
    /// dropped before returning, well before any caller `.await`s the
    /// resulting transport's network call, same discipline as
    /// `page_source_for`/`thumbnail`/`download_original`.
    fn discovery_call_context(
        &self,
        api: &str,
    ) -> Result<(Transport, String, u32, Option<String>), CoreError> {
        let guard = self.live.lock().expect("live mutex poisoned");
        let live = guard.as_ref().ok_or(CoreError::Auth {
            message: "not logged in".into(),
        })?;
        // Browse.Item list carries the enriched ITEM_ADDITIONAL, which needs
        // version 2 or higher (version 1 answers error 120). The discovery
        // collection APIs (Person/Geocoding/Concept/GeneralTag/Album) and
        // Search.Search keep version 1, matching their shipped, verified path.
        let desired = if api.ends_with(".Browse.Item") { 2 } else { 1 };
        let version =
            synology_api::pin_version(&live.capabilities, api, desired).unwrap_or(desired);
        Ok((
            Transport::new(&live.connection)?,
            live.session.sid.clone(),
            version,
            live.session.syno_token.clone(),
        ))
    }

    /// Same as `discovery_call_context`, but lets the caller pin a specific
    /// `desired` version (the album write calls want v1, the item delete and
    /// the favorites filter want v7). Clamps into the advertised window when `api` is known,
    /// falling back to `desired` when the capability probe never saw `api`
    /// (matching `discovery_call_context`'s own fallback). Locks `live` only
    /// long enough to clone what is needed; the guard is dropped before the
    /// caller `.await`s the write, same discipline as every other context
    /// builder here.
    fn write_call_context(
        &self,
        api: &str,
        desired: u32,
    ) -> Result<(Transport, String, u32, Option<String>), CoreError> {
        let guard = self.live.lock().expect("live mutex poisoned");
        let live = guard.as_ref().ok_or(CoreError::Auth {
            message: "not logged in".into(),
        })?;
        let version =
            synology_api::pin_version(&live.capabilities, api, desired).unwrap_or(desired);
        Ok((
            Transport::new(&live.connection)?,
            live.session.sid.clone(),
            version,
            live.session.syno_token.clone(),
        ))
    }

    /// Builds the `(transport, sid, syno_token)` triple the recycle-bin
    /// (File Station) facade methods need. Unlike `write_call_context`, there
    /// is no capability-pinned API version to resolve: the File Station calls
    /// carry their own fixed versions inside `synology_api::recycle`, so this
    /// only needs the session basics. Same lock discipline as every other
    /// context builder: `live` is locked just long enough to clone what is
    /// needed and dropped before the caller `.await`s the network call.
    fn recycle_call_context(&self) -> Result<(Transport, String, Option<String>), CoreError> {
        let guard = self.live.lock().expect("live mutex poisoned");
        let live = guard.as_ref().ok_or(CoreError::Auth {
            message: "not logged in".into(),
        })?;
        Ok((
            Transport::new(&live.connection)?,
            live.session.sid.clone(),
            live.session.syno_token.clone(),
        ))
    }

    /// Ties the local index to the account being signed in to: the
    /// normalized base URL plus the username, both lowercased (DSM user
    /// names ignore case). An index of another account, or of nobody knows
    /// whom, is cleared first exactly as by a sign out: the rows, the crawl
    /// barrier (so the next crawl starts fresh), the thumbnail and original
    /// caches, because `cache_key` values from another NAS can collide, and the
    /// queued local row removals, because asset ids are per NAS. While
    /// a crawl holds the store it only accepts the account the index already
    /// belongs to, and else fails closed with store busy, before any `Live` is
    /// set.
    fn bind_index_to_account(
        &self,
        transport: &Transport,
        username: &str,
    ) -> Result<String, CoreError> {
        let identity = account_identity(transport, username);
        let guard = self.store.lock().expect("store mutex poisoned");
        match guard.as_ref() {
            Some(store) => {
                if self.index_clear_due.load(Ordering::SeqCst)
                    || store.account_identity()?.as_deref() != Some(identity.as_str())
                {
                    // First the session of the previous account, so that a
                    // download of it that ends now is not kept (see
                    // `keep_in_cache`).
                    *self.live.lock().expect("live mutex poisoned") = None;
                    self.recycle_listing.forget();
                    self.clear_index_in(Some(store))?;
                }
                store.bind_account(&identity)?;
            }
            // A sync is running. Its store cannot change accounts, so an
            // index that is already this account's stays that way.
            None if self.reads_index_of(&identity)? => {}
            None => return Err(store_busy_err()),
        }
        Ok(identity)
    }

    /// Clears the index for a sign out, or leaves that to `return_store` while
    /// a sync has the store.
    fn clear_index(&self) -> Result<(), CoreError> {
        self.clear_index_in(self.store.lock().expect("store mutex poisoned").as_ref())
    }

    /// `clear_index` for a caller that holds the `store` guard. The queued row
    /// removals go with it: asset ids are per NAS, so one must never reach the
    /// next account's index.
    fn clear_index_in(&self, store: Option<&Store>) -> Result<(), CoreError> {
        self.pending_local_deletes
            .lock()
            .expect("pending deletes mutex poisoned")
            .clear();
        self.index_clear_due.store(true, Ordering::SeqCst);
        // First, so that a crash in between does not forget it.
        let marked = std::fs::write(&self.clear_marker, b"").map_err(storage_err);
        match store {
            Some(store) => self.finish_index_clear(store),
            None => marked,
        }
    }

    /// The clear itself. The caller holds the `store` guard. After a failure it
    /// stays due, also across a restart.
    fn finish_index_clear(&self, store: &Store) -> Result<(), CoreError> {
        // The caches are part of it: once the marker is gone, nothing tells the
        // next start whose files they are. Nobody is signed in yet, because a
        // sign in waits for this.
        let caches = self.clear_account_caches();
        if let Err(e) = store.clear_account().and(caches) {
            tracing::warn!("the local index could not be cleared: {e}");
            return Err(e);
        }
        let _ = std::fs::remove_file(&self.clear_marker);
        self.index_clear_due.store(false, Ordering::SeqCst);
        Ok(())
    }

    /// Empties the per-account file caches under `cache_dir`: thumbnails and
    /// downloaded originals. Local files only; a missing dir is fine. One that
    /// cannot be emptied does not keep the other from being emptied.
    fn clear_account_caches(&self) -> Result<(), CoreError> {
        let [thumbs, originals] = [THUMBS_DIR, ORIGINALS_DIR]
            .map(|name| clear_cache_dir(&std::path::Path::new(&self.cache_dir).join(name)));
        thumbs.and(originals).map_err(|e| CoreError::Storage {
            message: format!("downloaded photos of the previous account could not be removed: {e}"),
        })
    }

    /// Gives a downloaded file its name in the cache, unless `account`, which
    /// asked for it, was signed out meanwhile: its cache is already cleared.
    /// `live` stays locked for the rename. A sign out drops the session before
    /// it clears, so the file is either refused here or cleared there.
    fn keep_in_cache(
        &self,
        mut file: CacheFile,
        path: &std::path::Path,
        account: &str,
    ) -> Result<(), CoreError> {
        // The slow part, before the lock.
        file.file().sync_all().map_err(storage_err)?;
        let live = self.live.lock().expect("live mutex poisoned");
        if live.as_ref().map(|live| live.account.as_str()) != Some(account) {
            return Err(CoreError::Storage {
                message: "the account was signed out during the download".into(),
            });
        }
        file.persist(path)
    }

    /// Puts the `Store` back after `run_with_store`, first applying every
    /// local row removal `delete_assets` queued while it was out. Done under
    /// the store guard, which `delete_assets` also takes before it queues,
    /// so no removal can be queued after the drain and then be missed. A
    /// removal that fails stays queued for the next hand back; the rows it
    /// names are already gone from the NAS, so the next reconcile drops them
    /// either way.
    ///
    /// After a sign out during the sync the whole index is cleared instead.
    fn return_store(&self, store: Store) {
        let mut guard = self.store.lock().expect("store mutex poisoned");
        if self.index_clear_due.load(Ordering::SeqCst) {
            // A failure is logged and repeated by the next sign in or start.
            let _ = self.finish_index_clear(&store);
        }
        self.apply_pending_local_deletes(&store, false);
        *guard = Some(store);
    }

    /// Applies every queued local row removal to `store`; one that fails
    /// stays queued. The caller holds the `store` guard (lock order: `store`,
    /// then `pending_local_deletes`), so `return_store`, the grid reads and
    /// `delete_assets` all drain the queue the moment they find the store
    /// (VC-3), not only when a sync hands it back.
    ///
    /// `from_read` is set by the grid reads: after a drain that left
    /// something queued (a full disk, a read only database), reads stop
    /// retrying until a store hand back or a delete tries again, so a
    /// failing removal is not redone on every scroll.
    fn apply_pending_local_deletes(&self, store: &Store, from_read: bool) {
        let mut pending = self
            .pending_local_deletes
            .lock()
            .expect("pending deletes mutex poisoned");
        if pending.is_empty() || (from_read && self.pending_drain_failed.load(Ordering::Relaxed)) {
            return;
        }
        pending.retain(|(space, ids)| store.delete_assets(*space, ids).is_err());
        self.pending_drain_failed
            .store(!pending.is_empty(), Ordering::Relaxed);
    }

    /// The `account_identity` of the live session, if any.
    fn live_account(&self) -> Option<String> {
        self.live
            .lock()
            .expect("live mutex poisoned")
            .as_ref()
            .map(|live| live.account.clone())
    }

    /// For a call that waited for `trash_lock`: its ids and paths belong to the
    /// account that was signed in when it was made. Another one has other
    /// photos under them. Call it once the session to use has been read.
    fn ensure_account_is_still(&self, asked_by: &Option<String>) -> Result<(), CoreError> {
        if self.live_account() == *asked_by {
            return Ok(());
        }
        Err(CoreError::Auth {
            message: "the account changed before this could start, so nothing was done".into(),
        })
    }

    /// Before a restore: apply the queued local removals if the store is
    /// here, then drop whatever is left. A restored photo may come back
    /// under an id that is still queued, and a queued id is never sent to
    /// the NAS again, so a later delete of it would report success without
    /// deleting anything. Dropped entries only leave rows the next reconcile
    /// removes.
    fn drop_pending_local_deletes(&self) {
        let guard = self.store.lock().expect("store mutex poisoned");
        if let Some(store) = guard.as_ref() {
            self.apply_pending_local_deletes(store, false);
        }
        self.pending_local_deletes
            .lock()
            .expect("pending deletes mutex poisoned")
            .clear();
    }

    /// Runs `work` (the sync-engine crawl or reconcile call) against an
    /// owned `Store` without ever holding the `store` mutex guard across an
    /// `.await`.
    ///
    /// `Store` wraps a `RefCell`-based rusqlite statement cache and so is
    /// not `Sync`, which means `&Store` is not `Send`. uniffi's
    /// `async_runtime = "tokio"` export requires every exported `async fn`
    /// to return a `Send` future, so a `Crawler`/`DeltaReconciler` borrowing
    /// `&Store` can never be held live across the `.await` inside that
    /// future - the compiler rejects it outright (confirmed while building
    /// this: holding a locked `&Store` across `crawler.crawl_space(..).await`
    /// fails with "future cannot be sent between threads safely" regardless
    /// of which mutex type guards it).
    ///
    /// The fix is to never let a `Store` borrow cross the outer async
    /// boundary at all: the `store` mutex is locked just long enough to
    /// `take()` the owned `Store` out (`Option<Store>` swap), the guard is
    /// dropped immediately, and the owned `Store` moves onto a dedicated
    /// blocking thread via `spawn_blocking`. There, `Handle::block_on` drives
    /// `work`'s future to completion synchronously - this is the documented,
    /// supported way to run async code from a blocking-pool thread, and it
    /// keeps the whole crawl (including its internal network awaits) on one
    /// thread so `&Store` never needs to be `Send`.
    ///
    /// Guarantee: after this function returns, `self.store` holds `Some` again,
    /// no matter how `work` finished, success, a normal `Err`, or a panic inside
    /// `work` itself. The blocking closure runs `work` behind `catch_unwind` and
    /// always hands the `Store` back in its return tuple, even when `work`
    /// panicked; a caught panic is converted into a `CoreError::Storage` here
    /// rather than being allowed to drop the `Store` on the panicking thread.
    /// So a panicking crawl surfaces as an ordinary error to the caller and
    /// the core stays usable for every call afterward - it never permanently
    /// bricks the store. The mutex is locked twice, once for the initial
    /// take and once for the final swap-back, never across an `.await`.
    ///
    /// ACCOUNT CHECK: `account` is the identity of the session the work's
    /// pages come from. It is compared with the index's recorded identity
    /// under the same store lock that takes the store out, and a mismatch
    /// fails with `Storage` before anything is written. Once taken, the store
    /// stays out for the whole run, so no sign in can rebind it meanwhile
    /// (`bind_index_to_account` fails with store busy). Together this closes
    /// the window between a sign in's bind and its `Live` swap: a crawl whose
    /// source was built from the previous session is refused.
    async fn run_with_store<F>(&self, account: String, work: F) -> Result<CrawlProgress, CoreError>
    where
        F: for<'a> FnOnce(
                &'a Store,
            ) -> std::pin::Pin<
                Box<dyn std::future::Future<Output = Result<CrawlProgress, CoreError>> + 'a>,
            > + Send
            + 'static,
    {
        let store = {
            let mut guard = self.store.lock().expect("store mutex poisoned");
            let bound = guard
                .as_ref()
                .ok_or_else(store_busy_err)?
                .account_identity()?;
            if self.index_clear_due.load(Ordering::SeqCst)
                || bound.as_deref() != Some(account.as_str())
            {
                return Err(CoreError::Storage {
                    message: "the signed in account changed before this sync could start; \
                              nothing was written, sync again"
                        .into(),
                });
            }
            guard.take().ok_or_else(store_busy_err)?
        };

        let handle = tokio::runtime::Handle::current();
        let join = tokio::task::spawn_blocking(move || {
            // `store` stays owned in this outer scope for the whole call, so
            // it survives regardless of what happens inside `catch_unwind`.
            // Only a *reference* to it is captured by the inner closure, so
            // a panic there unwinds up to `catch_unwind` and stops - it never
            // drops `store` itself, because `store` was never moved into the
            // unwinding frame. We are only ever handing back a plain owned
            // value afterward, never inspecting any broken invariant of
            // shared state left behind by the panic, so asserting
            // unwind-safety on the borrow is sound even though `Store`
            // doesn't implement `UnwindSafe` itself (its `RefCell`-backed
            // statement cache is what disqualifies it).
            let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
                handle.block_on(work(&store))
            }))
            .unwrap_or_else(|panic| {
                let message = panic
                    .downcast_ref::<&str>()
                    .map(|s| s.to_string())
                    .or_else(|| panic.downcast_ref::<String>().cloned())
                    .unwrap_or_else(|| "non-string panic payload".to_string());
                Err(CoreError::Storage {
                    message: format!("crawl/reconcile task panicked: {message}"),
                })
            });
            (store, result)
        })
        .await;

        match join {
            Ok((store, result)) => {
                self.return_store(store);
                result
            }
            // A panic inside `work` is already caught above and folded into
            // `result` alongside the recovered `Store`, so this arm is only
            // reached by a `JoinError` the blocking task itself never ran to
            // completion for (e.g. the runtime shutting down under it). The
            // `Store` was moved into that still-unresolved task and cannot be
            // recovered here; `store` stays `None` in this one remaining
            // case, which fails closed via `store_busy_err` on later calls.
            Err(e) => Err(CoreError::Storage {
                message: format!("crawl/reconcile task failed to join: {e}"),
            }),
        }
    }
}

#[cfg(test)]
mod tests {
    #[test]
    fn core_version_matches_cargo_pkg_version() {
        assert_eq!(crate::core_version(), env!("CARGO_PKG_VERSION"));
        assert_eq!(crate::core_version(), "0.1.0");
    }
}

#[cfg(test)]
mod core_tests {
    use super::*;

    fn write_cache_file_atomically(
        dir: &std::path::Path,
        final_path: &std::path::Path,
        bytes: &[u8],
    ) -> Result<(), CoreError> {
        CacheFile::holding(dir, bytes)?.persist(final_path)
    }

    /// R2-11: on Windows a file held open without delete sharing cannot be
    /// replaced. The same content is a hit; different content is an error.
    #[cfg(windows)]
    #[test]
    fn a_cache_write_over_a_file_in_use_is_a_hit_only_for_the_same_content() {
        use std::os::windows::fs::OpenOptionsExt;
        let dir = std::env::temp_dir().join(format!("photoscore-in-use-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        let target = dir.join("video");
        write_cache_file_atomically(&dir, &target, b"frames").unwrap();
        const FILE_SHARE_READ: u32 = 1;
        let player = std::fs::OpenOptions::new()
            .read(true)
            .share_mode(FILE_SHARE_READ)
            .open(&target)
            .unwrap();

        write_cache_file_atomically(&dir, &target, b"frames").expect("the open file is reused");
        for other in [b"other content".as_slice(), b"FRAMES"] {
            assert!(
                matches!(
                    write_cache_file_atomically(&dir, &target, other),
                    Err(CoreError::Storage { .. })
                ),
                "other content must fail, also at the same size"
            );
        }
        let left: Vec<_> = std::fs::read_dir(&dir).unwrap().collect();
        assert_eq!(left.len(), 1, "no temp file is left behind");
        drop(player);
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// A file open in a viewer cannot be deleted on Windows. Clearing the
    /// caches on sign out must still remove every other file.
    #[cfg(windows)]
    #[test]
    fn clearing_a_cache_removes_the_rest_when_one_file_is_in_use() {
        use std::os::windows::fs::OpenOptionsExt;
        let dir = std::env::temp_dir().join(format!("photoscore-clear-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        for name in ["a", "b", "c"] {
            std::fs::write(dir.join(name), name).unwrap();
        }
        const FILE_SHARE_READ: u32 = 1;
        let viewer = std::fs::OpenOptions::new()
            .read(true)
            .share_mode(FILE_SHARE_READ)
            .open(dir.join("a"))
            .unwrap();

        assert!(clear_cache_dir(&dir).is_err(), "says that one is left");
        let left: Vec<_> = std::fs::read_dir(&dir)
            .unwrap()
            .map(|e| e.unwrap().file_name())
            .collect();
        assert_eq!(left, ["a"]);
        drop(viewer);
        clear_cache_dir(&dir).expect("the viewer is closed");
        assert!(!dir.exists());
    }

    /// Concurrent atomic writes (the grid fetches many thumbnails at once)
    /// must never pick the same temp name: a collision makes `create_new`
    /// fail and a thumbnail fails to load.
    #[test]
    fn concurrent_atomic_cache_writes_never_collide_on_the_temp_name() {
        let dir = std::env::temp_dir().join(format!("photoscore-atomic-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let barrier = Arc::new(std::sync::Barrier::new(256));
        let handles: Vec<_> = (0..256)
            .map(|i| {
                let dir = dir.clone();
                let barrier = barrier.clone();
                std::thread::spawn(move || {
                    barrier.wait();
                    write_cache_file_atomically(&dir, &dir.join(format!("f{i}")), b"x")
                })
            })
            .collect();
        let errors: Vec<_> = handles
            .into_iter()
            .filter_map(|h| h.join().unwrap().err())
            .collect();
        let _ = std::fs::remove_dir_all(&dir);
        assert!(
            errors.is_empty(),
            "{} of 256 writes failed: {:?}",
            errors.len(),
            errors.first()
        );
    }

    #[test]
    fn new_opens_store() {
        let dir = std::env::temp_dir().join(format!("photoscore-new-{}", std::process::id()));
        let db = dir.join("db");
        let cache = dir.join("cache");
        std::fs::create_dir_all(&db).unwrap();
        std::fs::create_dir_all(&cache).unwrap();
        let _core = PhotosCore::new(db.to_string_lossy().into(), cache.to_string_lossy().into())
            .expect("core opens");
    }

    fn core_at(label: &str) -> Arc<PhotosCore> {
        let dir = std::env::temp_dir().join(format!("photoscore-{}-{}", label, std::process::id()));
        std::fs::create_dir_all(dir.join("db")).unwrap();
        std::fs::create_dir_all(dir.join("cache")).unwrap();
        PhotosCore::new(
            dir.join("db").to_string_lossy().into(),
            dir.join("cache").to_string_lossy().into(),
        )
        .expect("core opens")
    }

    #[tokio::test]
    async fn login_stores_live_session() {
        let mut server = mockito::Server::new_async().await;
        let _m = server
            .mock("POST", "/webapi/entry.cgi")
            .match_body(mockito::Matcher::Any)
            .with_status(200)
            .with_body(r#"{"success":true,"data":{"sid":"SID-CORE","synotoken":"TK"}}"#)
            .create_async()
            .await;
        let core = core_at("login");
        let conn = Connection {
            host: server.url(),
            verify_tls: true,
            pinned_cert_der: None,
            allow_untrusted_tls: false,
        };
        let session = core
            .login(
                conn,
                "photouser".into(),
                "pw".into(),
                Some("123456".into()),
                None,
            )
            .await
            .expect("login ok");
        assert_eq!(session.sid, "SID-CORE");

        // The session is now held in `live`, so a second login (or any
        // authed call) would reuse it rather than starting from None.
        let guard = core.live.lock().unwrap();
        assert!(guard.is_some(), "login must populate Live");
        assert_eq!(guard.as_ref().unwrap().session.sid, "SID-CORE");
    }

    #[tokio::test]
    async fn login_without_otp_when_required_surfaces_otp_required() {
        let mut server = mockito::Server::new_async().await;
        let _m = server
            .mock("POST", "/webapi/entry.cgi")
            .match_body(mockito::Matcher::Any)
            .with_status(200)
            .with_body(r#"{"success":false,"error":{"code":403}}"#)
            .create_async()
            .await;
        let core = core_at("login-otp");
        let conn = Connection {
            host: server.url(),
            verify_tls: true,
            pinned_cert_der: None,
            allow_untrusted_tls: false,
        };
        let err = core
            .login(conn, "photouser".into(), "pw".into(), None, None)
            .await
            .unwrap_err();
        assert!(matches!(err, CoreError::OtpRequired), "got {err:?}");

        // A failed login must not leave stale Live state behind.
        let guard = core.live.lock().unwrap();
        assert!(guard.is_none(), "failed login must not populate Live");
    }

    #[tokio::test]
    async fn restore_session_with_valid_probe_populates_live() {
        let mut server = mockito::Server::new_async().await;
        let _m = server
            .mock("GET", "/webapi/query.cgi")
            .match_query(mockito::Matcher::Any)
            .with_status(200)
            .with_body(r#"{"success":true,"data":{}}"#)
            .create_async()
            .await;
        let authed = mock_authed_list(
            &mut server,
            "SID-RESTORE",
            r#"{"success":true,"data":{"list":[]}}"#,
        )
        .await;
        let core = core_at("restore-valid");
        let conn = Connection {
            host: server.url(),
            verify_tls: true,
            pinned_cert_der: None,
            allow_untrusted_tls: false,
        };
        let session = Session {
            sid: "SID-RESTORE".into(),
            syno_token: None,
            username: "photouser".into(),
            device_did: None,
        };
        let state = core
            .restore_session(conn, session)
            .await
            .expect("restore ok");
        assert!(matches!(state, SessionState::Valid), "got {state:?}");
        assert!(core.live.lock().unwrap().is_some());
        authed.assert_async().await;
    }

    /// An authenticated one item Browse.Item list carrying `sid`, the call
    /// `restore_session` uses to prove the saved session is still alive.
    async fn mock_authed_list(
        server: &mut mockito::Server,
        sid: &str,
        body: &str,
    ) -> mockito::Mock {
        server
            .mock("GET", "/webapi/entry.cgi")
            .match_query(mockito::Matcher::AllOf(vec![
                mockito::Matcher::UrlEncoded("api".into(), "SYNO.Foto.Browse.Item".into()),
                mockito::Matcher::UrlEncoded("method".into(), "list".into()),
                mockito::Matcher::UrlEncoded("_sid".into(), sid.into()),
            ]))
            .with_status(200)
            .with_body(body)
            .expect(1)
            .create_async()
            .await
    }

    /// Like DSM: SYNO.API.Info answers anonymously whatever the sid, so it
    /// proves nothing about the session. The stale sid is only caught by an
    /// authenticated call, which DSM answers with error 119.
    #[tokio::test]
    async fn restore_session_with_auth_failure_reports_expired_without_error() {
        let mut server = mockito::Server::new_async().await;
        let _m = server
            .mock("GET", "/webapi/query.cgi")
            .match_query(mockito::Matcher::Any)
            .with_status(200)
            .with_body(r#"{"success":true,"data":{}}"#)
            .create_async()
            .await;
        let _authed = mock_authed_list(
            &mut server,
            "SID-STALE",
            r#"{"success":false,"error":{"code":119}}"#,
        )
        .await;
        let core = core_at("restore-expired");
        let conn = Connection {
            host: server.url(),
            verify_tls: true,
            pinned_cert_der: None,
            allow_untrusted_tls: false,
        };
        let session = Session {
            sid: "SID-STALE".into(),
            syno_token: None,
            username: "photouser".into(),
            device_did: None,
        };
        let state = core
            .restore_session(conn, session)
            .await
            .expect("restore does not error on expiry");
        assert!(matches!(state, SessionState::Expired), "got {state:?}");
        assert!(
            core.live.lock().unwrap().is_none(),
            "expired restore must not populate Live"
        );
    }

    /// A NAS that never answers the version list delays a sign in, no more. All
    /// that time the index still belongs to the account that is signed in.
    #[tokio::test]
    async fn the_version_list_can_not_hold_up_or_split_a_sign_in() {
        use std::io::{Read, Write};
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let host = format!("http://{}", listener.local_addr().unwrap());
        let (asked, probe_started) = std::sync::mpsc::channel();
        std::thread::spawn(move || {
            let mut open = Vec::new();
            for stream in listener.incoming() {
                let mut stream = stream.unwrap();
                let mut buffer = [0; 65536];
                let n = stream.read(&mut buffer).unwrap();
                if String::from_utf8_lossy(&buffer[..n]).contains("query.cgi") {
                    asked.send(()).unwrap();
                } else {
                    let body = r#"{"success":true,"data":{"sid":"SID-NEW"}}"#;
                    let head = format!(
                        "HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Length: {}\r\n\r\n",
                        body.len()
                    );
                    stream.write_all((head + body).as_bytes()).unwrap();
                }
                open.push(stream);
            }
        });
        let core = core_at("slow-version-list");
        let owner = |core: &PhotosCore| {
            let guard = core.store.lock().unwrap();
            guard.as_ref().unwrap().account_identity().unwrap()
        };
        let before = owner(&core);
        let connection = Connection {
            host,
            verify_tls: true,
            pinned_cert_der: None,
            allow_untrusted_tls: false,
        };
        let signing_in = tokio::spawn({
            let core = core.clone();
            async move {
                core.login(connection, "photouser".into(), "pw".into(), None, None)
                    .await
            }
        });
        tokio::task::spawn_blocking(move || {
            probe_started.recv_timeout(std::time::Duration::from_secs(20))
        })
        .await
        .unwrap()
        .expect("the version list is asked for");
        assert_eq!(owner(&core), before, "the index changed hands too early");
        let limit = SIGN_IN_PROBE_LIMIT * 2;
        tokio::time::timeout(limit, signing_in)
            .await
            .expect("the sign in goes on without the list")
            .unwrap()
            .expect("login ok");
        assert_ne!(owner(&core), before);
        assert!(core.live.lock().unwrap().is_some());
    }

    #[tokio::test]
    async fn sign_out_is_idempotent_without_session() {
        let core = core_at("signout-empty");
        core.sign_out()
            .await
            .expect("sign_out without a session is a no-op");
        assert!(core.live.lock().unwrap().is_none());
    }

    #[tokio::test]
    async fn probe_capabilities_after_login_caches_and_returns() {
        let mut server = mockito::Server::new_async().await;
        let _login = server
            .mock("POST", "/webapi/entry.cgi")
            .match_body(mockito::Matcher::Regex("method=login".into()))
            .with_status(200)
            .with_body(r#"{"success":true,"data":{"sid":"SID-PROBE"}}"#)
            .create_async()
            .await;
        let _info = server
            .mock("GET", "/webapi/query.cgi")
            .match_query(mockito::Matcher::Any)
            .with_status(200)
            .with_body(
                r#"{"success":true,"data":{
                    "SYNO.API.Auth":{"minVersion":1,"maxVersion":7,"path":"entry.cgi"},
                    "SYNO.Foto.Browse.Item":{"minVersion":1,"maxVersion":7,"path":"entry.cgi"},
                    "SYNO.Foto.Thumbnail":{"minVersion":1,"maxVersion":2,"path":"entry.cgi"},
                    "SYNO.FotoTeam.Browse.Item":{"minVersion":1,"maxVersion":7,"path":"entry.cgi"}
                }}"#,
            )
            .create_async()
            .await;
        let core = core_at("probe-caps");
        let conn = Connection {
            host: server.url(),
            verify_tls: true,
            pinned_cert_der: None,
            allow_untrusted_tls: false,
        };
        core.login(conn, "photouser".into(), "pw".into(), None, None)
            .await
            .expect("login ok");

        let caps = core.probe_capabilities().await.expect("probe ok");
        assert!(caps.iter().any(|c| c.name == "SYNO.Foto.Browse.Item"));
        assert!(caps
            .iter()
            .any(|c| c.name == "SYNO.Foto.Thumbnail" && c.max_version == 2));
        assert_eq!(caps.len(), 4);

        // The probe must cache the discovered set into Live.capabilities so
        // later version-pinning calls (Tasks 36/37) can read it without a
        // second round trip.
        let guard = core.live.lock().unwrap();
        let cached = &guard.as_ref().unwrap().capabilities;
        assert_eq!(cached.len(), 4);
        assert!(cached.iter().any(|c| c.name == "SYNO.API.Auth"));
    }

    #[tokio::test]
    async fn probe_capabilities_without_login_returns_auth_error() {
        let core = core_at("probe-caps-no-login");
        let err = core.probe_capabilities().await.unwrap_err();
        assert!(matches!(err, CoreError::Auth { .. }), "got {err:?}");
        assert!(core.live.lock().unwrap().is_none());
    }

    #[tokio::test]
    async fn crawl_space_persists_and_reports_complete() {
        let mut server = mockito::Server::new_async().await;
        let _login = server
            .mock("POST", "/webapi/entry.cgi")
            .match_body(mockito::Matcher::Regex("method=login".into()))
            .with_status(200)
            .with_body(r#"{"success":true,"data":{"sid":"S"}}"#)
            .create_async()
            .await;
        let _info = server.mock("GET", "/webapi/query.cgi")
            .match_query(mockito::Matcher::Any)
            .with_status(200)
            .with_body(r#"{"success":true,"data":{"SYNO.Foto.Browse.Item":{"path":"entry.cgi","minVersion":1,"maxVersion":1}}}"#)
            .create_async().await;
        let _list = server.mock("GET", "/webapi/entry.cgi")
            .match_query(mockito::Matcher::UrlEncoded("method".into(), "list".into()))
            .with_status(200)
            .with_body(r#"{"success":true,"data":{"list":[{"id":1,"filename":"a.jpg","type":"photo","additional":{"thumbnail":{"cache_key":"CK1"}}}]}}"#)
            .create_async().await;
        let dir = std::env::temp_dir().join(format!("photoscore-crawl-{}", std::process::id()));
        std::fs::create_dir_all(dir.join("db")).unwrap();
        std::fs::create_dir_all(dir.join("cache")).unwrap();
        let core = PhotosCore::new(
            dir.join("db").to_string_lossy().into(),
            dir.join("cache").to_string_lossy().into(),
        )
        .unwrap();
        let conn = Connection {
            host: server.url(),
            verify_tls: true,
            pinned_cert_der: None,
            allow_untrusted_tls: false,
        };
        core.login(conn, "u".into(), "p".into(), None, None)
            .await
            .unwrap();
        core.probe_capabilities().await.unwrap();

        struct Collector(std::sync::Mutex<Vec<CrawlProgress>>);
        impl FfiCrawlObserver for Collector {
            fn on_progress(&self, p: CrawlProgress) {
                self.0.lock().unwrap().push(p);
            }
        }
        let obs = Collector(std::sync::Mutex::new(vec![]));
        let final_p = core
            .crawl_space(Space::Personal, Box::new(obs))
            .await
            .expect("crawl ok");
        assert!(final_p.complete);
        assert_eq!(core.asset_count(Space::Personal).unwrap(), 1);
        assert!(core.crawl_progress(Space::Personal).unwrap().complete);
    }

    /// Proves the crawl cannot be started without a live session: fails
    /// closed with CoreError rather than panicking or hanging.
    #[tokio::test]
    async fn crawl_space_without_login_returns_auth_error() {
        let core = core_at("crawl-no-login");
        struct Collector;
        impl FfiCrawlObserver for Collector {
            fn on_progress(&self, _p: CrawlProgress) {}
        }
        let err = core
            .crawl_space(Space::Personal, Box::new(Collector))
            .await
            .unwrap_err();
        assert!(matches!(err, CoreError::Auth { .. }), "got {err:?}");
    }

    /// Drives crawl_space to completion end-to-end through a real async
    /// runtime: if `page_source_for` (or anything else in crawl_space) held
    /// the `live`/`store` std Mutex guard across an `.await` point, this
    /// test would deadlock/hang rather than complete, because the crawl's
    /// PageSource call and Store writes both need to run while some other
    /// code path could want the same lock. A passing, terminating test here
    /// is a liveness proof, not just a correctness check.
    #[tokio::test]
    async fn crawl_space_completes_without_deadlock() {
        let mut server = mockito::Server::new_async().await;
        let _login = server
            .mock("POST", "/webapi/entry.cgi")
            .match_body(mockito::Matcher::Regex("method=login".into()))
            .with_status(200)
            .with_body(r#"{"success":true,"data":{"sid":"S"}}"#)
            .create_async()
            .await;
        let _info = server.mock("GET", "/webapi/query.cgi")
            .match_query(mockito::Matcher::Any)
            .with_status(200)
            .with_body(r#"{"success":true,"data":{"SYNO.Foto.Browse.Item":{"path":"entry.cgi","minVersion":1,"maxVersion":1}}}"#)
            .create_async().await;
        let _list = server.mock("GET", "/webapi/entry.cgi")
            .match_query(mockito::Matcher::UrlEncoded("method".into(), "list".into()))
            .with_status(200)
            .with_body(r#"{"success":true,"data":{"list":[{"id":1,"filename":"a.jpg","type":"photo","additional":{"thumbnail":{"cache_key":"CK1"}}}]}}"#)
            .create_async().await;
        let core = core_at("crawl-liveness");
        let conn = Connection {
            host: server.url(),
            verify_tls: true,
            pinned_cert_der: None,
            allow_untrusted_tls: false,
        };
        core.login(conn, "u".into(), "p".into(), None, None)
            .await
            .unwrap();
        core.probe_capabilities().await.unwrap();

        struct NoopObserver;
        impl FfiCrawlObserver for NoopObserver {
            fn on_progress(&self, _p: CrawlProgress) {}
        }

        // A generous but finite timeout: if a Mutex guard were held across
        // the crawl's internal .await points, this call would hang forever
        // and the timeout would fire, failing the test instead of the whole
        // suite hanging.
        let result = tokio::time::timeout(
            std::time::Duration::from_secs(5),
            core.crawl_space(Space::Personal, Box::new(NoopObserver)),
        )
        .await
        .expect("crawl_space must not deadlock/hang");
        assert!(result.expect("crawl ok").complete);
    }

    /// Regression test for the Store-bricking bug: forces the crawl itself
    /// to panic (via an observer whose `on_progress` panics, called from
    /// inside `Crawler::crawl_space` on the blocking thread), asserts
    /// `crawl_space` surfaces the panic as an ordinary `CoreError` rather
    /// than hanging or aborting the test process, and then asserts a
    /// subsequent call succeeds - proving `run_with_store` actually put the
    /// `Store` back rather than leaving `self.store` permanently `None`.
    #[tokio::test]
    async fn crawl_space_recovers_store_after_panic() {
        let mut server = mockito::Server::new_async().await;
        let _login = server
            .mock("POST", "/webapi/entry.cgi")
            .match_body(mockito::Matcher::Regex("method=login".into()))
            .with_status(200)
            .with_body(r#"{"success":true,"data":{"sid":"S"}}"#)
            .create_async()
            .await;
        let _info = server.mock("GET", "/webapi/query.cgi")
            .match_query(mockito::Matcher::Any)
            .with_status(200)
            .with_body(r#"{"success":true,"data":{"SYNO.Foto.Browse.Item":{"path":"entry.cgi","minVersion":1,"maxVersion":1}}}"#)
            .create_async().await;
        let _list = server.mock("GET", "/webapi/entry.cgi")
            .match_query(mockito::Matcher::UrlEncoded("method".into(), "list".into()))
            .with_status(200)
            .with_body(r#"{"success":true,"data":{"list":[{"id":1,"filename":"a.jpg","type":"photo","additional":{"thumbnail":{"cache_key":"CK1"}}}]}}"#)
            .create_async().await;
        let core = core_at("crawl-panic-recovery");
        let conn = Connection {
            host: server.url(),
            verify_tls: true,
            pinned_cert_der: None,
            allow_untrusted_tls: false,
        };
        core.login(conn, "u".into(), "p".into(), None, None)
            .await
            .unwrap();
        core.probe_capabilities().await.unwrap();

        struct PanickingObserver;
        impl FfiCrawlObserver for PanickingObserver {
            fn on_progress(&self, _p: CrawlProgress) {
                panic!("simulated crawl panic");
            }
        }

        // Suppress the default panic backtrace noise for this expected panic
        // so the test output stays readable; restore it afterward.
        let default_hook = std::panic::take_hook();
        std::panic::set_hook(Box::new(|_| {}));
        let panicked = tokio::time::timeout(
            std::time::Duration::from_secs(5),
            core.crawl_space(Space::Personal, Box::new(PanickingObserver)),
        )
        .await
        .expect("crawl_space must not hang when the crawl panics");
        std::panic::set_hook(default_hook);

        let err = panicked.expect_err("a panicking crawl must surface as an Err, not a hang");
        assert!(matches!(err, CoreError::Storage { .. }), "got {err:?}");

        // The real assertion: the Store must have been put back. If it
        // weren't, every call below would fail with the "store busy" error
        // forever instead of succeeding. (The single page was already
        // upserted before the observer callback panicked, so the asset is
        // present; what matters here is that the read succeeds at all.)
        let count = core
            .asset_count(Space::Personal)
            .expect("store must be usable again after the panic");
        assert_eq!(count, 1);
        let progress = core
            .crawl_progress(Space::Personal)
            .expect("progress read must succeed after the panic");
        assert!(
            progress.complete,
            "the crawl had already persisted the completing page before the panic"
        );

        // And a fresh crawl on the same core must work end to end, proving
        // the recovered Store is not just readable but fully functional.
        struct NoopObserver;
        impl FfiCrawlObserver for NoopObserver {
            fn on_progress(&self, _p: CrawlProgress) {}
        }
        let retried = core
            .crawl_space(Space::Personal, Box::new(NoopObserver))
            .await
            .expect("retry crawl ok");
        assert!(retried.complete);
        assert_eq!(core.asset_count(Space::Personal).unwrap(), 1);
    }

    #[tokio::test]
    async fn reconcile_delta_runs_after_crawl() {
        let mut server = mockito::Server::new_async().await;
        let _login = server
            .mock("POST", "/webapi/entry.cgi")
            .match_body(mockito::Matcher::Regex("method=login".into()))
            .with_status(200)
            .with_body(r#"{"success":true,"data":{"sid":"S"}}"#)
            .create_async()
            .await;
        let _info = server.mock("GET", "/webapi/query.cgi")
            .match_query(mockito::Matcher::Any)
            .with_status(200)
            .with_body(r#"{"success":true,"data":{"SYNO.Foto.Browse.Item":{"path":"entry.cgi","minVersion":1,"maxVersion":1}}}"#)
            .create_async().await;
        let _list = server.mock("GET", "/webapi/entry.cgi")
            .match_query(mockito::Matcher::UrlEncoded("method".into(), "list".into()))
            .with_status(200)
            .with_body(r#"{"success":true,"data":{"list":[{"id":1,"filename":"a.jpg","type":"photo","additional":{"thumbnail":{"cache_key":"CK1"}}}]}}"#)
            .create_async().await;
        let core = core_at("reconcile");
        let conn = Connection {
            host: server.url(),
            verify_tls: true,
            pinned_cert_der: None,
            allow_untrusted_tls: false,
        };
        core.login(conn, "u".into(), "p".into(), None, None)
            .await
            .unwrap();
        core.probe_capabilities().await.unwrap();

        struct NoopObserver;
        impl FfiCrawlObserver for NoopObserver {
            fn on_progress(&self, _p: CrawlProgress) {}
        }
        core.crawl_space(Space::Personal, Box::new(NoopObserver))
            .await
            .expect("crawl ok");

        let progress = core
            .reconcile_delta(Space::Personal)
            .await
            .expect("reconcile ok");
        assert_eq!(progress.done, 1);
        assert_eq!(core.asset_count(Space::Personal).unwrap(), 1);
    }

    /// One Browse.Item list element: decodable with a cache_key, or still
    /// waiting for its thumbnail (no cache_key), as during a phone backup.
    fn list_element(id: i64, decodable: bool) -> String {
        if decodable {
            format!(
                r#"{{"id":{id},"filename":"IMG_{id}.jpg","type":"photo","additional":{{"thumbnail":{{"cache_key":"CK{id}","unit_id":{id}}}}}}}"#
            )
        } else {
            format!(r#"{{"id":{id},"filename":"IMG_{id}.jpg","type":"photo","additional":{{}}}}"#)
        }
    }

    fn list_body(elements: &[String]) -> String {
        format!(
            r#"{{"success":true,"data":{{"list":[{}]}}}}"#,
            elements.join(",")
        )
    }

    async fn mock_list_page(
        server: &mut mockito::ServerGuard,
        offset: u32,
        body: String,
    ) -> mockito::Mock {
        server
            .mock("GET", "/webapi/entry.cgi")
            .match_query(mockito::Matcher::AllOf(vec![
                mockito::Matcher::UrlEncoded("method".into(), "list".into()),
                mockito::Matcher::UrlEncoded("offset".into(), offset.to_string()),
            ]))
            .with_status(200)
            .with_header("content-type", "application/json")
            .with_body(body)
            .create_async()
            .await
    }

    struct NoopCrawlObserver;
    impl FfiCrawlObserver for NoopCrawlObserver {
        fn on_progress(&self, _p: CrawlProgress) {}
    }

    /// R1-3c through the real facade path: a full page of 200 in which one
    /// item has no cache_key yet must neither fail the crawl nor end it
    /// early; the next page is fetched and every decodable item lands.
    #[tokio::test]
    async fn crawl_reads_past_a_full_page_with_an_item_missing_its_cache_key() {
        let mut server = mockito::Server::new_async().await;
        let _login = server
            .mock("POST", "/webapi/entry.cgi")
            .match_body(mockito::Matcher::Regex("method=login".into()))
            .with_status(200)
            .with_body(r#"{"success":true,"data":{"sid":"S"}}"#)
            .create_async()
            .await;
        let first: Vec<String> = (1..=200).map(|id| list_element(id, id != 50)).collect();
        let page0 = mock_list_page(&mut server, 0, list_body(&first)).await;
        let page1 = mock_list_page(&mut server, 200, list_body(&[list_element(201, true)])).await;
        let core = logged_in_core("crawl-skipped-item", &server).await;

        let progress = core
            .crawl_space(Space::Personal, Box::new(NoopCrawlObserver))
            .await
            .expect("one undecodable item must not fail the crawl");
        page0.assert_async().await;
        page1.assert_async().await;
        assert_eq!(core.asset_count(Space::Personal).unwrap(), 200);
        assert!(progress.complete);
    }

    /// R1-3c: a reconcile where a known local id comes back without a
    /// cache_key keeps that row (the server still has it).
    #[tokio::test]
    async fn reconcile_keeps_a_local_row_whose_id_was_skipped() {
        let mut server = mockito::Server::new_async().await;
        let _login = server
            .mock("POST", "/webapi/entry.cgi")
            .match_body(mockito::Matcher::Regex("method=login".into()))
            .with_status(200)
            .with_body(r#"{"success":true,"data":{"sid":"S"}}"#)
            .create_async()
            .await;
        let elements = vec![
            list_element(1, true),
            list_element(2, true),
            list_element(5, false),
        ];
        let _page0 = mock_list_page(&mut server, 0, list_body(&elements)).await;
        let core = logged_in_core("reconcile-skipped-id", &server).await;
        seed_asset(&core, Space::Personal, 5);

        core.reconcile_delta(Space::Personal)
            .await
            .expect("one undecodable item must not fail the reconcile");
        let mut ids: Vec<i64> = core
            .fetch_assets(Space::Personal, 0, 100)
            .unwrap()
            .iter()
            .map(|a| a.id)
            .collect();
        ids.sort_unstable();
        assert_eq!(ids, vec![1, 2, 5]);
    }

    #[tokio::test]
    async fn crawl_progress_without_any_crawl_reports_zero_incomplete() {
        let core = core_at("progress-empty");
        let progress = core
            .crawl_progress(Space::Personal)
            .expect("progress read ok");
        assert!(!progress.complete);
        assert_eq!(progress.done, 0);
    }

    /// Task 36 brief's exact TDD test: on a freshly opened, never-logged-in
    /// core, the three local read methods all succeed (no auth required) and
    /// report empty/zero rather than erroring.
    #[test]
    fn fetch_assets_and_count_are_local_reads() {
        let dir = std::env::temp_dir().join(format!("photoscore-fetch-{}", std::process::id()));
        std::fs::create_dir_all(dir.join("db")).unwrap();
        std::fs::create_dir_all(dir.join("cache")).unwrap();
        let core = PhotosCore::new(
            dir.join("db").to_string_lossy().into(),
            dir.join("cache").to_string_lossy().into(),
        )
        .unwrap();
        assert_eq!(core.asset_count(Space::Personal).unwrap(), 0);
        assert!(core
            .fetch_assets(Space::Personal, 0, 10)
            .unwrap()
            .is_empty());
        assert!(core.fetch_local_albums(Space::Personal).unwrap().is_empty());
    }

    /// Proves fetch_assets/fetch_local_albums actually delegate to the Store's real
    /// windowed queries rather than being stubs: upserts assets/albums across
    /// both spaces directly via the Store, then checks the core-level reads
    /// return the right rows, the right order, the right window, and never
    /// leak across spaces.
    #[test]
    fn fetch_assets_and_albums_return_upserted_rows_windowed_and_space_scoped() {
        let dir =
            std::env::temp_dir().join(format!("photoscore-fetch-data-{}", std::process::id()));
        std::fs::create_dir_all(dir.join("db")).unwrap();
        std::fs::create_dir_all(dir.join("cache")).unwrap();
        let core = PhotosCore::new(
            dir.join("db").to_string_lossy().into(),
            dir.join("cache").to_string_lossy().into(),
        )
        .unwrap();

        {
            let guard = core.store.lock().unwrap();
            let store = guard.as_ref().unwrap();
            for id in 1..=5 {
                store
                    .upsert_asset(&Asset {
                        id,
                        unit_id: id + 5000,
                        cache_key: format!("ck{id}"),
                        filename: format!("IMG_{id}.jpg"),
                        media_kind: models::MediaKind::Photo,
                        taken_at: Some(id * 10),
                        added_at: Some(1000),
                        width: Some(4000),
                        height: Some(3000),
                        file_size: Some(2_000_000),
                        space: Space::Personal,
                        server_version: Some(1),
                        ..Default::default()
                    })
                    .unwrap();
            }
            store
                .upsert_asset(&Asset {
                    id: 99,
                    unit_id: 5099,
                    cache_key: "ck99".into(),
                    filename: "shared.jpg".into(),
                    media_kind: models::MediaKind::Photo,
                    taken_at: Some(500),
                    added_at: Some(1000),
                    width: None,
                    height: None,
                    file_size: None,
                    space: Space::Shared,
                    server_version: Some(1),
                    ..Default::default()
                })
                .unwrap();
            store
                .upsert_album(&models::Album {
                    id: 1,
                    name: "Trip".into(),
                    item_count: 3,
                    cover_cache_key: Some("cover1".into()),
                    cover_unit_id: None,
                    is_shared: false,
                    is_smart: false,
                    space: Space::Personal,
                })
                .unwrap();
            store
                .upsert_album(&models::Album {
                    id: 2,
                    name: "SharedAlbum".into(),
                    item_count: 1,
                    cover_cache_key: None,
                    cover_unit_id: None,
                    is_shared: false,
                    is_smart: false,
                    space: Space::Shared,
                })
                .unwrap();
        }

        assert_eq!(core.asset_count(Space::Personal).unwrap(), 5);
        assert_eq!(core.asset_count(Space::Shared).unwrap(), 1);

        // Newest-first (by taken_at), windowed by offset/limit.
        let first_page = core.fetch_assets(Space::Personal, 0, 2).unwrap();
        assert_eq!(
            first_page.iter().map(|a| a.id).collect::<Vec<_>>(),
            vec![5, 4]
        );
        let second_page = core.fetch_assets(Space::Personal, 2, 2).unwrap();
        assert_eq!(
            second_page.iter().map(|a| a.id).collect::<Vec<_>>(),
            vec![3, 2]
        );

        // Space isolation: Personal reads never see the Shared asset.
        assert!(core
            .fetch_assets(Space::Personal, 0, 100)
            .unwrap()
            .iter()
            .all(|a| a.id != 99));
        let shared_assets = core.fetch_assets(Space::Shared, 0, 100).unwrap();
        assert_eq!(shared_assets.len(), 1);
        assert_eq!(shared_assets[0].id, 99);

        let personal_albums = core.fetch_local_albums(Space::Personal).unwrap();
        assert_eq!(personal_albums.len(), 1);
        assert_eq!(personal_albums[0].name, "Trip");
        let shared_albums = core.fetch_local_albums(Space::Shared).unwrap();
        assert_eq!(shared_albums.len(), 1);
        assert_eq!(shared_albums[0].name, "SharedAlbum");
    }

    struct ReadingObserver {
        core: Arc<PhotosCore>,
        counts: Arc<Mutex<Vec<(u64, usize, u64)>>>,
    }
    impl FfiCrawlObserver for ReadingObserver {
        fn on_progress(&self, _p: CrawlProgress) {
            assert!(self.core.store.lock().unwrap().is_none(), "mid crawl");
            let p = Space::Personal;
            self.counts.lock().unwrap().push((
                self.core.asset_count(p).expect("count during a crawl"),
                self.core.fetch_assets(p, 0, 500).expect("read").len(),
                self.core.crawl_progress(p).expect("progress").done,
            ));
        }
    }

    /// R2-7: the grid keeps working during a long crawl and shows what has
    /// arrived. Every read used to fail with "store busy" until the end.
    #[tokio::test]
    async fn local_reads_work_during_a_crawl() {
        let mut server = mockito::Server::new_async().await;
        let _login = mock_login(&mut server).await;
        let first: Vec<String> = (1..=200).map(|id| list_element(id, true)).collect();
        let _page0 = mock_list_page(&mut server, 0, list_body(&first)).await;
        let _page1 = mock_list_page(&mut server, 200, list_body(&[list_element(201, true)])).await;
        let core = logged_in_core("read-mid-crawl", &server).await;
        let counts = Arc::new(Mutex::new(Vec::new()));
        core.crawl_space(
            Space::Personal,
            Box::new(ReadingObserver {
                core: core.clone(),
                counts: counts.clone(),
            }),
        )
        .await
        .expect("crawl ok");
        let counts = counts.lock().unwrap().clone();
        assert_eq!(counts.first(), Some(&(200, 200, 200)), "{counts:?}");
        assert_eq!(counts.last(), Some(&(201, 201, 201)), "{counts:?}");
    }

    async fn mock_login(server: &mut mockito::ServerGuard) -> mockito::Mock {
        server
            .mock("POST", "/webapi/entry.cgi")
            .match_body(mockito::Matcher::Regex("method=login".into()))
            .with_status(200)
            .with_body(r#"{"success":true,"data":{"sid":"S"}}"#)
            .create_async()
            .await
    }

    /// AV-4: with a sync of the previous account still running, a sign in must
    /// fail before it spends the one time code. The same account may sign in
    /// at once, and another one as soon as the sync ends.
    #[tokio::test]
    async fn a_sign_in_during_a_sync_never_spends_the_code_for_nothing() {
        let mut server = mockito::Server::new_async().await;
        let login = mock_login(&mut server).await.expect(3);
        let core = logged_in_core("login-busy", &server).await; // 1
        seed_asset(&core, Space::Personal, 1);
        let conn = || Connection {
            host: server.url(),
            verify_tls: true,
            pinned_cert_der: None,
            allow_untrusted_tls: false,
        };
        let store = core.store.lock().unwrap().take().expect("store present");

        core.login(conn(), "U".into(), "p".into(), None, None) // 2
            .await
            .expect("the same account does not wait for its own sync");
        assert_eq!(core.asset_count(Space::Personal).unwrap(), 1);

        let err = core
            .login(
                conn(),
                "other".into(),
                "p".into(),
                Some("123456".into()),
                None,
            )
            .await
            .unwrap_err();
        assert!(matches!(err, CoreError::Storage { .. }), "got {err:?}");

        let (back, core2) = (core.clone(), core.clone());
        let hand_back = async move {
            tokio::time::sleep(std::time::Duration::from_millis(200)).await;
            back.return_store(store);
        };
        let other = core2.login(conn(), "other".into(), "p".into(), None, None); // 3
        let (result, ()) = tokio::join!(other, hand_back);
        result.expect("waits for the sync to end");
        assert_eq!(core.asset_count(Space::Personal).unwrap(), 0, "cleared");
        login.assert_async().await;
    }

    /// CORE-2: the first session after a sign in knows the API versions too.
    #[tokio::test]
    async fn login_reads_the_api_versions() {
        let mut server = mockito::Server::new_async().await;
        let _login = mock_login(&mut server).await;
        let _info = server
            .mock("GET", "/webapi/query.cgi")
            .match_query(mockito::Matcher::Any)
            .with_status(200)
            .with_body(
                r#"{"success":true,"data":{"SYNO.Foto.Browse.Item":{"path":"entry.cgi","minVersion":1,"maxVersion":5}}}"#,
            )
            .create_async()
            .await;
        let core = logged_in_core("login-versions", &server).await;
        let (_, _, version, _) = core.write_call_context("SYNO.Foto.Browse.Item", 7).unwrap();
        assert_eq!(version, 5);
    }

    /// A video that breaks off half way leaves no file under its final name
    /// and no partial file beside it.
    #[tokio::test]
    async fn a_failed_download_leaves_nothing_behind() {
        let mut server = mockito::Server::new_async().await;
        let _login = mock_login(&mut server).await;
        let _file = server
            .mock("GET", "/webapi/entry.cgi")
            .match_query(mockito::Matcher::UrlEncoded(
                "method".into(),
                "download".into(),
            ))
            .with_status(200)
            .with_header("content-type", "video/mp4")
            .with_chunked_body(|w| {
                w.write_all(&[7; 100_000])?;
                Err(std::io::Error::other("the NAS went away"))
            })
            .create_async()
            .await;
        let core = logged_in_core("download-breaks", &server).await;
        core.download_original(Space::Personal, 1, "CK".into())
            .await
            .expect_err("half a file is an error");
        let dir = std::path::Path::new(&core.cache_dir).join(ORIGINALS_DIR);
        assert_eq!(std::fs::read_dir(dir).unwrap().count(), 0);
    }

    #[tokio::test]
    async fn sign_out_clears_live_after_login() {
        let mut server = mockito::Server::new_async().await;
        let _login = server
            .mock("POST", "/webapi/entry.cgi")
            .match_body(mockito::Matcher::Regex("method=login".into()))
            .with_status(200)
            .with_body(r#"{"success":true,"data":{"sid":"SID-OUT"}}"#)
            .create_async()
            .await;
        let _logout = server
            .mock("GET", "/webapi/entry.cgi")
            .match_query(mockito::Matcher::UrlEncoded(
                "method".into(),
                "logout".into(),
            ))
            .with_status(200)
            .with_body(r#"{"success":true,"data":{}}"#)
            .create_async()
            .await;
        let core = core_at("signout-live");
        let conn = Connection {
            host: server.url(),
            verify_tls: true,
            pinned_cert_der: None,
            allow_untrusted_tls: false,
        };
        core.login(conn, "photouser".into(), "pw".into(), None, None)
            .await
            .expect("login ok");
        assert!(core.live.lock().unwrap().is_some());

        core.sign_out().await.expect("sign_out ok");
        assert!(
            core.live.lock().unwrap().is_none(),
            "sign_out must clear Live"
        );
    }

    /// Only the given session is logged out: the live one keeps working.
    #[tokio::test]
    async fn end_session_logs_out_that_session_and_keeps_the_live_one() {
        let mut server = mockito::Server::new_async().await;
        let _login = server
            .mock("POST", "/webapi/entry.cgi")
            .match_body(mockito::Matcher::Regex("method=login".into()))
            .with_status(200)
            .with_body(r#"{"success":true,"data":{"sid":"SID-NEW"}}"#)
            .create_async()
            .await;
        let logout = server
            .mock("POST", "/webapi/entry.cgi")
            .match_body(mockito::Matcher::AllOf(vec![
                mockito::Matcher::UrlEncoded("method".into(), "logout".into()),
                mockito::Matcher::UrlEncoded("_sid".into(), "SID-OLD".into()),
            ]))
            .with_status(200)
            .with_body(r#"{"success":true,"data":{}}"#)
            .expect(1)
            .create_async()
            .await;
        let core = core_at("end-session");
        let conn = Connection {
            host: server.url(),
            verify_tls: true,
            pinned_cert_der: None,
            allow_untrusted_tls: false,
        };
        let new = core
            .login(conn.clone(), "photouser".into(), "pw".into(), None, None)
            .await
            .expect("login ok");
        let old = Session {
            sid: "SID-OLD".into(),
            ..new
        };

        core.end_session(conn, old).await.expect("end_session ok");
        logout.assert_async().await;
        let live = core.live.lock().unwrap();
        assert_eq!(live.as_ref().expect("still live").session.sid, "SID-NEW");
    }

    /// Asset ids are per NAS, so a local removal queued for one account must
    /// never be applied to the next account's index. The queued entry here
    /// stands for a removal that failed on hand back and stayed queued.
    #[tokio::test]
    async fn sign_out_drops_queued_local_deletes_so_the_next_account_keeps_its_rows() {
        let mut server = mockito::Server::new_async().await;
        let _login = server
            .mock("POST", "/webapi/entry.cgi")
            .match_body(mockito::Matcher::Regex("method=login".into()))
            .with_status(200)
            .with_body(r#"{"success":true,"data":{"sid":"S"}}"#)
            .create_async()
            .await;
        let conn = || Connection {
            host: server.url(),
            verify_tls: true,
            pinned_cert_der: None,
            allow_untrusted_tls: false,
        };
        let core = core_at("signout-queue");
        core.login(conn(), "alice".into(), "p".into(), None, None)
            .await
            .expect("login alice");
        core.pending_local_deletes
            .lock()
            .unwrap()
            .push((Space::Personal, vec![1]));

        core.sign_out().await.expect("sign_out ok");
        assert!(core.pending_local_deletes.lock().unwrap().is_empty());

        core.login(conn(), "bob".into(), "p".into(), None, None)
            .await
            .expect("login bob");
        seed_asset(&core, Space::Personal, 1);
        let store = core.store.lock().unwrap().take().expect("store present");
        core.return_store(store);
        assert_eq!(
            core.asset_count(Space::Personal).unwrap(),
            1,
            "alice's queued id must not drop bob's row with the same id"
        );
    }

    /// The same rule when the next sign in rebinds the index without a sign
    /// out in between: the reset drops the queue with the rows.
    #[tokio::test]
    async fn an_account_switch_drops_queued_local_deletes() {
        let mut server = mockito::Server::new_async().await;
        let _login = server
            .mock("POST", "/webapi/entry.cgi")
            .match_body(mockito::Matcher::Regex("method=login".into()))
            .with_status(200)
            .with_body(r#"{"success":true,"data":{"sid":"S"}}"#)
            .create_async()
            .await;
        let conn = || Connection {
            host: server.url(),
            verify_tls: true,
            pinned_cert_der: None,
            allow_untrusted_tls: false,
        };
        let core = core_at("switch-queue");
        core.login(conn(), "alice".into(), "p".into(), None, None)
            .await
            .expect("login alice");
        core.pending_local_deletes
            .lock()
            .unwrap()
            .push((Space::Personal, vec![1]));
        core.login(conn(), "bob".into(), "p".into(), None, None)
            .await
            .expect("login bob");
        assert!(
            core.pending_local_deletes.lock().unwrap().is_empty(),
            "a reset index takes the old account's queue with it"
        );
    }

    fn connection_to(host: String) -> Connection {
        Connection {
            host,
            verify_tls: true,
            pinned_cert_der: None,
            allow_untrusted_tls: false,
        }
    }

    fn db_dir_of(label: &str) -> std::path::PathBuf {
        std::env::temp_dir()
            .join(format!("photoscore-{label}-{}", std::process::id()))
            .join("db")
    }

    /// Makes every clear of `core`'s index fail until `heal_index`. Only the
    /// test's own database in the temp folder is touched.
    fn break_index(label: &str) {
        rusqlite::Connection::open(db_dir_of(label).join("photos.sqlite"))
            .and_then(|c| {
                c.execute_batch(
                    "CREATE TRIGGER no_delete BEFORE DELETE ON assets \
                     BEGIN SELECT RAISE(ABORT, 'simulated storage failure'); END;",
                )
            })
            .expect("the test SQL runs");
    }

    fn heal_index(label: &str) {
        rusqlite::Connection::open(db_dir_of(label).join("photos.sqlite"))
            .and_then(|c| c.execute_batch("DROP TRIGGER no_delete;"))
            .expect("the test SQL runs");
    }

    struct NoObserver;
    impl FfiCrawlObserver for NoObserver {
        fn on_progress(&self, _progress: CrawlProgress) {}
    }

    /// R4-10: nothing of the library stays after a sign out, and the next sign
    /// in of the same user reads the whole library again.
    #[tokio::test]
    async fn sign_out_clears_the_index_and_the_next_sign_in_crawls_again() {
        let mut server = mockito::Server::new_async().await;
        let _login = mock_login(&mut server).await;
        let list = mock_list_page(
            &mut server,
            0,
            list_body(&[list_element(1, true), list_element(2, true)]),
        )
        .await
        .expect(2);
        let core = logged_in_core("signout-index", &server).await;
        let crawl = || core.crawl_space(Space::Personal, Box::new(NoObserver));
        assert!(crawl().await.expect("crawl").complete);
        assert_eq!(core.asset_count(Space::Personal).unwrap(), 2);

        core.sign_out().await.expect("sign_out ok");
        assert_eq!(core.asset_count(Space::Personal).unwrap(), 0);
        assert!(!core.crawl_progress(Space::Personal).unwrap().complete);
        assert!(!core.clear_marker.exists());

        core.login(
            connection_to(server.url()),
            "u".into(),
            "p".into(),
            None,
            None,
        )
        .await
        .expect("login again");
        assert!(crawl().await.expect("crawl again").complete);
        assert_eq!(core.asset_count(Space::Personal).unwrap(), 2);
        list.assert_async().await;
    }

    /// The NAS is gone: nothing listens on its port any more.
    #[tokio::test]
    async fn sign_out_clears_the_index_when_the_nas_cannot_be_reached() {
        let mut server = mockito::Server::new_async().await;
        let _login = mock_login(&mut server).await;
        let core = logged_in_core("signout-offline", &server).await;
        seed_asset(&core, Space::Personal, 1);
        let free_port = {
            let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
            listener.local_addr().unwrap()
        };
        core.live.lock().unwrap().as_mut().unwrap().transport =
            Transport::new(&connection_to(format!("http://{free_port}"))).unwrap();
        core.sign_out().await.expect("sign_out ok");
        assert_eq!(core.asset_count(Space::Personal).unwrap(), 0);
    }

    /// A session that the NAS no longer accepts is not a sign out.
    #[tokio::test]
    async fn an_expired_session_keeps_the_index() {
        let mut server = mockito::Server::new_async().await;
        let _login = mock_login(&mut server).await;
        let _info = server
            .mock("GET", "/webapi/query.cgi")
            .match_query(mockito::Matcher::Any)
            .with_body(r#"{"success":true,"data":{}}"#)
            .create_async()
            .await;
        let _list = server
            .mock("GET", "/webapi/entry.cgi")
            .match_query(mockito::Matcher::UrlEncoded("method".into(), "list".into()))
            .with_body(r#"{"success":false,"error":{"code":119}}"#)
            .create_async()
            .await;
        let core = logged_in_core("expired-keeps-index", &server).await;
        seed_asset(&core, Space::Personal, 1);

        let sync = core.reconcile_delta(Space::Personal).await;
        assert!(matches!(sync, Err(CoreError::Auth { .. })), "{sync:?}");
        assert_eq!(core.asset_count(Space::Personal).unwrap(), 1);

        let session = Session {
            sid: "S".into(),
            syno_token: None,
            username: "u".into(),
            device_did: None,
        };
        let state = core
            .restore_session(connection_to(server.url()), session)
            .await
            .expect("expiry is not an error");
        assert_eq!(state, SessionState::Expired);
        assert_eq!(core.asset_count(Space::Personal).unwrap(), 1);

        core.login(
            connection_to(server.url()),
            "u".into(),
            "p".into(),
            None,
            None,
        )
        .await
        .expect("the same user signs in again");
        assert_eq!(core.asset_count(Space::Personal).unwrap(), 1);
    }

    /// Signs out as soon as the first page of a crawl is stored.
    struct SignOutOnFirstPage {
        core: Arc<PhotosCore>,
        result: Arc<Mutex<Option<Result<(), CoreError>>>>,
    }
    impl FfiCrawlObserver for SignOutOnFirstPage {
        fn on_progress(&self, _progress: CrawlProgress) {
            let core = self.core.clone();
            // The crawl already blocks this thread's runtime handle.
            let signed_out = std::thread::spawn(move || {
                tokio::runtime::Builder::new_current_thread()
                    .enable_all()
                    .build()
                    .unwrap()
                    .block_on(core.sign_out())
            })
            .join()
            .unwrap();
            assert!(self.core.clear_marker.exists(), "due until the sync ends");
            *self.result.lock().unwrap() = Some(signed_out);
        }
    }

    /// A sync that is running at the sign out stops at its next page, although
    /// this NAS would go on answering, and leaves no row behind.
    #[tokio::test]
    async fn a_sync_running_at_the_sign_out_leaves_no_rows() {
        let mut server = mockito::Server::new_async().await;
        let _login = mock_login(&mut server).await;
        let first: Vec<String> = (1..=200).map(|id| list_element(id, true)).collect();
        let _page0 = mock_list_page(&mut server, 0, list_body(&first)).await;
        let page1 = mock_list_page(&mut server, 200, list_body(&[list_element(201, true)]))
            .await
            .expect(0);
        let core = logged_in_core("signout-mid-sync", &server).await;
        let result = Arc::new(Mutex::new(None));
        let sync = core
            .crawl_space(
                Space::Personal,
                Box::new(SignOutOnFirstPage {
                    core: core.clone(),
                    result: result.clone(),
                }),
            )
            .await;
        assert!(matches!(sync, Err(CoreError::Auth { .. })), "{sync:?}");
        let signed_out = result.lock().unwrap().take();
        signed_out.expect("signed out").expect("sign_out ok");
        page1.assert_async().await;
        assert_eq!(core.asset_count(Space::Personal).unwrap(), 0);
        assert!(!core.crawl_progress(Space::Personal).unwrap().complete);
        assert!(!core.clear_marker.exists());
        assert!(!core.index_clear_due.load(Ordering::SeqCst));
    }

    /// The page that was on its way at the sign out is dropped as well.
    #[tokio::test]
    async fn a_page_that_arrives_after_the_sign_out_is_dropped() {
        let mut server = mockito::Server::new_async().await;
        let _login = mock_login(&mut server).await;
        let core = logged_in_core("signout-late-page", &server).await;
        let due = core.index_clear_due.clone();
        let _page = server
            .mock("GET", "/webapi/entry.cgi")
            .match_query(mockito::Matcher::UrlEncoded("method".into(), "list".into()))
            .with_chunked_body(move |w| {
                due.store(true, Ordering::SeqCst);
                w.write_all(list_body(&[list_element(1, true)]).as_bytes())
            })
            .create_async()
            .await;
        let source = core.page_source_for(Space::Personal).unwrap();
        let page = source.list_page(Space::Personal, 0, 200).await;
        assert!(matches!(page, Err(CoreError::Auth { .. })), "{page:?}");
    }

    /// While the sync of before the sign out still has the index, even the same
    /// user has to wait for it: the clear would empty the index under them.
    #[tokio::test]
    async fn a_sign_in_waits_for_the_clear_of_the_sign_out_before_it() {
        let mut server = mockito::Server::new_async().await;
        let login = mock_login(&mut server).await.expect(2);
        let core = logged_in_core("signout-then-in", &server).await; // 1
        seed_asset(&core, Space::Personal, 1);
        let store = core.store.lock().unwrap().take().expect("store present");
        core.sign_out().await.expect("sign_out ok");
        let sign_in = || {
            core.login(
                connection_to(server.url()),
                "u".into(),
                "p".into(),
                None,
                None,
            )
        };
        let early = sign_in().await;
        assert!(matches!(early, Err(CoreError::Storage { .. })), "{early:?}");
        assert!(core.live.lock().unwrap().is_none());

        core.return_store(store);
        assert_eq!(core.asset_count(Space::Personal).unwrap(), 0);
        sign_in().await.expect("the index is free now"); // 2
        login.assert_async().await;
    }

    /// A clear that fails is reported, blocks the next sign in instead of
    /// showing the rows, and is repeated by it.
    #[tokio::test]
    async fn a_clear_that_fails_is_reported_and_repeated_by_the_next_sign_in() {
        let label = "signout-clear-fails";
        let mut server = mockito::Server::new_async().await;
        let _login = mock_login(&mut server).await;
        let logout = server
            .mock("POST", "/webapi/entry.cgi")
            .match_body(mockito::Matcher::Regex("method=logout".into()))
            .with_body(r#"{"success":true}"#)
            .expect_at_least(1)
            .create_async()
            .await;
        let core = logged_in_core(label, &server).await;
        seed_asset(&core, Space::Personal, 1);
        let old_source = core.page_source_for(Space::Personal).unwrap();
        break_index(label);

        let failed = core.sign_out().await;
        assert!(
            matches!(failed, Err(CoreError::Storage { .. })),
            "{failed:?}"
        );
        assert!(core.live.lock().unwrap().is_none(), "signed out anyway");
        logout.assert_async().await;
        let sync = core
            .reconcile_with_source(Space::Personal, old_source)
            .await;
        assert!(matches!(sync, Err(CoreError::Storage { .. })), "{sync:?}");

        let sign_in = || {
            core.login(
                connection_to(server.url()),
                "u".into(),
                "p".into(),
                None,
                None,
            )
        };
        assert!(sign_in().await.is_err(), "never silent");
        assert!(core.live.lock().unwrap().is_none());
        heal_index(label);
        sign_in().await.expect("cleared now");
        assert_eq!(core.asset_count(Space::Personal).unwrap(), 0);
        assert!(!core.clear_marker.exists());
    }

    /// The app ended before the clear was done: the next start does it.
    #[tokio::test]
    async fn a_clear_that_is_still_due_is_done_at_the_next_start() {
        let label = "signout-restart";
        let core = core_at(label);
        seed_asset(&core, Space::Personal, 1);
        let store = core.store.lock().unwrap().take();
        core.sign_out().await.expect("sign_out ok");
        drop((store, core));

        break_index(label);
        let core = core_at(label);
        assert_eq!(core.asset_count(Space::Personal).unwrap(), 1);
        assert!(core.clear_marker.exists(), "still due");
        drop(core);

        heal_index(label);
        let core = core_at(label);
        assert_eq!(core.asset_count(Space::Personal).unwrap(), 0);
        assert!(!core.clear_marker.exists());
        seed_asset(&core, Space::Personal, 2);
        drop(core);
        let core = core_at(label);
        assert_eq!(core.asset_count(Space::Personal).unwrap(), 1, "only once");
    }

    /// Puts a thumbnail and an original into the caches of `core`.
    fn seed_caches(core: &PhotosCore) -> [std::path::PathBuf; 2] {
        [THUMBS_DIR, ORIGINALS_DIR].map(|name| {
            let dir = std::path::Path::new(&core.cache_dir).join(name);
            let file = dir.join("photo-of-a");
            write_cache_file_atomically(&dir, &file, b"A").unwrap();
            file
        })
    }

    /// The app is quit while the sign out still waits for a NAS that does not
    /// answer. Nothing of the account may be left for the next one by then.
    #[tokio::test]
    async fn quitting_while_the_nas_does_not_answer_the_sign_out_leaves_no_files() {
        let label = "signout-quit";
        let mut server = mockito::Server::new_async().await;
        let _login = mock_login(&mut server).await;
        let core = logged_in_core(label, &server).await;
        seed_asset(&core, Space::Personal, 1);
        let files = seed_caches(&core);
        // Accepts the connection and never answers.
        let silent = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        core.live.lock().unwrap().as_mut().unwrap().transport = Transport::new(&connection_to(
            format!("http://{}", silent.local_addr().unwrap()),
        ))
        .unwrap();
        let limit = std::time::Duration::from_millis(300);
        let quit = tokio::time::timeout(limit, core.sign_out()).await;
        assert!(quit.is_err(), "the sign out was still waiting");
        drop(core);

        let core = core_at(label);
        let bob = core.login(
            connection_to(server.url()),
            "bob".into(),
            "p".into(),
            None,
            None,
        );
        bob.await.expect("bob signs in");
        assert_eq!(core.asset_count(Space::Personal).unwrap(), 0);
        for file in files {
            assert!(!file.exists(), "{file:?} is still there");
        }
    }

    /// Somebody signs in while the sign out before it still waits for the NAS.
    /// Their files stay when it ends.
    #[tokio::test]
    async fn the_end_of_a_slow_sign_out_keeps_the_files_of_the_next_account() {
        let mut server = mockito::Server::new_async().await;
        let _login = mock_login(&mut server).await;
        let core = logged_in_core("signout-slow", &server).await;
        let silent = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        core.live.lock().unwrap().as_mut().unwrap().transport = Transport::new(&connection_to(
            format!("http://{}", silent.local_addr().unwrap()),
        ))
        .unwrap();
        let signing_out = tokio::spawn({
            let core = core.clone();
            async move { core.sign_out().await }
        });
        // Its logout has arrived, so it is waiting for the answer.
        let (waiting, _) = silent.accept().await.unwrap();
        let bob = core.login(
            connection_to(server.url()),
            "bob".into(),
            "p".into(),
            None,
            None,
        );
        bob.await.expect("bob signs in");
        let files = seed_caches(&core);
        drop((waiting, silent));
        signing_out.await.unwrap().expect("sign_out ok");
        for file in files {
            assert!(file.exists(), "{file:?} was bob's");
        }
    }

    /// Files that cannot be removed: nobody signs in next to them, and the
    /// next start tries again.
    #[cfg(unix)]
    #[tokio::test]
    async fn caches_that_cannot_be_removed_keep_the_clear_due() {
        use std::os::unix::fs::PermissionsExt;
        let label = "signout-locked-cache";
        let mut server = mockito::Server::new_async().await;
        let _login = mock_login(&mut server).await;
        for blocked in [0, 1] {
            let core = logged_in_core(label, &server).await;
            let files = seed_caches(&core);
            let dir = files[blocked].parent().unwrap().to_path_buf();
            let allow = |mode| {
                std::fs::set_permissions(&dir, std::fs::Permissions::from_mode(mode)).unwrap()
            };
            allow(0o500);
            let failed = core.sign_out().await;
            assert!(
                matches!(failed, Err(CoreError::Storage { .. })),
                "{failed:?}"
            );
            assert!(core.clear_marker.exists(), "still due");
            assert!(!files[1 - blocked].exists(), "the other one is cleared");
            drop(core);

            let core = core_at(label);
            let sign_in = || {
                core.login(
                    connection_to(server.url()),
                    "bob".into(),
                    "p".into(),
                    None,
                    None,
                )
            };
            assert!(sign_in().await.is_err(), "never silent");
            assert!(core.live.lock().unwrap().is_none());
            allow(0o700);
            drop(core);
            let core = core_at(label);
            assert!(!files[blocked].exists());
            assert!(!core.clear_marker.exists());
        }
    }

    /// A thumbnail or an original that arrives after the sign out is not kept.
    #[tokio::test]
    async fn a_download_that_ends_after_the_sign_out_is_not_kept() {
        let mut server = mockito::Server::new_async().await;
        let _login = mock_login(&mut server).await;
        let core = logged_in_core("signout-late-download", &server).await;
        for method in ["get", "download"] {
            *core.live.lock().unwrap() = None;
            core.login(
                connection_to(server.url()),
                "u".into(),
                "p".into(),
                None,
                None,
            )
            .await
            .expect("login");
            let signed_out = core.clone();
            let _reply = server
                .mock("GET", "/webapi/entry.cgi")
                .match_query(mockito::Matcher::UrlEncoded("method".into(), method.into()))
                .with_header("content-type", "image/jpeg")
                .with_chunked_body(move |w| {
                    *signed_out.live.lock().unwrap() = None;
                    signed_out.clear_index().unwrap();
                    w.write_all(b"LATE")
                })
                .create_async()
                .await;
            let late = if method == "get" {
                core.thumbnail(Space::Personal, 1, "ck".into(), ThumbnailSize::Sm)
                    .await
                    .map(|t| t.cached_path)
            } else {
                core.download_original(Space::Personal, 1, "ck".into())
                    .await
            };
            assert!(matches!(late, Err(CoreError::Storage { .. })), "{late:?}");
            for name in [THUMBS_DIR, ORIGINALS_DIR] {
                let dir = std::path::Path::new(&core.cache_dir).join(name);
                let left = std::fs::read_dir(dir).map_or(0, |files| files.count());
                assert_eq!(left, 0, "{method} left a file in {name}");
            }
        }
    }

    /// Everything in the files of the index of `label`.
    fn index_bytes(label: &str) -> Vec<u8> {
        std::fs::read_dir(db_dir_of(label))
            .unwrap()
            .flat_map(|file| std::fs::read(file.unwrap().path()).unwrap())
            .collect()
    }

    fn names_photo(bytes: &[u8]) -> bool {
        bytes.windows(9).any(|w| w == b"IMG_4711.")
    }

    /// CORE-2: after a switch of account without a sign out, nothing of the
    /// previous one can be read from the index files.
    #[tokio::test]
    async fn an_account_switch_leaves_no_old_names_in_the_index_files() {
        let label = "switch-overwrite";
        let mut server = mockito::Server::new_async().await;
        let _login = mock_login(&mut server).await;
        let core = logged_in_core(label, &server).await;
        seed_asset(&core, Space::Personal, 4711);
        assert!(names_photo(&index_bytes(label)), "there to begin with");
        let sign_in = |user: &str| {
            core.login(
                connection_to(server.url()),
                user.into(),
                "p".into(),
                None,
                None,
            )
        };
        sign_in("u").await.expect("the same user again");
        assert_eq!(core.asset_count(Space::Personal).unwrap(), 1, "kept");

        sign_in("bob").await.expect("bob signs in");
        assert!(!names_photo(&index_bytes(label)));
        assert!(!core.clear_marker.exists());
        seed_asset(&core, Space::Personal, 1);
        sign_in("bob").await.expect("bob again");
        assert_eq!(core.asset_count(Space::Personal).unwrap(), 1, "bob's stay");
    }

    /// A switch whose clear fails signs nobody in, and the next start repeats
    /// the clear.
    #[tokio::test]
    async fn an_account_switch_that_cannot_clear_signs_nobody_in() {
        let label = "switch-clear-fails";
        let mut server = mockito::Server::new_async().await;
        let _login = mock_login(&mut server).await;
        let core = logged_in_core(label, &server).await;
        seed_asset(&core, Space::Personal, 1);
        break_index(label);
        let bob = core.login(
            connection_to(server.url()),
            "bob".into(),
            "p".into(),
            None,
            None,
        );
        assert!(matches!(bob.await, Err(CoreError::Storage { .. })));
        assert!(core.live.lock().unwrap().is_none(), "nobody is signed in");
        assert!(core.clear_marker.exists(), "still due");
        drop(core);

        heal_index(label);
        let core = core_at(label);
        assert_eq!(core.asset_count(Space::Personal).unwrap(), 0);
        assert!(!core.clear_marker.exists());
    }

    /// Files that a quit in an earlier build left without an owner go at the
    /// next sign in.
    #[tokio::test]
    async fn a_sign_in_removes_files_that_nobody_owns() {
        let mut server = mockito::Server::new_async().await;
        let _login = mock_login(&mut server).await;
        let core = core_at("ownerless-files");
        let files = seed_caches(&core);
        core.login(
            connection_to(server.url()),
            "u".into(),
            "p".into(),
            None,
            None,
        )
        .await
        .expect("login");
        for file in files {
            assert!(!file.exists(), "{file:?} is still there");
        }
    }

    /// A download of the previous account that ends during the switch is
    /// refused, because its session goes before the caches are cleared.
    #[tokio::test]
    async fn an_account_switch_ends_the_old_session_before_it_clears() {
        let mut server = mockito::Server::new_async().await;
        let _login = mock_login(&mut server).await;
        let core = logged_in_core("switch-session", &server).await;
        let account = core.live_account().unwrap();
        let transport = Transport::new(&connection_to(server.url())).unwrap();
        core.bind_index_to_account(&transport, "u").unwrap();
        assert_eq!(core.live_account(), Some(account.clone()), "same account");

        core.bind_index_to_account(&transport, "bob").unwrap();
        let dir = std::path::Path::new(&core.cache_dir).join(THUMBS_DIR);
        let late = CacheFile::holding(&dir, b"LATE").unwrap();
        let kept = core.keep_in_cache(late, &dir.join("late"), &account);
        assert!(matches!(kept, Err(CoreError::Storage { .. })), "{kept:?}");
        assert_eq!(std::fs::read_dir(&dir).unwrap().count(), 0);
    }

    /// A downloaded original belongs to the signed in account and must not
    /// stay on disk after sign out.
    #[tokio::test]
    async fn sign_out_removes_downloaded_originals() {
        let mut server = mockito::Server::new_async().await;
        let _login = server
            .mock("POST", "/webapi/entry.cgi")
            .match_body(mockito::Matcher::Regex("method=login".into()))
            .with_status(200)
            .with_body(r#"{"success":true,"data":{"sid":"S"}}"#)
            .create_async()
            .await;
        let _dl = server
            .mock("GET", "/webapi/entry.cgi")
            .match_query(mockito::Matcher::UrlEncoded(
                "method".into(),
                "download".into(),
            ))
            .with_status(200)
            .with_header("content-type", "application/octet-stream")
            .with_body(b"ORIGINAL-BYTES")
            .create_async()
            .await;
        let core = logged_in_core("signout-originals", &server).await;
        let path = core
            .download_original(Space::Personal, 4242, "CK-SIGNOUT".into())
            .await
            .expect("download ok");
        assert!(std::path::Path::new(&path).exists());

        core.sign_out().await.expect("sign_out ok");
        assert!(
            !std::path::Path::new(&path).exists(),
            "the original must be gone after sign out: {path}"
        );
    }

    /// VC-4: the same when the next account signs in without a sign out in
    /// between. Signing in again as the same account keeps the file.
    #[tokio::test]
    async fn an_account_switch_removes_downloaded_originals() {
        let mut server = mockito::Server::new_async().await;
        let _login = server
            .mock("POST", "/webapi/entry.cgi")
            .match_body(mockito::Matcher::Regex("method=login".into()))
            .with_status(200)
            .with_body(r#"{"success":true,"data":{"sid":"S"}}"#)
            .create_async()
            .await;
        let _dl = server
            .mock("GET", "/webapi/entry.cgi")
            .match_query(mockito::Matcher::UrlEncoded(
                "method".into(),
                "download".into(),
            ))
            .with_status(200)
            .with_header("content-type", "application/octet-stream")
            .with_body(b"ORIGINAL-BYTES")
            .create_async()
            .await;
        let conn = || Connection {
            host: server.url(),
            verify_tls: true,
            pinned_cert_der: None,
            allow_untrusted_tls: false,
        };
        let core = core_at("switch-originals");
        core.login(conn(), "alice".into(), "p".into(), None, None)
            .await
            .expect("login alice");
        let path = core
            .download_original(Space::Personal, 4242, "CK-SWITCH".into())
            .await
            .expect("download ok");

        core.login(conn(), "alice".into(), "p".into(), None, None)
            .await
            .expect("login alice again");
        assert!(
            std::path::Path::new(&path).exists(),
            "the same account keeps its cached originals: {path}"
        );

        core.login(conn(), "bob".into(), "p".into(), None, None)
            .await
            .expect("login bob");
        assert!(
            !std::path::Path::new(&path).exists(),
            "alice's original must be gone once bob is signed in: {path}"
        );
    }

    /// Task 37 TDD: a thumbnail cache miss fetches the bytes over the network,
    /// writes them to the composite-key cache path, and returns both the path
    /// and the bytes.
    #[tokio::test]
    async fn thumbnail_cache_miss_fetches_and_writes_cache_file() {
        let mut server = mockito::Server::new_async().await;
        let _login = server
            .mock("POST", "/webapi/entry.cgi")
            .match_body(mockito::Matcher::Regex("method=login".into()))
            .with_status(200)
            .with_body(r#"{"success":true,"data":{"sid":"S"}}"#)
            .create_async()
            .await;
        let _info = server.mock("GET", "/webapi/query.cgi")
            .match_query(mockito::Matcher::Any)
            .with_status(200)
            .with_body(r#"{"success":true,"data":{"SYNO.Foto.Thumbnail":{"path":"entry.cgi","minVersion":1,"maxVersion":2}}}"#)
            .create_async().await;
        let _thumb = server
            .mock("GET", "/webapi/entry.cgi")
            .match_query(mockito::Matcher::AllOf(vec![
                mockito::Matcher::UrlEncoded("api".into(), "SYNO.Foto.Thumbnail".into()),
                mockito::Matcher::UrlEncoded("id".into(), "101".into()),
                mockito::Matcher::UrlEncoded("cache_key".into(), "CK1".into()),
            ]))
            .with_status(200)
            .with_header("content-type", "image/jpeg")
            .with_body(vec![0xFF, 0xD8, 0xFF])
            .expect(1)
            .create_async()
            .await;
        let core = core_at("thumb-miss");
        let conn = Connection {
            host: server.url(),
            verify_tls: true,
            pinned_cert_der: None,
            allow_untrusted_tls: false,
        };
        core.login(conn, "u".into(), "p".into(), None, None)
            .await
            .unwrap();
        core.probe_capabilities().await.unwrap();

        let data = core
            .thumbnail(
                Space::Personal,
                101,
                "CK1".into(),
                models::ThumbnailSize::Sm,
            )
            .await
            .expect("thumb ok");
        assert!(data.cached_path.contains("thumbs"));
        assert!(data.cached_path.ends_with(".jpg"));
        assert!(std::path::Path::new(&data.cached_path).exists());
        assert_eq!(data.bytes, vec![0xFF, 0xD8, 0xFF]);
        _thumb.assert_async().await;
    }

    /// Task 37 TDD: a second call with the SAME composite key (space, asset,
    /// size, cache_key) must be served entirely from disk, without a second
    /// network round trip. Proven by asserting the thumbnail mock received
    /// exactly one call total across both `thumbnail()` invocations.
    #[tokio::test]
    async fn thumbnail_cache_hit_skips_network() {
        let mut server = mockito::Server::new_async().await;
        let _login = server
            .mock("POST", "/webapi/entry.cgi")
            .match_body(mockito::Matcher::Regex("method=login".into()))
            .with_status(200)
            .with_body(r#"{"success":true,"data":{"sid":"S"}}"#)
            .create_async()
            .await;
        let _info = server.mock("GET", "/webapi/query.cgi")
            .match_query(mockito::Matcher::Any)
            .with_status(200)
            .with_body(r#"{"success":true,"data":{"SYNO.Foto.Thumbnail":{"path":"entry.cgi","minVersion":1,"maxVersion":2}}}"#)
            .create_async().await;
        let _thumb = server
            .mock("GET", "/webapi/entry.cgi")
            .match_query(mockito::Matcher::AllOf(vec![
                mockito::Matcher::UrlEncoded("api".into(), "SYNO.Foto.Thumbnail".into()),
                mockito::Matcher::UrlEncoded("id".into(), "202".into()),
                mockito::Matcher::UrlEncoded("cache_key".into(), "CK2".into()),
            ]))
            .with_status(200)
            .with_header("content-type", "image/jpeg")
            .with_body(vec![0xAA, 0xBB])
            .expect(1)
            .create_async()
            .await;
        let core = core_at("thumb-hit");
        let conn = Connection {
            host: server.url(),
            verify_tls: true,
            pinned_cert_der: None,
            allow_untrusted_tls: false,
        };
        core.login(conn, "u".into(), "p".into(), None, None)
            .await
            .unwrap();
        core.probe_capabilities().await.unwrap();

        let first = core
            .thumbnail(Space::Personal, 202, "CK2".into(), models::ThumbnailSize::M)
            .await
            .expect("first ok");
        let second = core
            .thumbnail(Space::Personal, 202, "CK2".into(), models::ThumbnailSize::M)
            .await
            .expect("second ok");
        assert_eq!(first.cached_path, second.cached_path);
        assert_eq!(second.bytes, vec![0xAA, 0xBB]);
        // The mock is `.expect(1)`: if the cache hit had reached the network
        // again, `.assert_async()` below would fail.
        _thumb.assert_async().await;
    }

    /// Task 37 TDD: a DIFFERENT cache_key for the same asset/size must miss
    /// the cache and re-fetch, proving the composite key includes cache_key
    /// rather than just (space, asset_id, size).
    #[tokio::test]
    async fn thumbnail_different_cache_key_invalidates_and_refetches() {
        let mut server = mockito::Server::new_async().await;
        let _login = server
            .mock("POST", "/webapi/entry.cgi")
            .match_body(mockito::Matcher::Regex("method=login".into()))
            .with_status(200)
            .with_body(r#"{"success":true,"data":{"sid":"S"}}"#)
            .create_async()
            .await;
        let _info = server.mock("GET", "/webapi/query.cgi")
            .match_query(mockito::Matcher::Any)
            .with_status(200)
            .with_body(r#"{"success":true,"data":{"SYNO.Foto.Thumbnail":{"path":"entry.cgi","minVersion":1,"maxVersion":2}}}"#)
            .create_async().await;
        let _thumb_ck1 = server
            .mock("GET", "/webapi/entry.cgi")
            .match_query(mockito::Matcher::AllOf(vec![
                mockito::Matcher::UrlEncoded("api".into(), "SYNO.Foto.Thumbnail".into()),
                mockito::Matcher::UrlEncoded("id".into(), "303".into()),
                mockito::Matcher::UrlEncoded("cache_key".into(), "CK-OLD".into()),
            ]))
            .with_status(200)
            .with_header("content-type", "image/jpeg")
            .with_body(vec![0x01])
            .expect(1)
            .create_async()
            .await;
        let _thumb_ck2 = server
            .mock("GET", "/webapi/entry.cgi")
            .match_query(mockito::Matcher::AllOf(vec![
                mockito::Matcher::UrlEncoded("api".into(), "SYNO.Foto.Thumbnail".into()),
                mockito::Matcher::UrlEncoded("id".into(), "303".into()),
                mockito::Matcher::UrlEncoded("cache_key".into(), "CK-NEW".into()),
            ]))
            .with_status(200)
            .with_header("content-type", "image/jpeg")
            .with_body(vec![0x02])
            .expect(1)
            .create_async()
            .await;
        let core = core_at("thumb-invalidate");
        let conn = Connection {
            host: server.url(),
            verify_tls: true,
            pinned_cert_der: None,
            allow_untrusted_tls: false,
        };
        core.login(conn, "u".into(), "p".into(), None, None)
            .await
            .unwrap();
        core.probe_capabilities().await.unwrap();

        let old = core
            .thumbnail(
                Space::Personal,
                303,
                "CK-OLD".into(),
                models::ThumbnailSize::Xl,
            )
            .await
            .expect("old ok");
        let new = core
            .thumbnail(
                Space::Personal,
                303,
                "CK-NEW".into(),
                models::ThumbnailSize::Xl,
            )
            .await
            .expect("new ok");
        assert_ne!(
            old.cached_path, new.cached_path,
            "a changed cache_key must produce a distinct cache path"
        );
        assert_eq!(old.bytes, vec![0x01]);
        assert_eq!(new.bytes, vec![0x02]);
        _thumb_ck1.assert_async().await;
        _thumb_ck2.assert_async().await;
    }

    /// Security fix: a `cache_key` containing path-traversal/path-separator
    /// bytes (as could arrive from a malformed or malicious NAS response)
    /// must not escape the cache directory. The filename is a hash of the
    /// composite key, so the raw `cache_key` never appears literally in the
    /// path; the resulting file's parent directory must still be exactly
    /// `{cache_dir}/thumbs`, and the fetch must still succeed (a hit/miss on
    /// the hashed path, not a filesystem error or an escape).
    #[tokio::test]
    async fn thumbnail_cache_key_with_path_traversal_stays_inside_cache_dir() {
        let mut server = mockito::Server::new_async().await;
        let _login = server
            .mock("POST", "/webapi/entry.cgi")
            .match_body(mockito::Matcher::Regex("method=login".into()))
            .with_status(200)
            .with_body(r#"{"success":true,"data":{"sid":"S"}}"#)
            .create_async()
            .await;
        let _info = server.mock("GET", "/webapi/query.cgi")
            .match_query(mockito::Matcher::Any)
            .with_status(200)
            .with_body(r#"{"success":true,"data":{"SYNO.Foto.Thumbnail":{"path":"entry.cgi","minVersion":1,"maxVersion":2}}}"#)
            .create_async().await;
        let malicious_key = "../../../../../../tmp/evil";
        let _thumb = server
            .mock("GET", "/webapi/entry.cgi")
            .match_query(mockito::Matcher::AllOf(vec![
                mockito::Matcher::UrlEncoded("api".into(), "SYNO.Foto.Thumbnail".into()),
                mockito::Matcher::UrlEncoded("id".into(), "404".into()),
                mockito::Matcher::UrlEncoded("cache_key".into(), malicious_key.into()),
            ]))
            .with_status(200)
            .with_header("content-type", "image/jpeg")
            .with_body(vec![0x99])
            .expect(1)
            .create_async()
            .await;
        let core = core_at("thumb-traversal");
        let conn = Connection {
            host: server.url(),
            verify_tls: true,
            pinned_cert_der: None,
            allow_untrusted_tls: false,
        };
        core.login(conn, "u".into(), "p".into(), None, None)
            .await
            .unwrap();
        core.probe_capabilities().await.unwrap();

        let data = core
            .thumbnail(
                Space::Personal,
                404,
                malicious_key.into(),
                models::ThumbnailSize::Sm,
            )
            .await
            .expect("thumb ok even with a hostile cache_key");
        assert_eq!(data.bytes, vec![0x99]);

        let written = std::path::Path::new(&data.cached_path);
        assert!(
            written.exists(),
            "cache file must exist at the returned path"
        );
        let expected_dir = std::path::Path::new(&core.cache_dir).join("thumbs");
        assert_eq!(
            written.parent().unwrap().canonicalize().unwrap(),
            expected_dir.canonicalize().unwrap(),
            "cache_key must never be able to steer the file outside {{cache_dir}}/thumbs"
        );
        // The raw cache_key must never appear literally in the path: proof
        // that the filename is derived from a hash, not string interpolation.
        assert!(
            !data.cached_path.contains(".."),
            "path must not contain traversal segments"
        );
        assert!(
            !data.cached_path.contains("evil"),
            "the raw cache_key content must not appear literally in the cache path"
        );
        _thumb.assert_async().await;
    }

    /// Task 37 TDD: fail-closed when no session is held; no network hit.
    #[tokio::test]
    async fn thumbnail_without_login_returns_auth_error() {
        let core = core_at("thumb-no-login");
        let err = core
            .thumbnail(Space::Personal, 1, "CK".into(), models::ThumbnailSize::Sm)
            .await
            .unwrap_err();
        assert!(matches!(err, CoreError::Auth { .. }), "got {err:?}");
    }

    /// Task 37 TDD: download_original fetches full-resolution bytes and
    /// writes them to a path it returns; read-only, no NAS write.
    #[tokio::test]
    async fn download_original_returns_path_to_downloaded_bytes() {
        let mut server = mockito::Server::new_async().await;
        let _login = server
            .mock("POST", "/webapi/entry.cgi")
            .match_body(mockito::Matcher::Regex("method=login".into()))
            .with_status(200)
            .with_body(r#"{"success":true,"data":{"sid":"S"}}"#)
            .create_async()
            .await;
        let _info = server.mock("GET", "/webapi/query.cgi")
            .match_query(mockito::Matcher::Any)
            .with_status(200)
            .with_body(r#"{"success":true,"data":{"SYNO.Foto.Download":{"path":"entry.cgi","minVersion":1,"maxVersion":2}}}"#)
            .create_async().await;
        let _dl = server
            .mock("GET", "/webapi/entry.cgi")
            .match_query(mockito::Matcher::AllOf(vec![
                mockito::Matcher::UrlEncoded("api".into(), "SYNO.Foto.Download".into()),
                mockito::Matcher::UrlEncoded("method".into(), "download".into()),
            ]))
            .with_status(200)
            .with_header("content-type", "application/octet-stream")
            .with_body(b"ORIGINAL-BYTES")
            .create_async()
            .await;
        let core = core_at("download-ok");
        let conn = Connection {
            host: server.url(),
            verify_tls: true,
            pinned_cert_der: None,
            allow_untrusted_tls: false,
        };
        core.login(conn, "u".into(), "p".into(), None, None)
            .await
            .unwrap();
        core.probe_capabilities().await.unwrap();

        let path = core
            .download_original(Space::Personal, 101, "CK1".into())
            .await
            .expect("download ok");
        assert!(std::path::Path::new(&path).exists());
        let bytes = std::fs::read(&path).unwrap();
        assert_eq!(bytes, b"ORIGINAL-BYTES".to_vec());
    }

    /// Task 37 TDD: a JSON error envelope from the download endpoint maps to
    /// a CoreError via `map_binary_or_error`, not a panic or silent success.
    #[tokio::test]
    async fn download_original_json_error_maps_to_core_error() {
        let mut server = mockito::Server::new_async().await;
        let _login = server
            .mock("POST", "/webapi/entry.cgi")
            .match_body(mockito::Matcher::Regex("method=login".into()))
            .with_status(200)
            .with_body(r#"{"success":true,"data":{"sid":"S"}}"#)
            .create_async()
            .await;
        let _info = server.mock("GET", "/webapi/query.cgi")
            .match_query(mockito::Matcher::Any)
            .with_status(200)
            .with_body(r#"{"success":true,"data":{"SYNO.Foto.Download":{"path":"entry.cgi","minVersion":1,"maxVersion":2}}}"#)
            .create_async().await;
        let _dl = server
            .mock("GET", "/webapi/entry.cgi")
            .match_query(mockito::Matcher::AllOf(vec![
                mockito::Matcher::UrlEncoded("api".into(), "SYNO.Foto.Download".into()),
                mockito::Matcher::UrlEncoded("method".into(), "download".into()),
            ]))
            .with_status(200)
            .with_header("content-type", "application/json")
            .with_body(r#"{"success":false,"error":{"code":400}}"#)
            .create_async()
            .await;
        let core = core_at("download-err");
        let conn = Connection {
            host: server.url(),
            verify_tls: true,
            pinned_cert_der: None,
            allow_untrusted_tls: false,
        };
        core.login(conn, "u".into(), "p".into(), None, None)
            .await
            .unwrap();
        core.probe_capabilities().await.unwrap();

        let err = core
            .download_original(Space::Personal, 101, "CK1".into())
            .await
            .unwrap_err();
        assert!(matches!(err, CoreError::Auth { .. }), "got {err:?}");
    }

    /// Task 37 TDD: fail-closed when no session is held; no network hit.
    #[tokio::test]
    async fn download_original_without_login_returns_auth_error() {
        let core = core_at("download-no-login");
        let err = core
            .download_original(Space::Personal, 1, "CK".into())
            .await
            .unwrap_err();
        assert!(matches!(err, CoreError::Auth { .. }), "got {err:?}");
    }

    fn video_asset(unit_id: i64, cache_key: &str) -> Asset {
        Asset {
            id: unit_id - 5000,
            unit_id,
            cache_key: cache_key.to_string(),
            filename: "IMG_0100.MOV".to_string(),
            media_kind: models::MediaKind::Video,
            taken_at: Some(1_700_000_000),
            added_at: None,
            width: Some(1920),
            height: Some(1080),
            file_size: Some(10_000_000),
            space: Space::Personal,
            server_version: Some(1),
            ..Default::default()
        }
    }

    /// video_playback_source downloads the original the same way
    /// download_original does and reports it back as LocalFile, the
    /// confirmed approach per the probe findings (no working Streaming
    /// method was found on the real NAS).
    #[tokio::test]
    async fn video_playback_source_returns_local_file_for_downloaded_bytes() {
        let mut server = mockito::Server::new_async().await;
        let _login = server
            .mock("POST", "/webapi/entry.cgi")
            .match_body(mockito::Matcher::Regex("method=login".into()))
            .with_status(200)
            .with_body(r#"{"success":true,"data":{"sid":"S"}}"#)
            .create_async()
            .await;
        let _info = server.mock("GET", "/webapi/query.cgi")
            .match_query(mockito::Matcher::Any)
            .with_status(200)
            .with_body(r#"{"success":true,"data":{"SYNO.Foto.Download":{"path":"entry.cgi","minVersion":1,"maxVersion":2}}}"#)
            .create_async().await;
        let _dl = server
            .mock("GET", "/webapi/entry.cgi")
            .match_query(mockito::Matcher::AllOf(vec![
                mockito::Matcher::UrlEncoded("api".into(), "SYNO.Foto.Download".into()),
                mockito::Matcher::UrlEncoded("method".into(), "download".into()),
            ]))
            .with_status(200)
            .with_header("content-type", "video/quicktime")
            .with_body(b"FAKE-MOV-BYTES")
            .create_async()
            .await;
        let core = core_at("video-playback-ok");
        let conn = Connection {
            host: server.url(),
            verify_tls: true,
            pinned_cert_der: None,
            allow_untrusted_tls: false,
        };
        core.login(conn, "u".into(), "p".into(), None, None)
            .await
            .unwrap();
        core.probe_capabilities().await.unwrap();

        let asset = video_asset(202, "CK-VIDEO");
        let source = core
            .video_playback_source(Space::Personal, asset)
            .await
            .expect("video playback source ok");
        match source {
            VideoPlaybackSource::LocalFile { path } => {
                assert!(std::path::Path::new(&path).exists());
                let bytes = std::fs::read(&path).unwrap();
                assert_eq!(bytes, b"FAKE-MOV-BYTES".to_vec());
            }
            VideoPlaybackSource::Url { url } => panic!("expected LocalFile, got Url({url})"),
        }
    }

    /// A download failure (JSON error envelope) propagates through
    /// video_playback_source exactly like it does through download_original,
    /// rather than being swallowed or turned into a different error shape.
    #[tokio::test]
    async fn video_playback_source_propagates_download_error() {
        let mut server = mockito::Server::new_async().await;
        let _login = server
            .mock("POST", "/webapi/entry.cgi")
            .match_body(mockito::Matcher::Regex("method=login".into()))
            .with_status(200)
            .with_body(r#"{"success":true,"data":{"sid":"S"}}"#)
            .create_async()
            .await;
        let _info = server.mock("GET", "/webapi/query.cgi")
            .match_query(mockito::Matcher::Any)
            .with_status(200)
            .with_body(r#"{"success":true,"data":{"SYNO.Foto.Download":{"path":"entry.cgi","minVersion":1,"maxVersion":2}}}"#)
            .create_async().await;
        let _dl = server
            .mock("GET", "/webapi/entry.cgi")
            .match_query(mockito::Matcher::AllOf(vec![
                mockito::Matcher::UrlEncoded("api".into(), "SYNO.Foto.Download".into()),
                mockito::Matcher::UrlEncoded("method".into(), "download".into()),
            ]))
            .with_status(200)
            .with_header("content-type", "application/json")
            .with_body(r#"{"success":false,"error":{"code":400}}"#)
            .create_async()
            .await;
        let core = core_at("video-playback-err");
        let conn = Connection {
            host: server.url(),
            verify_tls: true,
            pinned_cert_der: None,
            allow_untrusted_tls: false,
        };
        core.login(conn, "u".into(), "p".into(), None, None)
            .await
            .unwrap();
        core.probe_capabilities().await.unwrap();

        let asset = video_asset(202, "CK-VIDEO");
        let err = core
            .video_playback_source(Space::Personal, asset)
            .await
            .unwrap_err();
        assert!(matches!(err, CoreError::Auth { .. }), "got {err:?}");
    }

    /// Fail-closed when no session is held; no network hit, same discipline
    /// as download_original_without_login_returns_auth_error.
    #[tokio::test]
    async fn video_playback_source_without_login_returns_auth_error() {
        let core = core_at("video-playback-no-login");
        let asset = video_asset(1, "CK");
        let err = core
            .video_playback_source(Space::Personal, asset)
            .await
            .unwrap_err();
        assert!(matches!(err, CoreError::Auth { .. }), "got {err:?}");
    }

    /// The FFI surface the Swift UI will call for trust-on-first-use: given a
    /// bare host, `fetch_certificate` returns a `CertInfo` with the DER, a
    /// 64-hex-char SHA-256 fingerprint, and a subject string, with no session
    /// required at all (this can be called before any login).
    #[tokio::test]
    async fn fetch_certificate_returns_cert_info_for_a_real_tls_server() {
        let rcgen::CertifiedKey { cert, signing_key } =
            rcgen::generate_simple_self_signed(vec!["127.0.0.1".to_string()])
                .expect("self-signed cert generates");
        let cert_der = cert.der().to_vec();
        let key_der = signing_key.serialize_der();
        #[allow(deprecated)] // see `crypto_provider` in transport.rs
        let server_config = rustls::ServerConfig::builder()
            .with_no_client_auth()
            .with_single_cert(
                vec![rustls_pki_types::CertificateDer::from(cert_der.clone())],
                rustls_pki_types::PrivateKeyDer::try_from(key_der).expect("key parses"),
            )
            .expect("server config builds");
        let acceptor = tokio_rustls::TlsAcceptor::from(std::sync::Arc::new(server_config));
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0")
            .await
            .expect("listener binds");
        let addr = listener.local_addr().expect("listener has an addr");
        tokio::spawn(async move {
            loop {
                let Ok((stream, _)) = listener.accept().await else {
                    return;
                };
                let acceptor = acceptor.clone();
                tokio::spawn(async move {
                    let _ = acceptor.accept(stream).await;
                });
            }
        });

        let core = core_at("fetch-cert");
        let info = core
            .fetch_certificate(format!("{}:{}", addr.ip(), addr.port()))
            .await
            .expect("fetch_certificate should succeed against a real TLS server");
        assert_eq!(info.der, cert_der);
        assert_eq!(info.sha256_hex.len(), 64);
        assert!(!info.subject.is_empty());
    }

    /// End-to-end (through `PhotosCore::login`, not just `synology_api::auth`
    /// directly): a login with otp captures the device token onto the
    /// returned `Session`, and passing that token back into a later `login`
    /// call succeeds without supplying otp again.
    #[tokio::test]
    async fn login_round_trips_device_token_through_the_core_facade() {
        let mut server = mockito::Server::new_async().await;
        let _first = server
            .mock("POST", "/webapi/entry.cgi")
            .match_body(mockito::Matcher::Regex("otp_code=999999".into()))
            .with_status(200)
            .with_body(r#"{"success":true,"data":{"sid":"SID-1","did":"CORE-DEVICE-TOKEN"}}"#)
            .create_async()
            .await;
        let core = core_at("device-token-roundtrip");
        let conn = Connection {
            host: server.url(),
            verify_tls: true,
            pinned_cert_der: None,
            allow_untrusted_tls: false,
        };
        let session = core
            .login(
                conn.clone(),
                "photouser".into(),
                "pw".into(),
                Some("999999".into()),
                None,
            )
            .await
            .expect("first login with otp ok");
        assert_eq!(session.device_did.as_deref(), Some("CORE-DEVICE-TOKEN"));

        // Trap: the second login must not need to send otp_code again.
        let _trap = server
            .mock("POST", "/webapi/entry.cgi")
            .match_body(mockito::Matcher::Regex("otp_code".into()))
            .expect(0)
            .create_async()
            .await;
        let _second = server
            .mock("POST", "/webapi/entry.cgi")
            .match_body(mockito::Matcher::Regex("did=CORE-DEVICE-TOKEN".into()))
            .with_status(200)
            .with_body(r#"{"success":true,"data":{"sid":"SID-2"}}"#)
            .create_async()
            .await;
        let session2 = core
            .login(
                conn,
                "photouser".into(),
                "pw".into(),
                None,
                session.device_did.clone(),
            )
            .await
            .expect("second login with stored device token should succeed without otp");
        assert_eq!(session2.sid, "SID-2");
        _trap.assert_async().await;
    }

    /// Logs a core in against `server` with a trivial capability probe so
    /// `discovery_call_context` has a `Live` to read. Shared by every
    /// discovery-facade test below.
    /// Mock an EMPTY File Station listing of `folder`: no name clash before a
    /// restore, and "the file has left the recycle bin" after a restore or
    /// permanent delete.
    async fn mock_empty_fs_folder(
        server: &mut mockito::ServerGuard,
        folder: &str,
    ) -> mockito::Mock {
        server
            .mock("GET", "/webapi/entry.cgi")
            .match_query(mockito::Matcher::AllOf(vec![
                mockito::Matcher::UrlEncoded("api".into(), "SYNO.FileStation.List".into()),
                mockito::Matcher::UrlEncoded("folder_path".into(), folder.into()),
            ]))
            .with_status(200)
            .with_header("content-type", "application/json")
            .with_body(r#"{"success":true,"data":{"files":[]}}"#)
            .create_async()
            .await
    }

    async fn logged_in_core(label: &str, server: &mockito::ServerGuard) -> Arc<PhotosCore> {
        let core = core_at(label);
        let conn = Connection {
            host: server.url(),
            verify_tls: true,
            pinned_cert_der: None,
            allow_untrusted_tls: false,
        };
        core.login(conn, "u".into(), "p".into(), None, None)
            .await
            .expect("login ok");
        core
    }

    #[tokio::test]
    async fn fetch_people_hits_the_nas_and_returns_real_shape() {
        let mut server = mockito::Server::new_async().await;
        let _login = server
            .mock("POST", "/webapi/entry.cgi")
            .match_body(mockito::Matcher::Regex("method=login".into()))
            .with_status(200)
            .with_body(r#"{"success":true,"data":{"sid":"S"}}"#)
            .create_async()
            .await;
        let _people = server.mock("GET", "/webapi/entry.cgi")
            .match_query(mockito::Matcher::UrlEncoded("api".into(), "SYNO.Foto.Browse.Person".into()))
            .with_status(200)
            .with_body(r#"{"success":true,"data":{"list":[{"cover":39646,"id":12279,"item_count":23,"name":"","show":true}]}}"#)
            .create_async().await;
        let core = logged_in_core("fetch-people", &server).await;
        let people = core.fetch_people(0, 50).await.expect("fetch_people ok");
        assert_eq!(people.len(), 1);
        assert_eq!(people[0].id, 12279);
        assert!(people[0].name.is_empty());
    }

    #[tokio::test]
    async fn fetch_places_hits_the_nas_and_returns_real_shape() {
        let mut server = mockito::Server::new_async().await;
        let _login = server
            .mock("POST", "/webapi/entry.cgi")
            .match_body(mockito::Matcher::Regex("method=login".into()))
            .with_status(200)
            .with_body(r#"{"success":true,"data":{"sid":"S"}}"#)
            .create_async()
            .await;
        let _places = server.mock("GET", "/webapi/entry.cgi")
            .match_query(mockito::Matcher::UrlEncoded("api".into(), "SYNO.Foto.Browse.Geocoding".into()))
            .with_status(200)
            .with_body(r#"{"success":true,"data":{"list":[{"country":"Norway","country_id":1,"first_level":"Oslo","id":762,"item_count":10,"name":"Grunerlokka, Oslo","second_level":"Grunerlokka"}]}}"#)
            .create_async().await;
        let core = logged_in_core("fetch-places", &server).await;
        let places = core.fetch_places(0, 50).await.expect("fetch_places ok");
        assert_eq!(places.len(), 1);
        assert_eq!(places[0].country, "Norway");
    }

    #[tokio::test]
    async fn fetch_subjects_hits_the_nas_and_returns_real_shape() {
        let mut server = mockito::Server::new_async().await;
        let _login = server
            .mock("POST", "/webapi/entry.cgi")
            .match_body(mockito::Matcher::Regex("method=login".into()))
            .with_status(200)
            .with_body(r#"{"success":true,"data":{"sid":"S"}}"#)
            .create_async()
            .await;
        let _concept = server.mock("GET", "/webapi/entry.cgi")
            .match_query(mockito::Matcher::UrlEncoded("api".into(), "SYNO.Foto.Browse.Concept".into()))
            .with_status(200)
            .with_body(r#"{"success":true,"data":{"list":[{"display_threshold":1,"id":103,"item_count":2,"name":"Food","sort_index":10,"visibility":true}]}}"#)
            .create_async().await;
        let core = logged_in_core("fetch-subjects", &server).await;
        let subjects = core.fetch_subjects(0, 50).await.expect("fetch_subjects ok");
        assert_eq!(subjects.len(), 1);
        assert_eq!(subjects[0].name, "Food");
    }

    #[tokio::test]
    async fn fetch_tags_returns_empty_list_cleanly() {
        let mut server = mockito::Server::new_async().await;
        let _login = server
            .mock("POST", "/webapi/entry.cgi")
            .match_body(mockito::Matcher::Regex("method=login".into()))
            .with_status(200)
            .with_body(r#"{"success":true,"data":{"sid":"S"}}"#)
            .create_async()
            .await;
        let _tags = server
            .mock("GET", "/webapi/entry.cgi")
            .match_query(mockito::Matcher::UrlEncoded(
                "api".into(),
                "SYNO.Foto.Browse.GeneralTag".into(),
            ))
            .with_status(200)
            .with_body(r#"{"success":true,"data":{"list":[]}}"#)
            .create_async()
            .await;
        let core = logged_in_core("fetch-tags", &server).await;
        let tags = core.fetch_tags(0, 50).await.expect("fetch_tags ok");
        assert!(
            tags.is_empty(),
            "no tags exist yet on this NAS; must decode to an empty list, not error"
        );
    }

    #[tokio::test]
    async fn fetch_assets_for_person_sends_bare_int_person_id() {
        let mut server = mockito::Server::new_async().await;
        let _login = server
            .mock("POST", "/webapi/entry.cgi")
            .match_body(mockito::Matcher::Regex("method=login".into()))
            .with_status(200)
            .with_body(r#"{"success":true,"data":{"sid":"S"}}"#)
            .create_async()
            .await;
        let _filtered = server.mock("GET", "/webapi/entry.cgi")
            .match_query(mockito::Matcher::AllOf(vec![
                mockito::Matcher::UrlEncoded("api".into(), "SYNO.Foto.Browse.Item".into()),
                mockito::Matcher::UrlEncoded("person_id".into(), "12279".into()),
            ]))
            .with_status(200)
            .with_body(r#"{"success":true,"data":{"list":[{"id":73501,"filename":"IMG_1664.JPG","type":"photo","additional":{"thumbnail":{"cache_key":"CK1","unit_id":55847}}}]}}"#)
            .create_async().await;
        let core = logged_in_core("fetch-assets-for-person", &server).await;
        let assets = core
            .fetch_assets_for(DiscoveryCollection::Person { id: 12279 }, 0, 50)
            .await
            .expect("fetch_assets_for person ok");
        assert_eq!(assets.len(), 1);
        assert_eq!(assets[0].unit_id, 55847);
    }

    #[tokio::test]
    async fn fetch_assets_for_asks_favorites_at_v7_and_subjects_at_v4() {
        let mut server = mockito::Server::new_async().await;
        let _login = server
            .mock("POST", "/webapi/entry.cgi")
            .match_body(mockito::Matcher::Regex("method=login".into()))
            .with_status(200)
            .with_body(r#"{"success":true,"data":{"sid":"S"}}"#)
            .create_async()
            .await;
        let mut page = |method: &str, version: &str, param: &str, value: &str, id: i64| {
            server
                .mock("GET", "/webapi/entry.cgi")
                .match_query(mockito::Matcher::AllOf(vec![
                    mockito::Matcher::UrlEncoded("method".into(), method.into()),
                    mockito::Matcher::UrlEncoded("version".into(), version.into()),
                    mockito::Matcher::UrlEncoded(param.into(), value.into()),
                ]))
                .with_status(200)
                .with_body(format!(
                    r#"{{"success":true,"data":{{"list":[{{"id":{id},"filename":"a.jpg","type":"photo","additional":{{"thumbnail":{{"cache_key":"CK","unit_id":5}}}}}}]}}}}"#
                ))
                .create()
        };
        let _favorites = page("list_with_filter", "7", "favorite", "[true]", 1);
        let _subject = page("list", "4", "concept_id", "31", 2);
        let core = logged_in_core("fetch-assets-for-favorites", &server).await;
        for (collection, id) in [
            (DiscoveryCollection::Favorites, 1),
            (DiscoveryCollection::Subject { id: 31 }, 2),
        ] {
            let assets = core
                .fetch_assets_for(collection, 0, 50)
                .await
                .expect("fetch_assets_for ok");
            assert_eq!(assets.iter().map(|a| a.id).collect::<Vec<_>>(), [id]);
        }
    }

    /// An older Synology Photos does not know these filters: the caller gets
    /// the reason, and no request that means something else is sent.
    #[tokio::test]
    async fn fetch_assets_for_refuses_a_filter_the_nas_is_too_old_for() {
        let mut server = mockito::Server::new_async().await;
        let _login = server
            .mock("POST", "/webapi/entry.cgi")
            .match_body(mockito::Matcher::Regex("method=login".into()))
            .with_status(200)
            .with_body(r#"{"success":true,"data":{"sid":"S"}}"#)
            .create_async()
            .await;
        let list = server
            .mock("GET", "/webapi/entry.cgi")
            .match_query(mockito::Matcher::Any)
            .with_status(200)
            .with_body(r#"{"success":true,"data":{"list":[]}}"#)
            .expect(3)
            .create_async()
            .await;
        let core = logged_in_core("fetch-assets-for-old-nas", &server).await;
        let subject = || DiscoveryCollection::Subject { id: 31 };
        for (max_version, collection, supported) in [
            (6, DiscoveryCollection::Favorites, false),
            (7, DiscoveryCollection::Favorites, true),
            (3, subject(), false),
            (4, subject(), true),
            (3, DiscoveryCollection::Person { id: 1 }, true),
        ] {
            core.live.lock().unwrap().as_mut().unwrap().capabilities = vec![ApiCapability {
                name: "SYNO.Foto.Browse.Item".into(),
                path: "entry.cgi".into(),
                min_version: 1,
                max_version,
            }];
            let result = core.fetch_assets_for(collection, 0, 50).await;
            if supported {
                assert!(result.is_ok(), "max {max_version}: {result:?}");
            } else {
                assert!(
                    matches!(&result, Err(CoreError::CapabilityUnavailable { api }) if api == "SYNO.Foto.Browse.Item"),
                    "max {max_version}: {result:?}"
                );
            }
        }
        list.assert_async().await;
    }

    /// The answer to one kind of write.
    async fn write_mock(
        server: &mut mockito::ServerGuard,
        fields: &[(&str, &str)],
        answer: &str,
    ) -> mockito::Mock {
        server
            .mock("POST", "/webapi/entry.cgi")
            .match_body(mockito::Matcher::AllOf(
                fields
                    .iter()
                    .map(|(k, v)| mockito::Matcher::UrlEncoded(k.to_string(), v.to_string()))
                    .collect(),
            ))
            .with_body(answer)
            .create_async()
            .await
    }

    #[tokio::test]
    async fn album_changes_reach_the_nas() {
        let mut server = mockito::Server::new_async().await;
        let normal = ("api", "SYNO.Foto.Browse.NormalAlbum");
        let ok = r#"{"success":true}"#;
        let create = write_mock(
            &mut server,
            &[
                normal,
                ("method", "create"),
                ("name", "Trip"),
                ("item", "[]"),
            ],
            r#"{"success":true,"data":{"album":{"id":9,"name":"Trip","item_count":0}}}"#,
        )
        .await;
        let add = write_mock(
            &mut server,
            &[
                normal,
                ("method", "add_item"),
                ("id", "9"),
                ("item", "[1,2]"),
            ],
            r#"{"success":true,"data":{"error_list":[]}}"#,
        )
        .await;
        let remove = write_mock(
            &mut server,
            &[
                normal,
                ("method", "delete_item"),
                ("id", "9"),
                ("item", "[2]"),
            ],
            ok,
        )
        .await;
        let delete = write_mock(
            &mut server,
            &[
                ("api", "SYNO.Foto.Browse.Album"),
                ("method", "delete"),
                ("id", "[9]"),
            ],
            ok,
        )
        .await;
        let _login = mock_login(&mut server).await;
        let core = logged_in_core("album-changes", &server).await;
        let album = core.create_album("Trip".into()).await.expect("create ok");
        assert_eq!((album.id, album.name.as_str()), (9, "Trip"));
        core.add_to_album(9, vec![1, 2]).await.expect("add ok");
        core.remove_from_album(9, vec![2]).await.expect("remove ok");
        core.delete_album(9).await.expect("delete ok");
        for call in [create, add, remove, delete] {
            call.assert_async().await;
        }
    }

    #[tokio::test]
    async fn a_long_list_goes_out_in_parts_and_stops_at_the_first_error() {
        let mut server = mockito::Server::new_async().await;
        let ids: Vec<i64> = (1..=WRITE_BATCH as i64 * 2 + 1).collect();
        let list = |ids: &[i64]| format!("{ids:?}").replace(' ', "");
        let parts: Vec<String> = ids.chunks(WRITE_BATCH).map(list).collect();
        assert_eq!(parts.len(), 3);
        let method = ("method", "set_favorite");
        let ok = r#"{"success":true}"#;
        let first = write_mock(&mut server, &[method, ("id", &parts[0])], ok).await;
        let second = write_mock(
            &mut server,
            &[method, ("id", &parts[1])],
            r#"{"success":false,"error":{"code":105}}"#,
        )
        .await;
        let third = write_mock(&mut server, &[method, ("id", &parts[2])], ok).await;
        let _login = mock_login(&mut server).await;
        let core = logged_in_core("write-parts", &server).await;
        assert!(core.set_favorite(ids, true).await.is_err());
        first.assert_async().await;
        second.assert_async().await;
        assert!(!third.matched());
    }

    #[tokio::test]
    async fn set_favorite_is_refused_when_the_nas_is_too_old() {
        let mut server = mockito::Server::new_async().await;
        let call = write_mock(
            &mut server,
            &[
                ("method", "set_favorite"),
                ("version", "7"),
                ("id", "[4]"),
                ("favorite", "false"),
            ],
            r#"{"success":true}"#,
        )
        .await;
        let _login = mock_login(&mut server).await;
        let core = logged_in_core("favorite-old-nas", &server).await;
        for (max_version, supported) in [(6, false), (7, true)] {
            core.live.lock().unwrap().as_mut().unwrap().capabilities = vec![ApiCapability {
                name: "SYNO.Foto.Browse.Item".into(),
                path: "entry.cgi".into(),
                min_version: 1,
                max_version,
            }];
            let result = core.set_favorite(vec![4], false).await;
            if supported {
                result.expect("set_favorite ok");
            } else {
                assert!(
                    matches!(&result, Err(CoreError::CapabilityUnavailable { api }) if api == "SYNO.Foto.Browse.Item"),
                    "{result:?}"
                );
            }
        }
        call.assert_async().await;
    }

    #[tokio::test]
    async fn search_assets_sends_list_item_method_and_keyword_param() {
        let mut server = mockito::Server::new_async().await;
        let _login = server
            .mock("POST", "/webapi/entry.cgi")
            .match_body(mockito::Matcher::Regex("method=login".into()))
            .with_status(200)
            .with_body(r#"{"success":true,"data":{"sid":"S"}}"#)
            .create_async()
            .await;
        let _search = server.mock("GET", "/webapi/entry.cgi")
            .match_query(mockito::Matcher::AllOf(vec![
                mockito::Matcher::UrlEncoded("api".into(), "SYNO.Foto.Search.Search".into()),
                mockito::Matcher::UrlEncoded("method".into(), "list_item".into()),
                mockito::Matcher::UrlEncoded("keyword".into(), "food".into()),
            ]))
            .with_status(200)
            .with_body(r#"{"success":true,"data":{"list":[{"id":73507,"filename":"IMG_1619.JPG","type":"live","additional":{"thumbnail":{"cache_key":"55853_1480101974","unit_id":55853}}}]}}"#)
            .create_async().await;
        let core = logged_in_core("search-assets", &server).await;
        let assets = core
            .search_assets("food".to_string(), 0, 50)
            .await
            .expect("search_assets ok");
        assert_eq!(assets.len(), 1);
        assert_eq!(assets[0].unit_id, 55853);
    }

    #[tokio::test]
    async fn search_assets_returns_empty_list_cleanly_on_no_match() {
        let mut server = mockito::Server::new_async().await;
        let _login = server
            .mock("POST", "/webapi/entry.cgi")
            .match_body(mockito::Matcher::Regex("method=login".into()))
            .with_status(200)
            .with_body(r#"{"success":true,"data":{"sid":"S"}}"#)
            .create_async()
            .await;
        let _search = server
            .mock("GET", "/webapi/entry.cgi")
            .match_query(mockito::Matcher::UrlEncoded(
                "keyword".into(),
                "zzzznosuchthing123".into(),
            ))
            .with_status(200)
            .with_body(r#"{"success":true,"data":{"list":[]}}"#)
            .create_async()
            .await;
        let core = logged_in_core("search-assets-empty", &server).await;
        let assets = core
            .search_assets("zzzznosuchthing123".to_string(), 0, 50)
            .await
            .expect("search_assets ok");
        assert!(
            assets.is_empty(),
            "a keyword with no matches must decode to an empty list, not error"
        );
    }

    #[tokio::test]
    async fn search_assets_filtered_sends_start_and_end_time() {
        let mut server = mockito::Server::new_async().await;
        let _login = server
            .mock("POST", "/webapi/entry.cgi")
            .match_body(mockito::Matcher::Regex("method=login".into()))
            .with_status(200)
            .with_body(r#"{"success":true,"data":{"sid":"S"}}"#)
            .create_async()
            .await;
        let _search = server.mock("GET", "/webapi/entry.cgi")
            .match_query(mockito::Matcher::AllOf(vec![
                mockito::Matcher::UrlEncoded("api".into(), "SYNO.Foto.Search.Search".into()),
                mockito::Matcher::UrlEncoded("keyword".into(), "IMG".into()),
                mockito::Matcher::UrlEncoded("start_time".into(), "1400000000".into()),
                mockito::Matcher::UrlEncoded("end_time".into(), "1500000000".into()),
            ]))
            .with_status(200)
            .with_body(r#"{"success":true,"data":{"list":[{"id":73459,"filename":"IMG_1910.JPG","type":"photo","additional":{"thumbnail":{"cache_key":"CK1","unit_id":1001}}}]}}"#)
            .create_async().await;
        let core = logged_in_core("search-assets-filtered", &server).await;
        let filters = SearchFilters {
            start_time: Some(1_400_000_000),
            end_time: Some(1_500_000_000),
        };
        let assets = core
            .search_assets_filtered("IMG".to_string(), filters, 0, 50)
            .await
            .expect("search_assets_filtered ok");
        assert_eq!(assets.len(), 1);
        assert_eq!(assets[0].unit_id, 1001);
    }

    #[tokio::test]
    async fn search_assets_filtered_with_default_filters_matches_plain_search() {
        let mut server = mockito::Server::new_async().await;
        let _login = server
            .mock("POST", "/webapi/entry.cgi")
            .match_body(mockito::Matcher::Regex("method=login".into()))
            .with_status(200)
            .with_body(r#"{"success":true,"data":{"sid":"S"}}"#)
            .create_async()
            .await;
        let _search = server
            .mock("GET", "/webapi/entry.cgi")
            .match_query(mockito::Matcher::AllOf(vec![mockito::Matcher::UrlEncoded(
                "keyword".into(),
                "IMG".into(),
            )]))
            .match_request(|req| {
                !req.path_and_query().contains("start_time")
                    && !req.path_and_query().contains("end_time")
            })
            .with_status(200)
            .with_body(r#"{"success":true,"data":{"list":[]}}"#)
            .create_async()
            .await;
        let core = logged_in_core("search-assets-filtered-default", &server).await;
        let assets = core
            .search_assets_filtered("IMG".to_string(), SearchFilters::default(), 0, 50)
            .await
            .expect("search_assets_filtered ok");
        assert!(assets.is_empty());
    }

    #[tokio::test]
    async fn search_assets_filtered_without_login_returns_auth_error() {
        let core = core_at("search-assets-filtered-no-login");
        let err = core
            .search_assets_filtered("IMG".to_string(), SearchFilters::default(), 0, 50)
            .await
            .unwrap_err();
        assert!(matches!(err, CoreError::Auth { .. }), "got {err:?}");
    }

    #[tokio::test]
    async fn fetch_search_facets_hits_the_nas_and_returns_real_shape() {
        let mut server = mockito::Server::new_async().await;
        let _login = server
            .mock("POST", "/webapi/entry.cgi")
            .match_body(mockito::Matcher::Regex("method=login".into()))
            .with_status(200)
            .with_body(r#"{"success":true,"data":{"sid":"S"}}"#)
            .create_async()
            .await;
        let _filter = server
            .mock("GET", "/webapi/entry.cgi")
            .match_query(mockito::Matcher::AllOf(vec![
                mockito::Matcher::UrlEncoded("api".into(), "SYNO.Foto.Search.Filter".into()),
                mockito::Matcher::UrlEncoded("method".into(), "list".into()),
            ]))
            .with_status(200)
            .with_body(
                r#"{"success":true,"data":{
                "aperture":[{"id":1,"name":"F1.8"}],
                "camera":[{"id":23,"name":"iPhone 6s"}],
                "geocoding":[{"children":[],"id":1,"level":1,"name":"Norway"}],
                "item_type":[{"id":0,"name":"photo"}]
            }}"#,
            )
            .create_async()
            .await;
        let core = logged_in_core("fetch-search-facets", &server).await;
        let facets = core
            .fetch_search_facets()
            .await
            .expect("fetch_search_facets ok");
        assert_eq!(facets.cameras.len(), 1);
        assert_eq!(facets.cameras[0].name, "iPhone 6s");
        assert_eq!(facets.apertures[0].name, "F1.8");
        assert_eq!(facets.geocodings[0].name, "Norway");
        assert_eq!(facets.media_types[0].name, "photo");
    }

    #[tokio::test]
    async fn fetch_search_facets_without_login_returns_auth_error() {
        let core = core_at("fetch-search-facets-no-login");
        let err = core.fetch_search_facets().await.unwrap_err();
        assert!(matches!(err, CoreError::Auth { .. }), "got {err:?}");
    }

    #[tokio::test]
    async fn fetch_people_without_login_returns_auth_error() {
        let core = core_at("fetch-people-no-login");
        let err = core.fetch_people(0, 50).await.unwrap_err();
        assert!(matches!(err, CoreError::Auth { .. }), "got {err:?}");
    }

    #[tokio::test]
    async fn fetch_assets_for_without_login_returns_auth_error() {
        let core = core_at("fetch-assets-for-no-login");
        let err = core
            .fetch_assets_for(DiscoveryCollection::Favorites, 0, 50)
            .await
            .unwrap_err();
        assert!(matches!(err, CoreError::Auth { .. }), "got {err:?}");
    }

    #[tokio::test]
    async fn search_assets_without_login_returns_auth_error() {
        let core = core_at("search-assets-no-login");
        let err = core
            .search_assets("food".to_string(), 0, 50)
            .await
            .unwrap_err();
        assert!(matches!(err, CoreError::Auth { .. }), "got {err:?}");
    }

    // --- Delete facade test helpers ---------------------------------------

    /// Upserts one library asset directly into the local store, so the
    /// delete tests have a real library row to remove.
    fn seed_asset(core: &PhotosCore, space: Space, id: i64) {
        let guard = core.store.lock().unwrap();
        seed_through(guard.as_ref().unwrap(), space, id);
    }

    fn seed_through(store: &Store, space: Space, id: i64) {
        store
            .upsert_asset(&Asset {
                id,
                unit_id: id + 5000,
                cache_key: format!("ck{id}"),
                filename: format!("IMG_{id}.jpg"),
                media_kind: models::MediaKind::Photo,
                taken_at: Some(id * 10),
                added_at: Some(1000),
                width: None,
                height: None,
                file_size: None,
                space,
                server_version: Some(1),
                ..Default::default()
            })
            .unwrap();
    }

    /// Every mutating delete-path call serializes on `trash_lock`. Holding the
    /// lock blocks a concurrent `delete_assets` BEFORE it touches the store or
    /// the network, so it can never interleave with a restore or an empty of
    /// the recycle bin. Proven deterministically: while the test holds the
    /// lock, the spawned delete makes no progress (the row stays and the
    /// delete verb is not sent); once released, it completes.
    #[tokio::test]
    async fn delete_assets_serializes_on_the_trash_lock() {
        let mut server = mockito::Server::new_async().await;
        let _login = server
            .mock("POST", "/webapi/entry.cgi")
            .match_body(mockito::Matcher::Regex("method=login".into()))
            .with_status(200)
            .with_body(r#"{"success":true,"data":{"sid":"S"}}"#)
            .create_async()
            .await;
        let delete = server
            .mock("POST", "/webapi/entry.cgi")
            .match_body(mockito::Matcher::Regex("method=delete".into()))
            .with_status(200)
            .with_body(r#"{"success":true}"#)
            .expect(1)
            .create_async()
            .await;

        let core = logged_in_core("delete-serialize", &server).await;
        seed_asset(&core, Space::Personal, 1);

        let held = core.trash_lock.lock().await;
        let core2 = core.clone();
        let handle =
            tokio::spawn(async move { core2.delete_assets(Space::Personal, vec![1]).await });

        tokio::time::sleep(std::time::Duration::from_millis(100)).await;
        assert!(
            !handle.is_finished(),
            "delete_assets must block while the trash lock is held"
        );
        assert_eq!(
            core.asset_count(Space::Personal).unwrap(),
            1,
            "no mutation while the lock is held"
        );

        drop(held);
        handle
            .await
            .unwrap()
            .expect("delete_assets completes after the lock is released");
        assert_eq!(core.asset_count(Space::Personal).unwrap(), 0);
        delete.assert_async().await;
    }

    /// A call that waits for its turn must not run as the user who signed in
    /// meanwhile: the same ids and paths name other photos there.
    #[tokio::test]
    async fn a_waiting_delete_or_restore_never_runs_for_the_next_account() {
        for (action, next, runs) in [
            ("everyday delete", "bob", false),
            ("restore", "bob", false),
            ("permanent delete", "bob", false),
            ("everyday delete", "alice", true),
        ] {
            let mut server = mockito::Server::new_async().await;
            let (_mocks, _) = mock_recycle_bin(&mut server).await;
            let changes = server
                .mock("POST", "/webapi/entry.cgi")
                .match_body(mockito::Matcher::Regex(
                    "method=delete|CopyMove|FileStation.Delete".into(),
                ))
                .with_body(r#"{"success":true,"data":{"taskid":"t"}}"#)
                .expect(usize::from(runs))
                .create_async()
                .await;
            let conn = || Connection {
                host: server.url(),
                verify_tls: true,
                pinned_cert_der: None,
                allow_untrusted_tls: false,
            };
            let name = format!("waiting-{}-{next}", action.replace(' ', "-"));
            let core = core_at(&name);
            core.login(conn(), "alice".into(), "p".into(), None, None)
                .await
                .expect("login alice");

            let held = core.trash_lock.lock().await;
            let waiting = core.clone();
            let call = tokio::spawn(async move {
                let path = vec!["/home/#recycle/Photos/other/x.jpg".to_string()];
                match action {
                    "restore" => waiting.restore_recently_deleted(path).await,
                    "permanent delete" => waiting.empty_recently_deleted(path).await,
                    _ => waiting.delete_assets(Space::Personal, vec![1]).await,
                }
            });
            tokio::time::sleep(std::time::Duration::from_millis(50)).await;
            core.sign_out().await.expect("sign out");
            core.login(conn(), next.into(), "p".into(), None, None)
                .await
                .expect("login next");
            drop(held);

            let result = call.await.unwrap();
            if runs {
                result.expect("the same user again");
            } else {
                assert!(
                    matches!(result, Err(CoreError::Auth { .. })),
                    "{action}: {result:?}"
                );
            }
            changes.assert_async().await;
        }
    }

    // --- Phase 2b: real delete + recycle-bin facade ---------------------

    #[tokio::test]
    async fn delete_assets_calls_the_real_delete_and_removes_local_rows() {
        let mut server = mockito::Server::new_async().await;
        let _login = server
            .mock("POST", "/webapi/entry.cgi")
            .match_body(mockito::Matcher::Regex("method=login".into()))
            .with_status(200)
            .with_body(r#"{"success":true,"data":{"sid":"S"}}"#)
            .create_async()
            .await;
        let _delete = server
            .mock("POST", "/webapi/entry.cgi")
            .match_body(mockito::Matcher::AllOf(vec![
                mockito::Matcher::Regex("api=SYNO.Foto.Browse.Item".into()),
                mockito::Matcher::Regex("method=delete".into()),
                mockito::Matcher::Regex("id=%5B1%5D".into()),
            ]))
            .with_status(200)
            .with_body(r#"{"success":true}"#)
            .expect(1)
            .create_async()
            .await;

        let core = logged_in_core("real-delete-ok", &server).await;
        // A LIVE (non-trashed) library asset: the everyday delete removes it
        // outright, no trash step required.
        seed_asset(&core, Space::Personal, 1);
        assert_eq!(core.asset_count(Space::Personal).unwrap(), 1);

        core.delete_assets(Space::Personal, vec![1])
            .await
            .expect("delete_assets ok");

        assert_eq!(
            core.asset_count(Space::Personal).unwrap(),
            0,
            "deleted asset leaves the library"
        );
        assert!(core
            .fetch_assets(Space::Personal, 0, 10)
            .unwrap()
            .is_empty());
        _delete.assert_async().await;
    }

    #[tokio::test]
    async fn delete_assets_leaves_db_unchanged_when_the_server_delete_fails() {
        let mut server = mockito::Server::new_async().await;
        let _login = server
            .mock("POST", "/webapi/entry.cgi")
            .match_body(mockito::Matcher::Regex("method=login".into()))
            .with_status(200)
            .with_body(r#"{"success":true,"data":{"sid":"S"}}"#)
            .create_async()
            .await;
        let _delete = server
            .mock("POST", "/webapi/entry.cgi")
            .match_body(mockito::Matcher::Regex("method=delete".into()))
            .with_status(200)
            .with_body(r#"{"success":false,"error":{"code":400}}"#)
            .create_async()
            .await;

        let core = logged_in_core("real-delete-fail", &server).await;
        seed_asset(&core, Space::Personal, 1);

        let err = core
            .delete_assets(Space::Personal, vec![1])
            .await
            .unwrap_err();
        assert!(matches!(err, CoreError::Auth { .. }), "got {err:?}");
        // Fail closed: a failed server delete must not remove the local row.
        assert_eq!(core.asset_count(Space::Personal).unwrap(), 1);
    }

    #[tokio::test]
    async fn delete_assets_empty_list_is_a_noop_without_network() {
        let mut server = mockito::Server::new_async().await;
        let _login = server
            .mock("POST", "/webapi/entry.cgi")
            .match_body(mockito::Matcher::Regex("method=login".into()))
            .with_status(200)
            .with_body(r#"{"success":true,"data":{"sid":"S"}}"#)
            .create_async()
            .await;
        let _trap = server
            .mock("POST", "/webapi/entry.cgi")
            .match_body(mockito::Matcher::Regex("method=delete".into()))
            .expect(0)
            .with_status(200)
            .with_body(r#"{"success":true}"#)
            .create_async()
            .await;

        let core = logged_in_core("real-delete-empty", &server).await;
        core.delete_assets(Space::Personal, vec![])
            .await
            .expect("empty delete is a no-op");
        _trap.assert_async().await;
    }

    #[tokio::test]
    async fn delete_assets_without_login_returns_auth_error() {
        let core = core_at("real-delete-noauth");
        let err = core
            .delete_assets(Space::Personal, vec![1])
            .await
            .unwrap_err();
        assert!(matches!(err, CoreError::Auth { .. }), "got {err:?}");
    }

    /// The NAS delete succeeded but the local row removal fails (here a
    /// trigger makes every delete on `assets` abort, standing in for a full
    /// disk or a locked file). The originals are already in the recycle bin,
    /// so the call must not report a failed delete: a retry would fail on
    /// the server for ids that are gone. The removal is queued and applied
    /// on the next hand back.
    #[tokio::test]
    async fn delete_assets_reports_success_when_only_the_local_removal_fails() {
        let mut server = mockito::Server::new_async().await;
        let _login = server
            .mock("POST", "/webapi/entry.cgi")
            .match_body(mockito::Matcher::Regex("method=login".into()))
            .with_status(200)
            .with_body(r#"{"success":true,"data":{"sid":"S"}}"#)
            .create_async()
            .await;
        let delete = server
            .mock("POST", "/webapi/entry.cgi")
            .match_body(mockito::Matcher::Regex("method=delete".into()))
            .with_status(200)
            .with_body(r#"{"success":true}"#)
            .expect(1)
            .create_async()
            .await;

        let label = "delete-local-fails";
        let core = logged_in_core(label, &server).await;
        seed_asset(&core, Space::Personal, 1);
        seed_asset(&core, Space::Personal, 2);

        // Only this test's own database file under the temp dir is touched.
        let db = std::env::temp_dir()
            .join(format!("photoscore-{}-{}", label, std::process::id()))
            .join("db")
            .join("photos.sqlite");
        let reopen_with = |sql: &str| {
            drop(core.store.lock().unwrap().take());
            // A second connection from rusqlite, not the `sqlite3` program,
            // which Windows does not have.
            rusqlite::Connection::open(&db)
                .and_then(|c| c.execute_batch(sql))
                .expect("the test SQL runs");
            Store::open_at(&db).expect("reopens")
        };
        let failing = reopen_with(
            "CREATE TRIGGER no_delete BEFORE DELETE ON assets \
             BEGIN SELECT RAISE(ABORT, 'simulated storage failure'); END;",
        );
        assert!(failing.delete_assets(Space::Personal, &[1]).is_err());
        *core.store.lock().unwrap() = Some(failing);

        let result = core.delete_assets(Space::Personal, vec![1]).await;
        delete.assert_async().await;
        let queued = core.pending_local_deletes.lock().unwrap().clone();
        let healthy = reopen_with("DROP TRIGGER no_delete;");
        core.return_store(healthy);

        result.expect("a NAS delete that succeeded is not reported as failed");
        assert_eq!(queued, vec![(Space::Personal, vec![1])]);
        assert_eq!(
            core.fetch_assets(Space::Personal, 0, 10)
                .unwrap()
                .iter()
                .map(|a| a.id)
                .collect::<Vec<_>>(),
            vec![2],
            "the queued removal is applied on the next hand back"
        );
    }

    /// VC-3: a removal queued while the store was present (the local delete
    /// failed once) is applied by the next read that finds the store, not
    /// only when a sync hands the store back, so the photo leaves the grid.
    #[tokio::test]
    async fn a_grid_read_applies_a_queued_local_removal() {
        let core = core_at("vc3-read-drains");
        seed_asset(&core, Space::Personal, 1);
        seed_asset(&core, Space::Personal, 2);
        core.pending_local_deletes
            .lock()
            .unwrap()
            .push((Space::Personal, vec![1]));

        let ids: Vec<i64> = core
            .fetch_assets(Space::Personal, 0, 10)
            .unwrap()
            .iter()
            .map(|a| a.id)
            .collect();
        assert_eq!(ids, vec![2], "the queued id must not be shown");
        assert_eq!(core.asset_count(Space::Personal).unwrap(), 1);
        assert!(core.pending_local_deletes.lock().unwrap().is_empty());
    }

    /// VC-3: an id whose NAS delete already succeeded (it sits in the queue)
    /// is not sent to the NAS again. A delete of only queued ids makes no
    /// network call and drops the local row.
    #[tokio::test]
    async fn deleting_an_already_deleted_id_does_not_call_the_nas_again() {
        let mut server = mockito::Server::new_async().await;
        let _login = server
            .mock("POST", "/webapi/entry.cgi")
            .match_body(mockito::Matcher::Regex("method=login".into()))
            .with_status(200)
            .with_body(r#"{"success":true,"data":{"sid":"S"}}"#)
            .create_async()
            .await;
        let core = logged_in_core("vc3-no-second-delete", &server).await;
        seed_asset(&core, Space::Personal, 1);
        seed_asset(&core, Space::Personal, 2);
        // Created after login so the login mock above is not counted here.
        let any_call = server
            .mock("POST", "/webapi/entry.cgi")
            .match_body(mockito::Matcher::Any)
            .expect(0)
            .create_async()
            .await;
        let any_get = server
            .mock("GET", mockito::Matcher::Any)
            .match_query(mockito::Matcher::Any)
            .expect(0)
            .create_async()
            .await;
        core.pending_local_deletes
            .lock()
            .unwrap()
            .push((Space::Personal, vec![1]));

        core.delete_assets(Space::Personal, vec![1])
            .await
            .expect("an id already gone from the NAS is a successful delete");
        any_call.assert_async().await;
        any_get.assert_async().await;
        assert_eq!(core.asset_count(Space::Personal).unwrap(), 1);
        assert!(core.pending_local_deletes.lock().unwrap().is_empty());
    }

    /// VC-3, mixed: only the ids not already deleted reach the NAS.
    #[tokio::test]
    async fn a_delete_sends_only_the_ids_not_already_deleted() {
        let mut server = mockito::Server::new_async().await;
        let _login = server
            .mock("POST", "/webapi/entry.cgi")
            .match_body(mockito::Matcher::Regex("method=login".into()))
            .with_status(200)
            .with_body(r#"{"success":true,"data":{"sid":"S"}}"#)
            .create_async()
            .await;
        let core = logged_in_core("vc3-mixed-delete", &server).await;
        seed_asset(&core, Space::Personal, 1);
        seed_asset(&core, Space::Personal, 2);
        seed_asset(&core, Space::Personal, 3);
        let only_two = server
            .mock("POST", "/webapi/entry.cgi")
            .match_body(mockito::Matcher::AllOf(vec![
                mockito::Matcher::UrlEncoded("method".into(), "delete".into()),
                mockito::Matcher::UrlEncoded("id".into(), "[2]".into()),
            ]))
            .with_status(200)
            .with_body(r#"{"success":true}"#)
            .expect(1)
            .create_async()
            .await;
        core.pending_local_deletes
            .lock()
            .unwrap()
            .push((Space::Personal, vec![1]));

        core.delete_assets(Space::Personal, vec![1, 2])
            .await
            .expect("delete ok");
        only_two.assert_async().await;
        let ids: Vec<i64> = core
            .fetch_assets(Space::Personal, 0, 10)
            .unwrap()
            .iter()
            .map(|a| a.id)
            .collect();
        assert_eq!(ids, vec![3]);
    }

    /// How the account changes while a delete's NAS call is in flight.
    #[derive(Clone, Copy, Debug)]
    enum SwitchDuringDelete {
        /// Signed out (no `Live`).
        SignedOut,
        /// Signed in again as another account.
        OtherAccount,
    }

    /// Runs `delete_assets([1])` on a logged in core whose delete mock
    /// changes the live account while it answers, the way a sign out (and a
    /// sign in as someone else) can land during the call. `busy` takes the
    /// store away first, as a crawl would.
    async fn delete_with_account_switch(
        label: &str,
        switch: SwitchDuringDelete,
        busy: bool,
    ) -> (Arc<PhotosCore>, Option<Store>, Result<(), CoreError>) {
        let mut server = mockito::Server::new_async().await;
        let _login = server
            .mock("POST", "/webapi/entry.cgi")
            .match_body(mockito::Matcher::Regex("method=login".into()))
            .with_status(200)
            .with_body(r#"{"success":true,"data":{"sid":"S"}}"#)
            .create_async()
            .await;
        let core = logged_in_core(label, &server).await;
        seed_asset(&core, Space::Personal, 1);
        seed_asset(&core, Space::Personal, 2);
        let in_call = Arc::clone(&core);
        let delete = server
            .mock("POST", "/webapi/entry.cgi")
            .match_body(mockito::Matcher::Regex("method=delete".into()))
            .with_status(200)
            .with_chunked_body(move |w| {
                let mut live = in_call.live.lock().unwrap();
                match switch {
                    SwitchDuringDelete::SignedOut => *live = None,
                    SwitchDuringDelete::OtherAccount => {
                        live.as_mut().expect("still live").account = "someone-else".into()
                    }
                }
                w.write_all(br#"{"success":true}"#)
            })
            .expect(1)
            .create_async()
            .await;
        let taken = if busy {
            core.store.lock().unwrap().take()
        } else {
            None
        };
        let result = core.delete_assets(Space::Personal, vec![1]).await;
        delete.assert_async().await;
        (core, taken, result)
    }

    /// VC-1: a delete whose NAS call finishes after the account changed
    /// touches neither the index nor the queue, which may now be another
    /// account's. With the store present the old code removed row 1 of
    /// whatever index was bound.
    #[tokio::test]
    async fn a_delete_finishing_after_an_account_switch_leaves_the_index_alone() {
        for switch in [
            SwitchDuringDelete::SignedOut,
            SwitchDuringDelete::OtherAccount,
        ] {
            let (core, _, result) =
                delete_with_account_switch(&format!("vc1-index-{switch:?}"), switch, false).await;
            result.expect("the NAS delete succeeded");
            let mut ids: Vec<i64> = core
                .fetch_assets(Space::Personal, 0, 10)
                .unwrap()
                .iter()
                .map(|a| a.id)
                .collect();
            ids.sort_unstable();
            assert_eq!(ids, vec![1, 2], "{switch:?}: no row may be removed");
            assert!(core.pending_local_deletes.lock().unwrap().is_empty());
        }
    }

    /// VC-1, store busy: the old account's removal must not be queued after
    /// the switch, or the new account's delete of the same id would skip the
    /// NAS (VC-3) and report a delete that never happened.
    #[tokio::test]
    async fn a_delete_finishing_after_an_account_switch_queues_nothing() {
        for switch in [
            SwitchDuringDelete::SignedOut,
            SwitchDuringDelete::OtherAccount,
        ] {
            let (core, taken, result) =
                delete_with_account_switch(&format!("vc1-queue-{switch:?}"), switch, true).await;
            result.expect("the NAS delete succeeded");
            assert!(
                core.pending_local_deletes.lock().unwrap().is_empty(),
                "{switch:?}: nothing may be queued for the old account"
            );
            core.return_store(taken.expect("store was taken"));
        }
    }

    /// A restore drops the queue (after applying what it can): a restored
    /// photo could come back under a queued id, and a queued id is never
    /// sent to the NAS again. Dropped before any network call, so the
    /// restore's own result (no File Station mock here) does not matter.
    #[tokio::test]
    async fn a_restore_drops_the_queued_local_removals() {
        let mut server = mockito::Server::new_async().await;
        let _login = server
            .mock("POST", "/webapi/entry.cgi")
            .match_body(mockito::Matcher::Regex("method=login".into()))
            .with_status(200)
            .with_body(r#"{"success":true,"data":{"sid":"S"}}"#)
            .create_async()
            .await;
        let core = logged_in_core("vc3-restore-drops", &server).await;
        let taken = core.store.lock().unwrap().take();
        core.pending_local_deletes
            .lock()
            .unwrap()
            .push((Space::Personal, vec![7]));
        let _ = core
            .restore_recently_deleted(vec!["/home/#recycle/Photos/a.jpg".into()])
            .await;
        assert!(core.pending_local_deletes.lock().unwrap().is_empty());
        core.return_store(taken.expect("store was taken"));
    }

    /// After a drain that failed, grid reads stop retrying it (a failing
    /// removal is not redone on every scroll); a hand back still applies it.
    #[tokio::test]
    async fn a_failed_drain_is_not_retried_by_every_read() {
        let label = "vc3-read-backoff";
        let core = core_at(label);
        seed_asset(&core, Space::Personal, 1);
        seed_asset(&core, Space::Personal, 2);
        let db = std::env::temp_dir()
            .join(format!("photoscore-{}-{}", label, std::process::id()))
            .join("db")
            .join("photos.sqlite");
        // Only this test's own database file under the temp dir is touched.
        let reopen_with = |sql: &str| {
            drop(core.store.lock().unwrap().take());
            // A second connection from rusqlite, not the `sqlite3` program,
            // which Windows does not have.
            rusqlite::Connection::open(&db)
                .and_then(|c| c.execute_batch(sql))
                .expect("the test SQL runs");
            Store::open_at(&db).expect("reopens")
        };
        let failing = reopen_with(
            "CREATE TRIGGER no_delete BEFORE DELETE ON assets \
             BEGIN SELECT RAISE(ABORT, 'simulated storage failure'); END;",
        );
        *core.store.lock().unwrap() = Some(failing);
        core.pending_local_deletes
            .lock()
            .unwrap()
            .push((Space::Personal, vec![1]));

        assert_eq!(
            core.asset_count(Space::Personal).unwrap(),
            2,
            "the drain fails"
        );
        // Healed behind the reads' back: a read must not retry now.
        let healthy = reopen_with("DROP TRIGGER no_delete;");
        *core.store.lock().unwrap() = Some(healthy);
        assert_eq!(
            core.asset_count(Space::Personal).unwrap(),
            2,
            "no retry on a read"
        );
        assert_eq!(core.pending_local_deletes.lock().unwrap().len(), 1);

        let store = core.store.lock().unwrap().take().unwrap();
        core.return_store(store);
        assert_eq!(
            core.asset_count(Space::Personal).unwrap(),
            1,
            "a hand back retries"
        );
        assert!(core.pending_local_deletes.lock().unwrap().is_empty());
    }

    /// A delete while a crawl holds the store: the NAS delete has already
    /// succeeded, so the call must not report failure (the user would retry
    /// an item that is gone), and the local row must still leave the index
    /// once the store is handed back. Simulated by taking the store out the
    /// way `run_with_store` does, then returning it through the same path.
    #[tokio::test]
    async fn delete_assets_while_the_store_is_busy_queues_the_local_removal() {
        let mut server = mockito::Server::new_async().await;
        let _login = server
            .mock("POST", "/webapi/entry.cgi")
            .match_body(mockito::Matcher::Regex("method=login".into()))
            .with_status(200)
            .with_body(r#"{"success":true,"data":{"sid":"S"}}"#)
            .create_async()
            .await;
        let delete = server
            .mock("POST", "/webapi/entry.cgi")
            .match_body(mockito::Matcher::Regex("method=delete".into()))
            .with_status(200)
            .with_body(r#"{"success":true}"#)
            .expect(1)
            .create_async()
            .await;

        let core = logged_in_core("delete-store-busy", &server).await;
        seed_asset(&core, Space::Personal, 1);
        seed_asset(&core, Space::Personal, 2);

        let store = core.store.lock().unwrap().take().expect("store present");
        core.delete_assets(Space::Personal, vec![1])
            .await
            .expect("a NAS delete that succeeded is not reported as failed");
        delete.assert_async().await;

        assert_eq!(
            core.asset_count(Space::Personal).unwrap(),
            1,
            "the photo leaves the grid at once, not when the sync ends"
        );
        seed_through(&store, Space::Personal, 1); // listed before the delete
        core.return_store(store);
        assert_eq!(
            core.fetch_assets(Space::Personal, 0, 10)
                .unwrap()
                .iter()
                .map(|a| a.id)
                .collect::<Vec<_>>(),
            vec![2],
            "the queued removal is applied when the store comes back"
        );
    }

    /// The same queue, drained by the real hand back: a delete lands while
    /// `run_with_store` holds the store for a sync, and the local row must be
    /// gone once that sync returns. The work parks on a channel so the
    /// delete is certain to run while the store is out.
    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn a_delete_during_a_sync_is_applied_when_run_with_store_returns() {
        let mut server = mockito::Server::new_async().await;
        let _login = server
            .mock("POST", "/webapi/entry.cgi")
            .match_body(mockito::Matcher::Regex("method=login".into()))
            .with_status(200)
            .with_body(r#"{"success":true,"data":{"sid":"S"}}"#)
            .create_async()
            .await;
        let delete = server
            .mock("POST", "/webapi/entry.cgi")
            .match_body(mockito::Matcher::Regex("method=delete".into()))
            .with_status(200)
            .with_body(r#"{"success":true}"#)
            .expect(1)
            .create_async()
            .await;

        let core = logged_in_core("delete-during-sync", &server).await;
        seed_asset(&core, Space::Personal, 1);
        seed_asset(&core, Space::Personal, 2);
        let account = core.page_source_for(Space::Personal).unwrap().account;

        let (release, parked) = tokio::sync::oneshot::channel::<()>();
        let (started, store_out) = tokio::sync::oneshot::channel::<()>();
        let syncing = Arc::clone(&core);
        let sync = tokio::spawn(async move {
            syncing
                .run_with_store(account, move |_store| {
                    Box::pin(async move {
                        let _ = started.send(());
                        let _ = parked.await;
                        Ok(CrawlProgress {
                            space: Space::Personal,
                            done: 0,
                            total: 0,
                            complete: false,
                        })
                    })
                })
                .await
        });
        store_out.await.expect("the sync took the store");
        assert!(core.store.lock().unwrap().is_none(), "the store is out");

        core.delete_assets(Space::Personal, vec![1])
            .await
            .expect("a NAS delete that succeeded is not reported as failed");
        delete.assert_async().await;

        release.send(()).unwrap();
        sync.await.unwrap().expect("the sync itself succeeds");
        assert_eq!(
            core.fetch_assets(Space::Personal, 0, 10)
                .unwrap()
                .iter()
                .map(|a| a.id)
                .collect::<Vec<_>>(),
            vec![2],
            "run_with_store applies the queued removal when it hands the store back"
        );
        assert!(core.pending_local_deletes.lock().unwrap().is_empty());
    }

    /// A crawl whose source was built from alice's session, but which only
    /// reaches the store after bob signed in, must write nothing into the
    /// index now bound to bob and must not read a single page.
    #[tokio::test]
    async fn a_crawl_from_the_previous_account_writes_nothing_after_a_sign_in() {
        let mut server = mockito::Server::new_async().await;
        let _login = server
            .mock("POST", "/webapi/entry.cgi")
            .match_body(mockito::Matcher::Regex("method=login".into()))
            .with_status(200)
            .with_body(r#"{"success":true,"data":{"sid":"S"}}"#)
            .create_async()
            .await;
        let list = server
            .mock("GET", "/webapi/entry.cgi")
            .match_query(mockito::Matcher::UrlEncoded("method".into(), "list".into()))
            .with_status(200)
            .with_header("content-type", "application/json")
            .with_body(
                r#"{"success":true,"data":{"list":[{"id":1,"filename":"alice.jpg","type":"photo","time":1,"indexed_time":1,"additional":{"thumbnail":{"cache_key":"1_1","unit_id":1}}}]}}"#,
            )
            .expect(0)
            .create_async()
            .await;
        let conn = || Connection {
            host: server.url(),
            verify_tls: true,
            pinned_cert_der: None,
            allow_untrusted_tls: false,
        };
        struct Quiet;
        impl FfiCrawlObserver for Quiet {
            fn on_progress(&self, _progress: CrawlProgress) {}
        }
        let core = core_at("account-race");
        core.login(conn(), "alice".into(), "p".into(), None, None)
            .await
            .expect("login alice");
        let alices_source = core.page_source_for(Space::Personal).unwrap();
        core.login(conn(), "bob".into(), "p".into(), None, None)
            .await
            .expect("login bob");

        let result = core
            .crawl_with_source(Space::Personal, alices_source, Box::new(Quiet))
            .await;
        assert!(
            matches!(result, Err(CoreError::Storage { .. })),
            "a crawl from the previous account must be refused, got {result:?}"
        );
        assert_eq!(core.asset_count(Space::Personal).unwrap(), 0);
        assert!(!core.crawl_progress(Space::Personal).unwrap().complete);
        list.assert_async().await;
    }

    /// The reconcile path takes the same check: a reconcile whose source was
    /// built from alice's session, reaching the store after bob signed in,
    /// must read no page and must not sweep bob's rows (alice's empty
    /// listing would otherwise read as "everything was deleted").
    #[tokio::test]
    async fn a_reconcile_from_the_previous_account_writes_nothing_after_a_sign_in() {
        let mut server = mockito::Server::new_async().await;
        let _login = server
            .mock("POST", "/webapi/entry.cgi")
            .match_body(mockito::Matcher::Regex("method=login".into()))
            .with_status(200)
            .with_body(r#"{"success":true,"data":{"sid":"S"}}"#)
            .create_async()
            .await;
        let list = server
            .mock("GET", "/webapi/entry.cgi")
            .match_query(mockito::Matcher::UrlEncoded("method".into(), "list".into()))
            .with_status(200)
            .with_header("content-type", "application/json")
            .with_body(r#"{"success":true,"data":{"list":[]}}"#)
            .expect(0)
            .create_async()
            .await;
        let conn = || Connection {
            host: server.url(),
            verify_tls: true,
            pinned_cert_der: None,
            allow_untrusted_tls: false,
        };
        let core = core_at("account-race-reconcile");
        core.login(conn(), "alice".into(), "p".into(), None, None)
            .await
            .expect("login alice");
        let alices_source = core.page_source_for(Space::Personal).unwrap();
        core.login(conn(), "bob".into(), "p".into(), None, None)
            .await
            .expect("login bob");
        seed_asset(&core, Space::Personal, 5);

        let result = core
            .reconcile_with_source(Space::Personal, alices_source)
            .await;
        assert!(
            matches!(result, Err(CoreError::Storage { .. })),
            "a reconcile from the previous account must be refused, got {result:?}"
        );
        assert_eq!(
            core.asset_count(Space::Personal).unwrap(),
            1,
            "bob's row is untouched"
        );
        list.assert_async().await;
    }

    /// An index written before the account identity existed (the first
    /// launch after the upgrade) has no recorded owner, so the first sign in
    /// clears it rather than adopting it.
    #[tokio::test]
    async fn first_login_over_an_unowned_index_clears_rows_and_thumbnails() {
        let mut server = mockito::Server::new_async().await;
        let _login = server
            .mock("POST", "/webapi/entry.cgi")
            .match_body(mockito::Matcher::Regex("method=login".into()))
            .with_status(200)
            .with_body(r#"{"success":true,"data":{"sid":"S"}}"#)
            .create_async()
            .await;
        let core = core_at("account-unowned");
        // Rows and thumbnails written before the identity existed.
        seed_asset(&core, Space::Personal, 1);
        let thumbs = std::path::Path::new(&core.cache_dir).join("thumbs");
        std::fs::create_dir_all(&thumbs).unwrap();
        std::fs::write(thumbs.join("ck1"), b"someone's thumb").unwrap();

        let conn = Connection {
            host: server.url(),
            verify_tls: true,
            pinned_cert_der: None,
            allow_untrusted_tls: false,
        };
        core.login(conn, "bob".into(), "p".into(), None, None)
            .await
            .expect("login bob");
        assert_eq!(
            core.asset_count(Space::Personal).unwrap(),
            0,
            "rows with no recorded owner must not be shown"
        );
        assert!(!thumbs.join("ck1").exists(), "nor their thumbnails");
    }

    /// The index belongs to one host plus username. Signing in as someone
    /// else must not show the previous account's rows; signing in again as
    /// the same account keeps them. Same rule for a restored session.
    #[tokio::test]
    async fn signing_in_as_another_account_clears_the_index() {
        let mut server = mockito::Server::new_async().await;
        let _login = server
            .mock("POST", "/webapi/entry.cgi")
            .match_body(mockito::Matcher::Regex("method=login".into()))
            .with_status(200)
            .with_body(r#"{"success":true,"data":{"sid":"S"}}"#)
            .create_async()
            .await;
        let _info = server
            .mock("GET", "/webapi/query.cgi")
            .match_query(mockito::Matcher::Any)
            .with_status(200)
            .with_body(r#"{"success":true,"data":{}}"#)
            .create_async()
            .await;
        let _list = server
            .mock("GET", "/webapi/entry.cgi")
            .match_query(mockito::Matcher::UrlEncoded("method".into(), "list".into()))
            .with_status(200)
            .with_body(r#"{"success":true,"data":{"list":[]}}"#)
            .create_async()
            .await;
        let conn = || Connection {
            host: server.url(),
            verify_tls: true,
            pinned_cert_der: None,
            allow_untrusted_tls: false,
        };
        let core = core_at("account-switch");

        core.login(conn(), "alice".into(), "p".into(), None, None)
            .await
            .expect("login alice");
        seed_asset(&core, Space::Personal, 1);
        let thumbs = std::path::Path::new(&core.cache_dir).join("thumbs");
        std::fs::create_dir_all(&thumbs).unwrap();
        std::fs::write(thumbs.join("ck1"), b"alice thumb").unwrap();
        core.login(conn(), "Alice".into(), "p".into(), None, None)
            .await
            .expect("login alice again");
        assert!(
            thumbs.join("ck1").exists(),
            "same account keeps its thumbnails"
        );
        assert_eq!(
            core.asset_count(Space::Personal).unwrap(),
            1,
            "the same account (DSM usernames ignore case) keeps its index"
        );

        core.login(conn(), "bob".into(), "p".into(), None, None)
            .await
            .expect("login bob");
        assert_eq!(
            core.asset_count(Space::Personal).unwrap(),
            0,
            "another account must not see alice's rows"
        );
        assert!(
            !thumbs.join("ck1").exists(),
            "another account must not see alice's cached thumbnails"
        );

        seed_asset(&core, Space::Personal, 2);
        let state = core
            .restore_session(
                conn(),
                Session {
                    sid: "S".into(),
                    syno_token: None,
                    username: "alice".into(),
                    device_did: None,
                },
            )
            .await
            .expect("restore alice");
        assert!(matches!(state, SessionState::Valid), "got {state:?}");
        assert_eq!(
            core.asset_count(Space::Personal).unwrap(),
            0,
            "a restored session for another account clears bob's rows"
        );
    }

    /// Serves the DSM home recycle bin setting with `enable_recycle_bin`.
    async fn mock_recycle_setting(server: &mut mockito::Server, enabled: bool) -> mockito::Mock {
        server
            .mock("GET", "/webapi/entry.cgi")
            .match_query(mockito::Matcher::AllOf(vec![
                mockito::Matcher::UrlEncoded("api".into(), "SYNO.Core.User.Home".into()),
                mockito::Matcher::UrlEncoded("method".into(), "get".into()),
            ]))
            .with_status(200)
            .with_header("content-type", "application/json")
            .with_body(format!(
                r#"{{"success":true,"data":{{"enable":true,"enable_recycle_bin":{enabled}}}}}"#
            ))
            .create_async()
            .await
    }

    /// With the recycle bin off, the Foto delete would be permanent, so the
    /// core refuses before sending it, whatever the UI did. No delete
    /// request reaches the (localhost) server and the local row stays.
    #[tokio::test]
    async fn delete_assets_refuses_when_the_recycle_bin_is_disabled() {
        let mut server = mockito::Server::new_async().await;
        let _login = server
            .mock("POST", "/webapi/entry.cgi")
            .match_body(mockito::Matcher::Regex("method=login".into()))
            .with_status(200)
            .with_body(r#"{"success":true,"data":{"sid":"S"}}"#)
            .create_async()
            .await;
        let home = mock_recycle_setting(&mut server, false).await;
        let delete = server
            .mock("POST", "/webapi/entry.cgi")
            .match_body(mockito::Matcher::Regex("method=delete".into()))
            .with_status(200)
            .with_body(r#"{"success":true}"#)
            .expect(0)
            .create_async()
            .await;

        let core = logged_in_core("delete-bin-off", &server).await;
        seed_asset(&core, Space::Personal, 1);

        let err = core
            .delete_assets(Space::Personal, vec![1])
            .await
            .expect_err("a delete with the recycle bin off must be refused");
        assert!(
            matches!(err, CoreError::CapabilityUnavailable { .. }),
            "got {err:?}"
        );
        delete.assert_async().await;
        home.assert_async().await;
        assert_eq!(core.asset_count(Space::Personal).unwrap(), 1);
    }

    /// The check does not block the everyday delete when the bin is on.
    #[tokio::test]
    async fn delete_assets_proceeds_when_the_recycle_bin_is_enabled() {
        let mut server = mockito::Server::new_async().await;
        let _login = server
            .mock("POST", "/webapi/entry.cgi")
            .match_body(mockito::Matcher::Regex("method=login".into()))
            .with_status(200)
            .with_body(r#"{"success":true,"data":{"sid":"S"}}"#)
            .create_async()
            .await;
        let home = mock_recycle_setting(&mut server, true).await;
        let delete = server
            .mock("POST", "/webapi/entry.cgi")
            .match_body(mockito::Matcher::Regex("method=delete".into()))
            .with_status(200)
            .with_body(r#"{"success":true}"#)
            .expect(1)
            .create_async()
            .await;

        let core = logged_in_core("delete-bin-on", &server).await;
        seed_asset(&core, Space::Personal, 1);
        core.delete_assets(Space::Personal, vec![1])
            .await
            .expect("delete with the recycle bin on");
        delete.assert_async().await;
        home.assert_async().await;
        assert_eq!(core.asset_count(Space::Personal).unwrap(), 0);
    }

    #[tokio::test]
    async fn fetch_recently_deleted_returns_parsed_recycle_items() {
        let mut server = mockito::Server::new_async().await;
        let _login = server
            .mock("POST", "/webapi/entry.cgi")
            .match_body(mockito::Matcher::Regex("method=login".into()))
            .with_status(200)
            .with_body(r#"{"success":true,"data":{"sid":"S"}}"#)
            .create_async()
            .await;
        let _root = server
            .mock("GET", "/webapi/entry.cgi")
            .match_query(mockito::Matcher::AllOf(vec![
                mockito::Matcher::UrlEncoded("api".into(), "SYNO.FileStation.List".into()),
                mockito::Matcher::UrlEncoded("folder_path".into(), "/home/#recycle/Photos".into()),
            ]))
            .with_status(200)
            .with_header("content-type", "application/json")
            .with_body(
                r#"{"success":true,"data":{"files":[
                    {"isdir":false,"name":"IMG_9.JPG","path":"/home/#recycle/Photos/IMG_9.JPG","additional":{"size":42,"time":{"mtime":1600000000}}}
                ]}}"#,
            )
            .create_async()
            .await;

        let core = logged_in_core("fetch-recycle", &server).await;
        let items = core.fetch_recently_deleted(0, 50).await.expect("fetch ok");
        assert_eq!(items.len(), 1);
        assert_eq!(items[0].filename, "IMG_9.JPG");
        assert_eq!(items[0].deleted_at, 1_600_000_000);
        assert_eq!(items[0].file_size, 42);
    }

    /// A NAS whose recycle bin holds `0.jpg` to `4.jpg`, newest first.
    /// Counts the walks: only a walk lists the root, because the restores and
    /// deletes of these tests work in the folder `other`. There `x.jpg` is
    /// listed once and then gone.
    async fn mock_recycle_bin(
        server: &mut mockito::ServerGuard,
    ) -> (Vec<mockito::Mock>, Arc<std::sync::atomic::AtomicUsize>) {
        use std::sync::atomic::{AtomicUsize, Ordering};
        let walks = Arc::new(AtomicUsize::new(0));
        let counter = walks.clone();
        let files: Vec<String> = (0..5)
            .map(|i| {
                format!(
                    r##"{{"isdir":false,"name":"{i}.jpg","path":"/home/#recycle/Photos/{i}.jpg","additional":{{"size":1,"time":{{"mtime":{}}}}}}}"##,
                    100 - i
                )
            })
            .collect();
        let root = format!(
            r#"{{"success":true,"data":{{"files":[{}]}}}}"#,
            files.join(",")
        );
        let list = |folder: &str| {
            mockito::Matcher::AllOf(vec![
                mockito::Matcher::UrlEncoded("api".into(), "SYNO.FileStation.List".into()),
                mockito::Matcher::UrlEncoded("folder_path".into(), folder.into()),
            ])
        };
        let mut mocks = vec![
            server
                .mock("POST", "/webapi/entry.cgi")
                .match_body(mockito::Matcher::Any)
                .with_body(r#"{"success":true,"data":{"sid":"S","taskid":"t"}}"#)
                .create_async()
                .await,
            // The session check of `restore_session` and the user home setting.
            server
                .mock("GET", "/webapi/entry.cgi")
                .match_query(mockito::Matcher::Regex(
                    "SYNO.Foto.Browse.Item|SYNO.Core.User.Home".into(),
                ))
                .with_body(r#"{"success":true,"data":{"list":[],"enable_recycle_bin":true}}"#)
                .create_async()
                .await,
            server
                .mock("GET", "/webapi/query.cgi")
                .match_query(mockito::Matcher::Any)
                .with_body(r#"{"success":true,"data":{}}"#)
                .create_async()
                .await,
            server
                .mock("GET", "/webapi/entry.cgi")
                .match_query(list("/home/#recycle/Photos"))
                .with_body_from_request(move |_| {
                    counter.fetch_add(1, Ordering::SeqCst);
                    root.clone().into_bytes()
                })
                .create_async()
                .await,
            server
                .mock("GET", "/webapi/entry.cgi")
                .match_query(list("/home/#recycle/Photos/other"))
                .with_body(r##"{"success":true,"data":{"files":[{"isdir":false,"name":"x.jpg","path":"/home/#recycle/Photos/other/x.jpg"}]}}"##)
                .expect(1)
                .create_async()
                .await,
        ];
        mocks.push(mock_empty_fs_folder(server, "/home/#recycle/Photos/other").await);
        mocks.push(mock_empty_fs_folder(server, "/home/Photos/other").await);
        (mocks, walks)
    }

    async fn recycled_names(core: &PhotosCore, offset: u32, limit: u32) -> Vec<String> {
        core.fetch_recently_deleted(offset, limit)
            .await
            .expect("listing ok")
            .into_iter()
            .map(|item| item.filename)
            .collect()
    }

    /// VF-2: one walk serves every page of a listing, and a new listing walks
    /// again.
    #[tokio::test]
    async fn a_recycle_bin_listing_walks_once_for_all_its_pages() {
        let mut server = mockito::Server::new_async().await;
        let (_mocks, walks) = mock_recycle_bin(&mut server).await;
        let walks = || walks.load(std::sync::atomic::Ordering::SeqCst);
        let core = logged_in_core("recycle-pages", &server).await;
        for listing in 1..=2 {
            assert_eq!(recycled_names(&core, 0, 2).await, ["0.jpg", "1.jpg"]);
            assert_eq!(recycled_names(&core, 2, 2).await, ["2.jpg", "3.jpg"]);
            assert_eq!(recycled_names(&core, 4, 2).await, ["4.jpg"]);
            assert_eq!(walks(), listing, "one walk per listing");
        }
        // The last listing is over, so a stray page is walked for.
        assert_eq!(recycled_names(&core, 2, 2).await, ["2.jpg", "3.jpg"]);
        assert_eq!(walks(), 3);
    }

    /// MAC-5: the undo of a delete reads the whole bin, never a kept walk, and
    /// does not disturb a listing that is being paged through.
    #[tokio::test]
    async fn recycle_bin_contents_is_read_fresh_and_in_one_piece() {
        let mut server = mockito::Server::new_async().await;
        let (_mocks, walks) = mock_recycle_bin(&mut server).await;
        let walks = || walks.load(std::sync::atomic::Ordering::SeqCst);
        let core = core_at("recycle-contents");
        assert!(matches!(
            core.recycle_bin_contents().await,
            Err(CoreError::Auth { .. })
        ));
        let core = logged_in_core("recycle-contents-in", &server).await;
        assert_eq!(recycled_names(&core, 0, 2).await, ["0.jpg", "1.jpg"]);
        let bin = core.recycle_bin_contents().await.expect("contents ok");
        assert_eq!(walks(), 2);
        assert_eq!(bin.items.len(), 5);
        // The folder `other` of this bin is not in the root, so nothing is missing.
        assert!(bin.complete);
        assert_eq!(recycled_names(&core, 2, 2).await, ["2.jpg", "3.jpg"]);
        assert_eq!(walks(), 2, "the listing goes on with its own walk");
    }

    /// VF-2: whatever changes the bin or the account drops the kept walk, so
    /// the next page of a listing that was under way comes from the NAS.
    #[tokio::test]
    async fn restores_deletes_and_sign_ins_drop_the_kept_recycle_walk() {
        let path = || vec!["/home/#recycle/Photos/other/x.jpg".to_string()];
        for action in [
            "nothing",
            "restore",
            "permanent delete",
            "everyday delete",
            "sign out",
            "account switch",
            "session restore",
        ] {
            let mut server = mockito::Server::new_async().await;
            let (_mocks, walks) = mock_recycle_bin(&mut server).await;
            let conn = || Connection {
                host: server.url(),
                verify_tls: true,
                pinned_cert_der: None,
                allow_untrusted_tls: false,
            };
            let core = core_at(&format!("recycle-drop-{}", action.replace(' ', "-")));
            let session = core
                .login(conn(), "alice".into(), "p".into(), None, None)
                .await
                .expect("login alice");
            recycled_names(&core, 0, 2).await;
            match action {
                "nothing" => {}
                "restore" => core.restore_recently_deleted(path()).await.expect(action),
                "permanent delete" => core.empty_recently_deleted(path()).await.expect(action),
                "everyday delete" => core
                    .delete_assets(Space::Personal, vec![1])
                    .await
                    .expect(action),
                // The mock hands out the same session id again, so only the
                // sign out itself can have dropped the walk.
                "sign out" => {
                    core.sign_out().await.expect(action);
                    assert!(matches!(
                        core.fetch_recently_deleted(2, 2).await,
                        Err(CoreError::Auth { .. })
                    ));
                    assert!(core.recycle_listing.page("S", 2, 2).is_none(), "{action}");
                    core.login(conn(), "alice".into(), "p".into(), None, None)
                        .await
                        .expect(action);
                }
                "account switch" => {
                    core.login(conn(), "bob".into(), "p".into(), None, None)
                        .await
                        .expect(action);
                }
                _ => {
                    let state = core.restore_session(conn(), session).await.expect(action);
                    assert_eq!(state, SessionState::Valid);
                }
            }
            assert_eq!(recycled_names(&core, 2, 2).await, ["2.jpg", "3.jpg"]);
            assert_eq!(
                walks.load(std::sync::atomic::Ordering::SeqCst),
                if action == "nothing" { 1 } else { 2 },
                "walks after: {action}"
            );
        }
    }

    /// VF-2: a permanent delete asks the NAS about its file, whatever a kept
    /// walk says. Here the listing showed the file, and it is gone since.
    #[tokio::test]
    async fn a_permanent_delete_does_not_trust_the_kept_recycle_walk() {
        let mut server = mockito::Server::new_async().await;
        let _login = server
            .mock("POST", "/webapi/entry.cgi")
            .match_body(mockito::Matcher::Regex("method=login".into()))
            .with_body(r#"{"success":true,"data":{"sid":"S"}}"#)
            .create_async()
            .await;
        let _listed = server
            .mock("GET", "/webapi/entry.cgi")
            .match_query(mockito::Matcher::UrlEncoded(
                "folder_path".into(),
                "/home/#recycle/Photos".into(),
            ))
            .with_body(r##"{"success":true,"data":{"files":[{"isdir":false,"name":"a.jpg","path":"/home/#recycle/Photos/a.jpg"}]}}"##)
            .expect(1)
            .create_async()
            .await;
        let _gone = mock_empty_fs_folder(&mut server, "/home/#recycle/Photos").await;
        let delete = server
            .mock("POST", "/webapi/entry.cgi")
            .match_body(mockito::Matcher::Regex("SYNO.FileStation.Delete".into()))
            .with_body(r#"{"success":true,"data":{"taskid":"t"}}"#)
            .expect(0)
            .create_async()
            .await;
        let core = logged_in_core("recycle-no-trust", &server).await;
        assert_eq!(recycled_names(&core, 0, 1).await, ["a.jpg"]);
        let err = core
            .empty_recently_deleted(vec!["/home/#recycle/Photos/a.jpg".into()])
            .await
            .unwrap_err();
        assert!(err.to_string().contains("not listed"), "got {err:?}");
        delete.assert_async().await;
    }

    #[tokio::test]
    async fn restore_recently_deleted_moves_then_reindexes_once() {
        let mut server = mockito::Server::new_async().await;
        let _login = server
            .mock("POST", "/webapi/entry.cgi")
            .match_body(mockito::Matcher::Regex("method=login".into()))
            .with_status(200)
            .with_body(r#"{"success":true,"data":{"sid":"S"}}"#)
            .create_async()
            .await;
        let _dest = mock_empty_fs_folder(&mut server, "/home/Photos/Trip/2020/05").await;
        let _src = mock_empty_fs_folder(&mut server, "/home/#recycle/Photos/Trip/2020/05").await;
        let _move = server
            .mock("POST", "/webapi/entry.cgi")
            .match_body(mockito::Matcher::AllOf(vec![
                mockito::Matcher::UrlEncoded("api".into(), "SYNO.FileStation.CopyMove".into()),
                mockito::Matcher::UrlEncoded("method".into(), "start".into()),
                mockito::Matcher::UrlEncoded(
                    "dest_folder_path".into(),
                    "/home/Photos/Trip/2020/05".into(),
                ),
            ]))
            .with_status(200)
            .with_header("content-type", "application/json")
            .with_body(r#"{"success":true,"data":{"taskid":"t1"}}"#)
            .expect(1)
            .create_async()
            .await;
        let _reindex = server
            .mock("POST", "/webapi/entry.cgi")
            .match_body(mockito::Matcher::AllOf(vec![
                mockito::Matcher::UrlEncoded("api".into(), "SYNO.Foto.Index".into()),
                mockito::Matcher::UrlEncoded("method".into(), "reindex".into()),
            ]))
            .with_status(200)
            .with_header("content-type", "application/json")
            .with_body(r#"{"success":true}"#)
            .expect(1)
            .create_async()
            .await;

        let core = logged_in_core("restore-recycle", &server).await;
        core.restore_recently_deleted(vec![
            "/home/#recycle/Photos/Trip/2020/05/IMG_0001.JPG".into()
        ])
        .await
        .expect("restore ok");
        _move.assert_async().await;
        _reindex.assert_async().await;
    }

    #[tokio::test]
    async fn restore_recently_deleted_does_not_reindex_when_a_move_fails() {
        let mut server = mockito::Server::new_async().await;
        let _login = server
            .mock("POST", "/webapi/entry.cgi")
            .match_body(mockito::Matcher::Regex("method=login".into()))
            .with_status(200)
            .with_body(r#"{"success":true,"data":{"sid":"S"}}"#)
            .create_async()
            .await;
        let _dest = mock_empty_fs_folder(&mut server, "/home/Photos").await;
        let _move = server
            .mock("POST", "/webapi/entry.cgi")
            .match_body(mockito::Matcher::Regex("SYNO.FileStation.CopyMove".into()))
            .with_status(200)
            .with_body(r#"{"success":false,"error":{"code":400}}"#)
            .create_async()
            .await;
        // If a failed move still triggered a re-index, this trap fails the test.
        let _reindex_trap = server
            .mock("POST", "/webapi/entry.cgi")
            .match_body(mockito::Matcher::Regex("method=reindex".into()))
            .expect(0)
            .with_status(200)
            .with_body(r#"{"success":true}"#)
            .create_async()
            .await;

        let core = logged_in_core("restore-recycle-fail", &server).await;
        let err = core
            .restore_recently_deleted(vec!["/home/#recycle/Photos/a.jpg".into()])
            .await
            .unwrap_err();
        // REV-F2: a File Station 400 is a file error, not a login failure.
        assert!(
            matches!(err, CoreError::UnexpectedResponse { .. }),
            "got {err:?}"
        );
        _reindex_trap.assert_async().await;
    }

    /// A restore that fails part way keeps the failure's kind (an Auth
    /// failure must still send the user to sign in) and says how many items
    /// were already restored.
    #[tokio::test]
    async fn restore_recently_deleted_partial_failure_keeps_the_kind_and_the_count() {
        let mut server = mockito::Server::new_async().await;
        let _login = server
            .mock("POST", "/webapi/entry.cgi")
            .match_body(mockito::Matcher::Regex("method=login".into()))
            .with_status(200)
            .with_body(r#"{"success":true,"data":{"sid":"S"}}"#)
            .create_async()
            .await;
        let _dest = mock_empty_fs_folder(&mut server, "/home/Photos").await;
        let _src = mock_empty_fs_folder(&mut server, "/home/#recycle/Photos").await;
        let _first_move = server
            .mock("POST", "/webapi/entry.cgi")
            .match_body(mockito::Matcher::Regex("SYNO.FileStation.CopyMove".into()))
            .with_status(200)
            .with_header("content-type", "application/json")
            .with_body(r#"{"success":true,"data":{"taskid":"t1"}}"#)
            .expect(1)
            .create_async()
            .await;
        let _second_move = server
            .mock("POST", "/webapi/entry.cgi")
            .match_body(mockito::Matcher::Regex("SYNO.FileStation.CopyMove".into()))
            .with_status(200)
            .with_header("content-type", "application/json")
            .with_body(r#"{"success":false,"error":{"code":119}}"#)
            .create_async()
            .await;

        let core = logged_in_core("restore-partial", &server).await;
        let err = core
            .restore_recently_deleted(vec![
                "/home/#recycle/Photos/a.jpg".into(),
                "/home/#recycle/Photos/b.jpg".into(),
            ])
            .await
            .unwrap_err();
        match &err {
            CoreError::Auth { message } => assert!(
                message.contains("restored 1 of 2"),
                "count missing: {message}"
            ),
            other => panic!("the Auth kind must survive a partial restore, got {other:?}"),
        }
    }

    /// An empty that fails part way keeps the failure's kind and says how
    /// many items were already permanently deleted (that is not undoable,
    /// so the user must be told).
    #[tokio::test]
    async fn empty_recently_deleted_partial_failure_keeps_the_kind_and_the_count() {
        let mut server = mockito::Server::new_async().await;
        let _login = server
            .mock("POST", "/webapi/entry.cgi")
            .match_body(mockito::Matcher::Regex("method=login".into()))
            .with_status(200)
            .with_body(r#"{"success":true,"data":{"sid":"S"}}"#)
            .create_async()
            .await;
        let mut list = |body: &'static str| {
            server
                .mock("GET", "/webapi/entry.cgi")
                .match_query(mockito::Matcher::AllOf(vec![
                    mockito::Matcher::UrlEncoded("api".into(), "SYNO.FileStation.List".into()),
                    mockito::Matcher::UrlEncoded(
                        "folder_path".into(),
                        "/home/#recycle/Photos".into(),
                    ),
                ]))
                .with_status(200)
                .with_header("content-type", "application/json")
                .with_body(body)
        };
        // a.jpg: listed as a file, deleted, then gone. b.jpg: the session
        // dies before its check (error 119).
        let _present = list(
            r##"{"success":true,"data":{"files":[{"isdir":false,"name":"a.jpg","path":"/home/#recycle/Photos/a.jpg"}]}}"##,
        )
        .expect(1)
        .create_async()
        .await;
        let _gone = list(r#"{"success":true,"data":{"files":[]}}"#)
            .expect(1)
            .create_async()
            .await;
        let _dead = list(r#"{"success":false,"error":{"code":119}}"#)
            .create_async()
            .await;
        let _del = server
            .mock("POST", "/webapi/entry.cgi")
            .match_body(mockito::Matcher::Regex("SYNO.FileStation.Delete".into()))
            .with_status(200)
            .with_header("content-type", "application/json")
            .with_body(r#"{"success":true,"data":{"taskid":"t2"}}"#)
            .expect(1)
            .create_async()
            .await;

        let core = logged_in_core("empty-partial", &server).await;
        let err = core
            .empty_recently_deleted(vec![
                "/home/#recycle/Photos/a.jpg".into(),
                "/home/#recycle/Photos/b.jpg".into(),
            ])
            .await
            .unwrap_err();
        match &err {
            CoreError::Auth { message } => assert!(
                message.contains("permanently deleted 1 of 2"),
                "count missing: {message}"
            ),
            other => panic!("the Auth kind must survive a partial empty, got {other:?}"),
        }
        _del.assert_async().await;
    }

    #[tokio::test]
    async fn empty_recently_deleted_permanently_deletes_each_path() {
        let mut server = mockito::Server::new_async().await;
        let _login = server
            .mock("POST", "/webapi/entry.cgi")
            .match_body(mockito::Matcher::Regex("method=login".into()))
            .with_status(200)
            .with_body(r#"{"success":true,"data":{"sid":"S"}}"#)
            .create_async()
            .await;
        // The delete first confirms the entry is a listed FILE (one listing
        // that shows a.jpg), then polls until it is gone (the empty listing).
        // mockito serves the earlier mock until its expected hit is used up.
        let _present = server
            .mock("GET", "/webapi/entry.cgi")
            .match_query(mockito::Matcher::AllOf(vec![
                mockito::Matcher::UrlEncoded("api".into(), "SYNO.FileStation.List".into()),
                mockito::Matcher::UrlEncoded(
                    "folder_path".into(),
                    "/home/#recycle/Photos".into(),
                ),
            ]))
            .with_status(200)
            .with_header("content-type", "application/json")
            .with_body(
                r##"{"success":true,"data":{"files":[{"isdir":false,"name":"a.jpg","path":"/home/#recycle/Photos/a.jpg"}]}}"##,
            )
            .expect(1)
            .create_async()
            .await;
        let _src = mock_empty_fs_folder(&mut server, "/home/#recycle/Photos").await;
        let _del = server
            .mock("POST", "/webapi/entry.cgi")
            .match_body(mockito::Matcher::AllOf(vec![
                mockito::Matcher::UrlEncoded("api".into(), "SYNO.FileStation.Delete".into()),
                mockito::Matcher::UrlEncoded("method".into(), "start".into()),
            ]))
            .with_status(200)
            .with_header("content-type", "application/json")
            .with_body(r#"{"success":true,"data":{"taskid":"t2"}}"#)
            .expect(1)
            .create_async()
            .await;

        let core = logged_in_core("empty-recycle", &server).await;
        core.empty_recently_deleted(vec!["/home/#recycle/Photos/a.jpg".into()])
            .await
            .expect("empty ok");
        _present.assert_async().await;
        _del.assert_async().await;
    }

    #[tokio::test]
    async fn empty_recently_deleted_deletes_nothing_when_any_path_is_outside_the_recycle_bin() {
        let mut server = mockito::Server::new_async().await;
        let _login = server
            .mock("POST", "/webapi/entry.cgi")
            .match_body(mockito::Matcher::Regex("method=login".into()))
            .with_status(200)
            .with_body(r#"{"success":true,"data":{"sid":"S"}}"#)
            .create_async()
            .await;
        // The valid first path must NOT be deleted either: the batch is
        // checked as a whole before any delete goes out.
        let _del_trap = server
            .mock("POST", "/webapi/entry.cgi")
            .match_body(mockito::Matcher::Regex("SYNO.FileStation.Delete".into()))
            .expect(0)
            .with_status(200)
            .with_body(r#"{"success":true}"#)
            .create_async()
            .await;

        let core = logged_in_core("empty-recycle-guard", &server).await;
        let err = core
            .empty_recently_deleted(vec![
                "/home/#recycle/Photos/a.jpg".into(),
                "/home/Photos/iPhone/IMG_0001.JPG".into(),
            ])
            .await
            .unwrap_err();
        assert!(
            matches!(err, CoreError::UnexpectedResponse { .. }),
            "got {err:?}"
        );
        _del_trap.assert_async().await;
    }

    #[tokio::test]
    async fn restore_recently_deleted_moves_nothing_when_any_path_is_outside_the_recycle_bin() {
        let mut server = mockito::Server::new_async().await;
        let _login = server
            .mock("POST", "/webapi/entry.cgi")
            .match_body(mockito::Matcher::Regex("method=login".into()))
            .with_status(200)
            .with_body(r#"{"success":true,"data":{"sid":"S"}}"#)
            .create_async()
            .await;
        let _move_trap = server
            .mock("POST", "/webapi/entry.cgi")
            .match_body(mockito::Matcher::Regex("SYNO.FileStation.CopyMove".into()))
            .expect(0)
            .with_status(200)
            .with_body(r#"{"success":true}"#)
            .create_async()
            .await;

        let core = logged_in_core("restore-recycle-guard", &server).await;
        let err = core
            .restore_recently_deleted(vec![
                "/home/#recycle/Photos/a.jpg".into(),
                "/home/#recycle/Photos/../x/b.jpg".into(),
            ])
            .await
            .unwrap_err();
        assert!(
            matches!(err, CoreError::UnexpectedResponse { .. }),
            "got {err:?}"
        );
        _move_trap.assert_async().await;
    }

    #[tokio::test]
    async fn recycle_thumbnail_returns_image_bytes() {
        let mut server = mockito::Server::new_async().await;
        let _login = server
            .mock("POST", "/webapi/entry.cgi")
            .match_body(mockito::Matcher::Regex("method=login".into()))
            .with_status(200)
            .with_body(r#"{"success":true,"data":{"sid":"S"}}"#)
            .create_async()
            .await;
        let payload = b"RECYCLE-THUMB".to_vec();
        let _thumb = server
            .mock("GET", "/webapi/entry.cgi")
            .match_query(mockito::Matcher::AllOf(vec![
                mockito::Matcher::UrlEncoded("api".into(), "SYNO.FileStation.Thumb".into()),
                mockito::Matcher::UrlEncoded("path".into(), "/home/#recycle/Photos/a.jpg".into()),
            ]))
            .with_status(200)
            .with_header("content-type", "image/jpeg")
            .with_body(payload.clone())
            .create_async()
            .await;

        let core = logged_in_core("recycle-thumb", &server).await;
        let bytes = core
            .recycle_thumbnail("/home/#recycle/Photos/a.jpg".into(), "small".into())
            .await
            .expect("thumb ok");
        assert_eq!(bytes, payload);
    }

    #[tokio::test]
    async fn fetch_recently_deleted_without_login_returns_auth_error() {
        let core = core_at("fetch-recycle-noauth");
        let err = core.fetch_recently_deleted(0, 50).await.unwrap_err();
        assert!(matches!(err, CoreError::Auth { .. }), "got {err:?}");
    }

    #[tokio::test]
    async fn recycle_bin_status_reads_the_user_home_setting() {
        let mut server = mockito::Server::new_async().await;
        let _login = server
            .mock("POST", "/webapi/entry.cgi")
            .match_body(mockito::Matcher::Regex("method=login".into()))
            .with_status(200)
            .with_body(r#"{"success":true,"data":{"sid":"S"}}"#)
            .create_async()
            .await;
        let _home = server
            .mock("GET", "/webapi/entry.cgi")
            .match_query(mockito::Matcher::AllOf(vec![
                mockito::Matcher::UrlEncoded("api".into(), "SYNO.Core.User.Home".into()),
                mockito::Matcher::UrlEncoded("method".into(), "get".into()),
            ]))
            .with_status(200)
            .with_header("content-type", "application/json")
            .with_body(r#"{"success":true,"data":{"enable":true,"enable_recycle_bin":false}}"#)
            .create_async()
            .await;

        let core = logged_in_core("recycle-status", &server).await;
        assert_eq!(
            core.recycle_bin_status().await.expect("status ok"),
            RecycleBinStatus::Disabled
        );
    }

    #[tokio::test]
    async fn recycle_bin_status_without_login_returns_auth_error() {
        let core = core_at("recycle-status-noauth");
        let err = core.recycle_bin_status().await.unwrap_err();
        assert!(matches!(err, CoreError::Auth { .. }), "got {err:?}");
    }

    // --- Non-destructive edit save (upload NEW file, then reindex) --------

    #[tokio::test]
    async fn save_edited_photo_uploads_to_edited_folder_then_reindexes_once() {
        let mut server = mockito::Server::new_async().await;
        let _login = server
            .mock("POST", "/webapi/entry.cgi")
            .match_body(mockito::Matcher::Regex("method=login".into()))
            .with_status(200)
            .with_body(r#"{"success":true,"data":{"sid":"S"}}"#)
            .create_async()
            .await;
        // The upload lands the NEW edited copy in /home/Photos/Edited under the
        // new filename; overwrite=false, so the original is never at risk.
        let _upload = server
            .mock("POST", "/webapi/entry.cgi")
            .match_query(mockito::Matcher::Any)
            .match_body(mockito::Matcher::AllOf(vec![
                mockito::Matcher::Regex("SYNO.FileStation.Upload".into()),
                mockito::Matcher::Regex(r#"name="path"\r\n\r\n/home/Photos/Edited"#.into()),
                mockito::Matcher::Regex(r#"name="overwrite"\r\n\r\nfalse"#.into()),
                mockito::Matcher::Regex(r#"filename="sunset-edited-101010.jpg""#.into()),
            ]))
            .with_status(200)
            .with_header("content-type", "application/json")
            .with_body(r#"{"success":true}"#)
            .expect(1)
            .create_async()
            .await;
        let _reindex = server
            .mock("POST", "/webapi/entry.cgi")
            .match_body(mockito::Matcher::AllOf(vec![
                mockito::Matcher::UrlEncoded("api".into(), "SYNO.Foto.Index".into()),
                mockito::Matcher::UrlEncoded("method".into(), "reindex".into()),
            ]))
            .with_status(200)
            .with_header("content-type", "application/json")
            .with_body(r#"{"success":true}"#)
            .expect(1)
            .create_async()
            .await;

        let core = logged_in_core("save-edited", &server).await;
        core.save_edited_photo(
            "sunset-edited-101010.jpg".into(),
            b"EDITEDJPEGBYTES".to_vec(),
        )
        .await
        .expect("save_edited_photo ok");
        _upload.assert_async().await;
        _reindex.assert_async().await;
    }

    /// Once the upload succeeded the edit is safely on the NAS. A failing
    /// re-index must not report the save as failed: a retry would upload
    /// the same name again and fail (overwrite=false) or add a duplicate.
    #[tokio::test]
    async fn save_edited_photo_succeeds_when_only_the_reindex_fails() {
        let mut server = mockito::Server::new_async().await;
        let _login = server
            .mock("POST", "/webapi/entry.cgi")
            .match_body(mockito::Matcher::Regex("method=login".into()))
            .with_status(200)
            .with_body(r#"{"success":true,"data":{"sid":"S"}}"#)
            .create_async()
            .await;
        let upload = server
            .mock("POST", "/webapi/entry.cgi")
            .match_query(mockito::Matcher::Any)
            .match_body(mockito::Matcher::Regex("SYNO.FileStation.Upload".into()))
            .with_status(200)
            .with_header("content-type", "application/json")
            .with_body(r#"{"success":true}"#)
            .expect(1)
            .create_async()
            .await;
        let reindex = server
            .mock("POST", "/webapi/entry.cgi")
            .match_body(mockito::Matcher::Regex("method=reindex".into()))
            .with_status(200)
            .with_header("content-type", "application/json")
            .with_body(r#"{"success":false,"error":{"code":119}}"#)
            .expect(1)
            .create_async()
            .await;

        let core = logged_in_core("save-edited-reindex-fails", &server).await;
        core.save_edited_photo("x-edited.jpg".into(), b"JPEG".to_vec())
            .await
            .expect("an uploaded edit is saved even if the re-index fails");
        upload.assert_async().await;
        reindex.assert_async().await;
    }

    #[tokio::test]
    async fn save_edited_photo_does_not_reindex_when_upload_fails() {
        let mut server = mockito::Server::new_async().await;
        let _login = server
            .mock("POST", "/webapi/entry.cgi")
            .match_body(mockito::Matcher::Regex("method=login".into()))
            .with_status(200)
            .with_body(r#"{"success":true,"data":{"sid":"S"}}"#)
            .create_async()
            .await;
        let _upload = server
            .mock("POST", "/webapi/entry.cgi")
            .match_query(mockito::Matcher::Any)
            .match_body(mockito::Matcher::Regex("SYNO.FileStation.Upload".into()))
            .with_status(200)
            .with_header("content-type", "application/json")
            .with_body(r#"{"success":false,"error":{"code":400}}"#)
            .create_async()
            .await;
        // A failed upload must never trigger a re-index: there is nothing new
        // to index, so this trap fails the test if reindex is ever sent.
        let _reindex_trap = server
            .mock("POST", "/webapi/entry.cgi")
            .match_body(mockito::Matcher::Regex("method=reindex".into()))
            .expect(0)
            .with_status(200)
            .with_body(r#"{"success":true}"#)
            .create_async()
            .await;

        let core = logged_in_core("save-edited-fail", &server).await;
        let err = core
            .save_edited_photo("broken-edited-1.jpg".into(), b"J".to_vec())
            .await
            .unwrap_err();
        // REV-F2: a File Station 400 is a file error, not a login failure.
        assert!(
            matches!(err, CoreError::UnexpectedResponse { .. }),
            "got {err:?}"
        );
        _reindex_trap.assert_async().await;
    }

    #[tokio::test]
    async fn save_edited_photo_without_login_returns_auth_error() {
        let core = core_at("save-edited-noauth");
        let err = core
            .save_edited_photo("x-edited-1.jpg".into(), b"J".to_vec())
            .await
            .unwrap_err();
        assert!(matches!(err, CoreError::Auth { .. }), "got {err:?}");
    }
}

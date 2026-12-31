//! The recycle bin walk that one listing in progress is paging through (VF-2).
//!
//! Listing the recycle bin walks its whole tree, so walking again for every
//! page made a large bin slow. The page at offset 0 walks and keeps the result
//! here, and the later pages of that listing are cut from it.
//!
//! For display only. A restore or a delete never reads this: each checks its
//! path with File Station itself. The kept walk goes as soon as
//! - the last page was handed out, or a new listing starts at offset 0,
//! - a restore, a permanent delete or an everyday delete starts, and again
//!   when it ends, whatever the outcome (nothing is kept in between),
//! - anybody signs in or out,
//! - it is `MAX_AGE` old.
//!
//! Without a kept walk a page is walked for on its own, as it always was.

use models::RecycleItem;
use std::sync::{Mutex, MutexGuard};
use std::time::{Duration, Instant};

/// Both apps ask for the next page as soon as they have one. This only bounds
/// how stale a page can be when a listing was left half way.
const MAX_AGE: Duration = Duration::from_secs(30);

#[derive(Default)]
pub(crate) struct RecycleListing(Mutex<State>);

#[derive(Default)]
struct State {
    kept: Option<Kept>,
    /// Goes up whenever a kept walk is dropped, so that a walk which was
    /// under way at that moment is not kept when it finishes.
    generation: u64,
    /// Restores and deletes under way.
    changes: u32,
}

struct Kept {
    sid: String,
    items: Vec<RecycleItem>,
    walked_at: Instant,
}

impl State {
    fn forget(&mut self) {
        self.kept = None;
        self.generation += 1;
    }
}

impl RecycleListing {
    fn state(&self) -> MutexGuard<'_, State> {
        self.0.lock().expect("recycle listing mutex poisoned")
    }

    /// Drops the kept walk, and the one under way if there is one.
    pub(crate) fn forget(&self) {
        self.state().forget();
    }

    /// A new listing starts. Returns the ticket `keep` needs.
    pub(crate) fn begin(&self) -> u64 {
        let mut state = self.state();
        state.forget();
        state.generation
    }

    /// Keeps the finished walk of the listing `ticket` belongs to, unless
    /// something since `begin` could have changed the bin or the account.
    pub(crate) fn keep(&self, ticket: u64, sid: &str, items: Vec<RecycleItem>) {
        let mut state = self.state();
        if state.generation == ticket && state.changes == 0 {
            state.kept = Some(Kept {
                sid: sid.to_string(),
                items,
                walked_at: Instant::now(),
            });
        }
    }

    /// A page of the kept walk, or `None` when there is none to use for the
    /// session `sid`. A short page is the last one, so the walk goes with it.
    pub(crate) fn page(&self, sid: &str, offset: u32, limit: u32) -> Option<Vec<RecycleItem>> {
        let mut state = self.state();
        let kept = state.kept.as_ref()?;
        if kept.sid != sid || kept.walked_at.elapsed() >= MAX_AGE {
            state.forget();
            return None;
        }
        let page = synology_api::recycle_page(&kept.items, offset, limit);
        if page.len() < limit as usize {
            state.forget();
        }
        Some(page)
    }

    /// Hold the result for as long as a restore or delete runs. Released on
    /// every way out, a cancelled call included.
    pub(crate) fn change(&self) -> Change<'_> {
        let mut state = self.state();
        state.forget();
        state.changes += 1;
        Change(self)
    }
}

pub(crate) struct Change<'a>(&'a RecycleListing);

impl Drop for Change<'_> {
    fn drop(&mut self) {
        let mut state = self.0.state();
        state.forget();
        state.changes -= 1;
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use models::MediaKind;

    fn walk(n: i64) -> Vec<RecycleItem> {
        (0..n)
            .map(|i| RecycleItem {
                media_kind: MediaKind::Photo,
                recycle_path: format!("/home/#recycle/Photos/{i}.jpg"),
                filename: format!("{i}.jpg"),
                deleted_at: -i,
                file_size: 1,
            })
            .collect()
    }

    fn names(page: Option<Vec<RecycleItem>>) -> Option<Vec<String>> {
        page.map(|items| items.into_iter().map(|i| i.filename).collect())
    }

    #[test]
    fn later_pages_come_from_the_kept_walk_until_the_last_one() {
        let listing = RecycleListing::default();
        let ticket = listing.begin();
        listing.keep(ticket, "S", walk(5));
        assert_eq!(
            names(listing.page("S", 2, 2)),
            Some(vec!["2.jpg".into(), "3.jpg".into()])
        );
        assert_eq!(names(listing.page("S", 4, 2)), Some(vec!["4.jpg".into()]));
        assert_eq!(names(listing.page("S", 2, 2)), None, "the listing is over");
    }

    #[test]
    fn a_new_listing_drops_the_kept_walk_and_the_one_under_way() {
        let listing = RecycleListing::default();
        let first = listing.begin();
        listing.keep(first, "S", walk(5));
        let second = listing.begin();
        assert_eq!(names(listing.page("S", 2, 2)), None);
        listing.begin();
        listing.keep(second, "S", walk(5));
        assert_eq!(names(listing.page("S", 2, 2)), None);
    }

    #[test]
    fn a_walk_that_overlaps_a_change_is_never_kept() {
        let listing = RecycleListing::default();
        // The walk ends while the change still runs, started before it or in it.
        let before = listing.begin();
        let change = listing.change();
        listing.keep(before, "S", walk(5));
        assert_eq!(names(listing.page("S", 2, 2)), None);
        let during = listing.begin();
        listing.keep(during, "S", walk(5));
        assert_eq!(names(listing.page("S", 2, 2)), None);
        // The walk ends after the change did.
        let during = listing.begin();
        drop(change);
        listing.keep(during, "S", walk(5));
        assert_eq!(names(listing.page("S", 2, 2)), None);
        // And afterwards a listing is kept again.
        let after = listing.begin();
        listing.keep(after, "S", walk(5));
        assert!(listing.page("S", 2, 2).is_some());
    }

    #[test]
    fn a_walk_of_another_session_or_an_old_one_is_not_used() {
        let listing = RecycleListing::default();
        let ticket = listing.begin();
        listing.keep(ticket, "S", walk(5));
        assert_eq!(names(listing.page("OTHER", 2, 2)), None);

        let ticket = listing.begin();
        listing.keep(ticket, "S", walk(5));
        listing.state().kept.as_mut().unwrap().walked_at =
            Instant::now().checked_sub(MAX_AGE).unwrap();
        assert_eq!(names(listing.page("S", 2, 2)), None);
    }
}

//! Removes files that nothing will ever use again: partial downloads that a
//! crash left in the cache, and the originals of builds before `3478f2b`.
//!
//! The old builds wrote every downloaded original straight into the system temp
//! folder as `syno-orig-` plus 16 lowercase hex digits (`cache_digest`), and
//! nothing ever removed them. Current builds write the same names only into
//! `<cache_dir>/originals`, which this never looks at. Local copies only: the
//! photos themselves are on the NAS.

use std::path::{Path, PathBuf};
use std::time::Duration;

/// Starts the name of a file in the cache that is still being written.
pub(crate) const PARTIAL_PREFIX: &str = ".tmp-";

/// Younger files are left alone. An old build may still be open next to this
/// one and be showing such a file; the next start after a day removes it.
const MIN_AGE: Duration = Duration::from_secs(24 * 60 * 60);

/// Sweeps the system temp folder once, on a thread of its own so that a full
/// temp folder never delays the start of the app.
///
/// Does nothing when `db_dir` itself lies in the temp folder: such a core is a
/// throwaway one (a test, a demo) and has no business with the files of the
/// installed app. The same if either path cannot be resolved.
pub(crate) fn start(db_dir: &Path) {
    let temp = std::env::temp_dir();
    let (Ok(temp_real), Ok(db_real)) = (temp.canonicalize(), db_dir.canonicalize()) else {
        return;
    };
    if db_real.starts_with(&temp_real) {
        return;
    }
    // No thread, no sweep: the next start tries again.
    let _ = std::thread::Builder::new()
        .name("temp-sweep".into())
        .spawn(move || sweep(&temp, MIN_AGE, is_old_original));
}

/// Sweeps the partial downloads in `dirs`, on a thread of its own as well. One
/// that is still running, here or in another process, was written to recently.
pub(crate) fn start_partial(dirs: [PathBuf; 2]) {
    let _ = std::thread::Builder::new()
        .name("cache-sweep".into())
        .spawn(move || {
            for dir in dirs {
                sweep(&dir, MIN_AGE, |name| name.starts_with(PARTIAL_PREFIX));
            }
        });
}

/// Deletes the regular files directly in `dir` whose name `is_ours` accepts
/// and that were last written at least `min_age` ago. Never a folder, never a link
/// and never what a link points to. Every error is ignored.
fn sweep(dir: &Path, min_age: Duration, is_ours: fn(&str) -> bool) {
    for entry in std::fs::read_dir(dir).into_iter().flatten().flatten() {
        if !entry.file_name().to_str().is_some_and(is_ours) {
            continue;
        }
        // `DirEntry::metadata` describes the entry itself, not a link target.
        let Ok(meta) = entry.metadata() else { continue };
        let old = meta
            .modified()
            .ok()
            .and_then(|at| at.elapsed().ok())
            .is_some_and(|age| age >= min_age);
        if meta.is_file() && old {
            let _ = std::fs::remove_file(entry.path());
        }
    }
}

fn is_old_original(name: &str) -> bool {
    name.strip_prefix("syno-orig-").is_some_and(|digest| {
        digest.len() == 16
            && digest
                .bytes()
                .all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f'))
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::SystemTime;

    const DAY: Duration = Duration::from_secs(24 * 60 * 60);

    /// A new folder of this test, standing in for the system temp folder.
    fn folder(label: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!(
            "photoscore-sweep-{label}-{}-{}",
            std::process::id(),
            SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        std::fs::create_dir(&dir).unwrap();
        dir
    }

    fn file(dir: &Path, name: &str, modified: SystemTime) -> PathBuf {
        let path = dir.join(name);
        std::fs::write(&path, b"ORIGINAL").unwrap();
        std::fs::OpenOptions::new()
            .write(true)
            .open(&path)
            .unwrap()
            .set_modified(modified)
            .unwrap();
        path
    }

    #[test]
    fn removes_only_old_files_with_the_exact_name() {
        let dir = folder("names");
        let now = SystemTime::now();
        let old = now - 2 * DAY;
        let gone = [
            file(&dir, "syno-orig-0123456789abcdef", old),
            file(&dir, "syno-orig-a318826aeb3b08f3", old),
        ];
        let kept = [
            // Written within the last day, or dated in the future.
            file(&dir, "syno-orig-1111111111111111", now),
            file(&dir, "syno-orig-2222222222222222", now + 2 * DAY),
            // Not the exact name.
            file(&dir, "syno-orig-0123456789abcde", old),
            file(&dir, "syno-orig-0123456789abcdef0", old),
            file(&dir, "syno-orig-0123456789ABCDEA", old),
            file(&dir, "syno-orig-0123456789abcdeg", old),
            file(&dir, "syno-orig-0123456789abcdef.jpg", old),
            file(&dir, "my-syno-orig-0123456789abcdef", old),
            file(&dir, "holiday.jpg", old),
        ];
        sweep(&dir, MIN_AGE, is_old_original);
        for path in &gone {
            assert!(!path.exists(), "left behind: {path:?}");
        }
        for path in &kept {
            assert!(path.exists(), "wrongly removed: {path:?}");
        }
    }

    #[test]
    fn removes_only_old_partial_downloads_from_the_cache() {
        let (originals, thumbs) = (folder("originals"), folder("thumbs"));
        let now = SystemTime::now();
        let old = now - 2 * DAY;
        let gone = [
            file(&originals, ".tmp-12-0123456789abcdef-0", old),
            file(&thumbs, ".tmp-12-0123456789abcdef-1", old),
        ];
        let kept = [
            file(&originals, ".tmp-12-0123456789abcdef-2", now),
            file(&originals, "syno-orig-0123456789abcdef", old),
            file(&thumbs, "0123456789abcdef", old),
        ];
        start_partial([originals, thumbs]);
        let deadline = std::time::Instant::now() + Duration::from_secs(10);
        while gone.iter().any(|p| p.exists()) && std::time::Instant::now() < deadline {
            std::thread::sleep(Duration::from_millis(20));
        }
        assert!(gone.iter().all(|p| !p.exists()), "left behind");
        assert!(kept.iter().all(|p| p.exists()), "wrongly removed");
    }

    #[test]
    fn leaves_folders_and_what_is_inside_them() {
        let dir = folder("folders");
        let old = SystemTime::now() - 2 * DAY;
        let full = dir.join("syno-orig-0123456789abcdef");
        let empty = dir.join("syno-orig-fedcba9876543210");
        std::fs::create_dir(&full).unwrap();
        std::fs::create_dir(&empty).unwrap();
        let inside = file(&full, "syno-orig-0123456789abcdef", old);
        sweep(&dir, Duration::ZERO, is_old_original);
        assert!(inside.exists() && empty.exists());
    }

    /// A link with the exact name: neither the link nor its target goes.
    #[test]
    fn leaves_links_and_their_targets() {
        let dir = folder("links");
        let elsewhere = folder("links-target");
        let target = file(&elsewhere, "syno-orig-0123456789abcdef", SystemTime::now());
        let link = dir.join("syno-orig-0123456789abcdef");
        #[cfg(unix)]
        std::os::unix::fs::symlink(&target, &link).unwrap();
        // A file link needs a privilege on Windows, a junction does not.
        #[cfg(windows)]
        let file_link = dir.join("syno-orig-fedcba9876543210");
        #[cfg(windows)]
        let has_file_link = std::os::windows::fs::symlink_file(&target, &file_link).is_ok();
        #[cfg(windows)]
        assert!(std::process::Command::new("cmd")
            .args(["/C", "mklink", "/J"])
            .args([&link, &elsewhere])
            .output()
            .unwrap()
            .status
            .success());
        sweep(&dir, Duration::ZERO, is_old_original);
        assert!(link.symlink_metadata().is_ok(), "the link was removed");
        assert!(target.exists(), "the target was removed");
        #[cfg(windows)]
        {
            println!("file link checked: {has_file_link}");
            assert!(!has_file_link || file_link.symlink_metadata().is_ok());
        }
    }

    #[test]
    fn a_missing_folder_is_ignored() {
        sweep(
            &folder("missing").join("nothing-here"),
            Duration::ZERO,
            is_old_original,
        );
    }
}

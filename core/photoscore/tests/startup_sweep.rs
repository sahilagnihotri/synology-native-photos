//! Opening the core removes originals that old builds left in the system temp
//! folder. This file holds a single test on purpose: it points the temp folder
//! of its whole process at a folder of its own before the core is opened, so
//! the real one is never swept.

use photoscore::PhotosCore;
use std::path::{Path, PathBuf};
use std::time::{Duration, SystemTime};

fn old_original(dir: &Path) -> PathBuf {
    let path = dir.join("syno-orig-0123456789abcdef");
    std::fs::write(&path, b"ORIGINAL").unwrap();
    std::fs::OpenOptions::new()
        .write(true)
        .open(&path)
        .unwrap()
        .set_modified(SystemTime::now() - Duration::from_secs(48 * 60 * 60))
        .unwrap();
    path
}

fn open_core(data: &Path) {
    std::fs::create_dir_all(data.join("db")).unwrap();
    std::fs::create_dir_all(data.join("cache/originals")).unwrap();
    PhotosCore::new(
        data.join("db").to_string_lossy().into(),
        data.join("cache").to_string_lossy().into(),
    )
    .expect("core opens");
}

#[test]
fn opening_the_core_sweeps_the_temp_folder_unless_its_data_is_in_there() {
    let root =
        std::env::temp_dir().join(format!("photoscore-startup-sweep-{}", std::process::id()));
    let temp = root.join("temp");
    std::fs::create_dir_all(&temp).unwrap();
    for name in ["TMPDIR", "TMP", "TEMP"] {
        std::env::set_var(name, &temp);
    }
    assert_eq!(
        std::env::temp_dir().canonicalize().unwrap(),
        temp.canonicalize().unwrap(),
        "the real temp folder must be out of reach before the core opens"
    );
    let orphan = old_original(&temp);

    // A core with its data inside the temp folder is a test or a demo.
    open_core(&temp.join("throwaway"));
    std::thread::sleep(Duration::from_millis(500));
    assert!(orphan.exists(), "a throwaway core must not sweep");

    // The installed app: its data is elsewhere. The sweep runs on its own
    // thread, so give it time.
    let data = root.join("data");
    open_core(&data);
    let current = old_original(&data.join("cache/originals"));
    let partial = data.join("cache/originals/.tmp-1-0123456789abcdef-0");
    std::fs::rename(old_original(&data), &partial).unwrap();
    open_core(&data);
    let deadline = std::time::Instant::now() + Duration::from_secs(10);
    while (orphan.exists() || partial.exists()) && std::time::Instant::now() < deadline {
        std::thread::sleep(Duration::from_millis(20));
    }
    assert!(!orphan.exists(), "the old original is still there");
    assert!(!partial.exists(), "the partial download is still there");
    assert!(
        current.exists(),
        "the current originals folder is not swept"
    );
}

# Core worker notes, 2026-12-31

All runs on Windows against the mock server and temporary folders.

## REV-F2a: early stop of the completion poll

- `wait_until_gone_from_recycle` gives up after 5 polls in a row with the same
  File Station code (about a second at 250 ms). The error text is the one of a
  full timeout ("may or may not have finished"). Another code, a listing that
  still shows the file, an unreadable answer or a network error starts the
  count again; network errors alone still use the whole window.
- Falsified: limit raised to 500: both "gives up" tests fail (more than 5
  requests). Limit 1: all three new tests fail. Counting any code, or never
  resetting the count: the "not in a row" test fails.
- synology-api: 270 passed, 0 failed, 1 ignored (`real_nas_ignored`).

## VC-4: originals on an account switch

- New test `an_account_switch_removes_downloaded_originals`. No code change.
- Falsified: without `clear_account_caches` in `bind_index_to_account` only
  this test fails (the original of the first account is still there). With the
  caches cleared on every sign in, its "same account keeps it" half fails.

## VC-5: sweep of old originals in the system temp folder

- Old name: `syno-orig-` plus 16 lowercase hex digits, directly in the temp
  folder. Current code writes that name only into `<cache_dir>/originals`.
- `temp_sweep::start` runs once per `PhotosCore::new`, on its own thread.
  Files written in the last 24 hours stay, because an old build may still be
  open next to a new one.
- A core whose `db_dir` lies inside the temp folder never sweeps. That covers
  every test and demo, C# and Swift included, without a change of the
  constructor. `tests/startup_sweep.rs` points TMP, TEMP and TMPDIR of its own
  process at its own folder first and asserts that before it opens the core.
- Falsified, each alone: no age limit, no length check, no digit check, loose
  prefix (names test fails); no `is_file` check (links test fails, a file link
  was removed); no guard for a core inside temp, and `start` not called
  (startup test fails). A folder survives without the `is_file` check too,
  since `remove_file` refuses folders.
- Not covered: builds of one early day (before `f884666`) wrote
  `syno-orig-<id>-<cache_key>`; those do not match and stay. A crash could
  also leave `.tmp-<pid>-<hash>-<n>` there; not swept, the name is too general.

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

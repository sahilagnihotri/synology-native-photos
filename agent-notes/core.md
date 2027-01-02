# Notes of worker `core`

## R4-10: sign out clears the local index

- Done in the core, for all three apps. `sign_out` empties the rows, the albums, the app state, the crawl progress and the recorded account. The next sign in, also of the same user, reads the whole library again.
- Who calls `sign_out`: only the user's own Sign Out (`SignOutController` on the Mac, `SignInModel.SignOutAsync` on Windows and Linux). An expired session goes through `RootView` and `SignInModel.SessionLost`, which never call it. So no new interface is needed to tell the two apart. Whoever adds a call to `sign_out` for an expired session would throw the index away.
- A plain SQLite delete left file names, albums and the account readable in the database file and its log (seen in a test that reads the bytes). The clear overwrites the pages and empties the log. The older path, an account switch without a sign out, still uses the plain delete.
- A running sync has the index. It stops at its next page and the clear happens when it hands the index back. Until then nobody can sign in (waits up to 15 seconds, then "store busy").
- The clear is recorded in a file `index-clear-due` beside the database before it starts, so a crash or a failure is repeated at the next start and at the next sign in. A sign in fails as long as the clear fails.
- Open, for the app owners: `sign_out` can now return an error when the clear failed. The Mac reads any error as "the NAS did not confirm" and Windows drops it. The core repeats the clear by itself, so nothing is lost, but the user is not told at once.

## Doc comments of exported functions are part of the bindings

A changed doc comment on an exported function changes its UniFFI checksum (`sign_out`: 35240 became 24730). An app with the old bindings then refuses to start the core. So the new behaviour is described inside the function for now. At the next change of the bindings, replace the doc comment of `sign_out`.

## R1-12: the mock tests check what is sent

- The mocks in `recycle`, `recycle_guard`, `file_station_codes`, `session_expiry`, `redirect` and `delete_item` now demand the exact parameters (one more or one less fails), and all but the redirect mocks also the `X-SYNO-TOKEN` header. `Matcher::Any` is left only in traps that must never be hit (`expect(0)`).
- An unmatched request gets a 501 from mockito, which is also an error. So a test that expects an error must also assert that its mock was hit, or it passes for the wrong reason. Those tests do that now.
- Seen failing: 17 changes of the sent parameters in a copy (restore that overwrites, copies or goes to another folder, a delete with an extra parameter, a missing `_sid` or token, wrong versions, an upload that overwrites and more). All were caught.
- No defect in the source was found by this.

## R3-8: the reconcile no longer holds the whole library in memory

- Measured in a release build with 100,000 rows with realistic metadata, pages of 200, no network. Peak memory of the process: 135 MB before, 14 MB now (151 MB and 14 MB when every row changed). Time: 0.17 s before, 0.35 s now (2.4 s and 2.5 to 3.2 s when every row changed). The extra 0.2 s is spread over 500 pages, each of which waits for the NAS anyway. The machine was busy, so read the times as rough.
- Now only the ids are loaded at the start, and the rows of a page are looked up by key.
- The sweep rules are the same code with the same inputs. All reconcile tests, the new ones too, also pass on the old reconcile, and old and new leave the same 100,000 rows after a sync that changes all of them.
- A trap that the obvious version falls into: a photo that the user deletes during a sync is taken out through the second connection. A page that the NAS put together earlier still lists it, and a plain lookup would write it back. An id that was there at the start and has no row now is therefore skipped.

## AV-5: plan only

- `documentation/plans/2027-01-02-account-identity-by-nas.md`. Nothing is built.
- The reverse case is the worse one and exists today: another NAS at the same LAN address with the same user name, once its certificate is approved, gets the old rows. Item ids are per NAS, so a delete from such a row would reach another photo. Found by reading, not reproduced.
- What an account without admin rights can read is not documented as far as a web search shows. It has to be measured.

## Review finding on `7f9288e`: files survived a quit during the sign out

- The caches were cleared only after the logout call. An app that was quit while the NAS did not answer left the thumbnails and originals of the old account, and by then nothing said whose they were.
- Now they are cleared together with the index, before the marker goes, and a cache that cannot be emptied keeps the marker. Nothing is cleared after the logout any more: that could hit the files of the next account.
- That late clear also caught downloads that were still running at the sign out. They are now refused when they end (`keep_in_cache`).
- New on Windows: a file that another program holds open, for example a video in a player, makes the clear fail. Then the next sign in fails with a storage error until that program lets go. Before, the file stayed on disk without a word. The repeat of the removal (up to 3 times, for a thumbnail that arrives at that moment) has no test.

## CORE-2: a switch of account clears like a sign out

- A sign in to another account now uses the same clear as a sign out: rows overwritten, log emptied, caches removed, and a marker that repeats it after a crash or a failure. Before, a quit between the new owner and the cache clear left the files of the old account here too.
- It also runs when the index has no owner, so files that an earlier build left behind go at the next sign in.
- Changed: when that clear fails, nobody is signed in any more. Before, the old session stayed, with an index that was already empty or half empty.
- Not solved: the clear comes after the NAS accepted the sign in, so a failure there has used up the one time code.

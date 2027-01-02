# tasks.md — dispatch state

Live dispatch only. `TODO.md` says what needs doing; this file says who owns what right now.
Status: queued, in-progress, awaiting-verification, verified, abandoned.

## CURRENT (2027-01-02, 17:20): release checks for Mac 1.1.0, no workers

The round of parallel workers is over. All findings of its reviews are fixed or have an item
in `TODO.md`, see `Fixed.md` for the hashes. At most two agents until 20:40 (usage limit).
New ones start on Sonnet; Opus only for reviews of deletes, accounts and security.

| Task | Goal | Owned paths | Status |
| --- | --- | --- | --- |
| Release 1.1.0 | all-clear, the owner tries it by hand, then tag and publish after the go | whole repo | awaiting the owner: all suites passed on `93fc419`, the Release build of `10dc8c9` is checked |

To go on after the owner says go: finish the release notes, tag `v1.1.0` (annotated, local),
the owner runs `make dmg` (the agent sandbox cannot run `hdiutil`), check the dmg, then
`git push --follow-tags` and the GitHub release. Draft notes, steps and the list to try by
hand are in `.superpowers/release-1.1.0/` on the Mac of the owner (not in git). A test
installer of `2c1e19d` was made on 2027-01-02.

Blocked on the user: MAC-4 (try by hand), MAC-22 (Windows build), DSM password change,
`photosclient` user.

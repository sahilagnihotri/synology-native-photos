# Recognise the same NAS behind two addresses

> **Status:** PENDING. Plan only, nothing is built. Closes AV-5. Section 6 must be measured on the real NAS before any code is written.

## 1. The problem

The local index belongs to an account. Today the account is the text `base_url|username` (`account_identity` in `core/photoscore/src/lib.rs`), stored by `Store::bind_account` in `schema_meta`. That is wrong in two ways.

1. **One NAS, two addresses.** The LAN address and the Tailscale name give two identities. Each switch clears the index, the thumbnails and the downloaded originals, and reads the whole library again.
2. **Two NASes, one address.** Two NASes that have the same LAN address on two networks, with the same user name, share one identity. The second one gets the rows of the first. The certificate pin helps only until the user approves the new certificate. This exists today and is the more serious of the two.

Both were found by reading. Neither was reproduced.

## 2. What goes wrong if the identity is wrong

| Mistake | Result | Severity |
|---|---|---|
| The same account is taken for a different one | The index is cleared and read again. Slow, nothing lost. | low |
| A different account is taken for the same one | Names, places and cached thumbnails of one account are shown to another. | high |
| The same, and the user acts on a photo | Item ids are numbers that each NAS gives out by itself. Delete, favourite and album changes send the id of the row. The NAS then changes **another photo** than the one on the screen. | highest |

So the rule is: **when in doubt, it is a different account.** An error, a refusal, a missing field or a small sample all mean "different". The price is one full read.

The user name always has to match. Two users of one NAS are two accounts, whatever the NAS says about itself.

## 3. What could identify one NAS

None of the calls below is used by the app today, except the list call and the certificate. A web search found no Synology documentation that says what an account without admin rights gets from them. The column "known" says what we have.

| Candidate | For | Against | Known |
|---|---|---|---|
| Serial number from `SYNO.DSM.Info` | Unique for each NAS, stays over updates | May be refused without admin rights. A serial is a private detail, so store only a hash. | not measured |
| `SYNO.Core.System` | Also has the serial | Other `SYNO.Core` calls need admin rights (`SYNO.Core.User.Home` does), so expect a refusal | not measured |
| `SYNO.FileStation.Info` | Meant for ordinary users | Is thought to give the host name, which is not unique and can be changed. Weak. | not measured |
| An id from `webman/pingpong.cgi` | Thought to answer without a sign in | Undocumented, and without a sign in anybody on the network can give any answer | not measured |
| Fingerprint of the certificate | No extra call | Changes at each renewal. LAN and Tailscale may show two certificates. Two NASes can share a wildcard or a copied certificate. | the app has it for a pinned host |
| User id from `SYNO.Foto.UserInfo` | Tells a renamed or recreated user apart | A small number, the same on many NASes. Only useful beside a NAS id. | not measured |
| **The library itself** | Needs no new right and proves exactly what matters: these rows are this account's rows | One or two more requests, and needs rows in the index | the list call works for an ordinary user |

## 4. Proposal: let the library prove it

Keep `base_url|username` as the stored text. When only the address differs, ask the NAS for some photos the index knows, and compare. If they are the same, the stored text is changed to the new address and nothing is cleared. If not, the index is cleared, as today.

### The check

- Take 20 ids from the index: the 10 highest ids and 10 others spread over the rest. Only the Personal space.
- Ask the NAS for these ids in one request, with the new session (fact M1). If it has no such call, read two pages of the list and compare the ids that the index knows.
- Compare `id`, `unit_id`, `file name` and `cache_key` of each.
- **Same account** only if at least 10 photos agree in all four and none contradicts. A contradiction is an id with another `unit_id` or another file name. A changed `cache_key` alone counts as neither.
- Photos that the NAS no longer has count as neither.
- Everything else is "different": fewer than 10 rows, an error, a timeout (5 seconds), another user name.

The highest ids matter for a copied NAS. After a move to new hardware both have the same old photos, and from then on each gives the same new ids to different photos.

### When it runs

| Sign in | Today | New |
|---|---|---|
| Same address, same user, same pinned certificate | index kept | the same, no extra request |
| Same address, same user, **other certificate** than last time | index kept | check (problem 2) |
| Other address, same user | index cleared | check (problem 1) |
| Other user | index cleared | the same, no check |
| No stored identity | cleared unless empty | the same |
| Signed out before (the index is empty) | nothing to keep | the same |

Two NASes at one address that both use a public certificate, without a pin, are still not told apart. Option: run the check at every full sign in. It costs one request. Recommended if M1 is fast.

### Where it goes in the code

- `core/synology-api`: the request for a list of ids, if M1 finds one.
- `core/persistence`: `identity_sample(space)` and `rebind_account(from, to)`, which changes the text only if it still is `from`.
- `core/photoscore`: the check sits in `login` and `restore_session`, after the NAS accepted the session and **before** `bind_index_to_account`. Nothing may wait between the bind and the new `Live`. The index can change while the check waits, so the bind has to see the same stored identity as the check did, or it clears.
- A rebind keeps the thumbnails, the originals and the queue of local deletes, because they belong to the same NAS.
- A sync of the old address may still hold the index. The sign in waits for it, as it does today. The old session's sync cannot write after the rebind, because `run_with_store` compares the identity text.
- No change of the exported functions, so no new bindings. The fingerprint of the last certificate goes into `schema_meta` as a second key.
- The apps need no change. Saved sessions and pins stay per host, which is right: each address is trusted by itself.

### If a NAS id turns out to be readable

Use it only as a **veto**: two different ids mean a different account, without a further look. Never use an equal id as the only proof. It says nothing about a library that was set up again on the same NAS.

## 5. Migration and tests

**Migration:** none. The stored text keeps its form, and an older app can read it. The first start after the update has no stored fingerprint: record it, do not treat it as changed.

**Tests** (mock NAS, temporary folders, each seen failing once):

1. Two addresses, same library: the index, the thumbnails and the crawl position stay, and the identity is the new address.
2. Two addresses, another library with the **same ids**: everything is cleared before the session becomes usable.
3. Same address, other certificate, another library: cleared.
4. Copied NAS: old photos agree, one of the highest ids contradicts: cleared.
5. Nine photos agree: cleared. Ten agree: kept.
6. Half of the sample was deleted on the NAS, ten agree: kept.
7. Each failure (error code, refused, HTML answer, timeout, cut off answer): cleared, and the sign in still works.
8. Other user name: cleared, and the check request is not sent.
9. The index changes hands while the check waits: cleared.
10. A sync of the old address is running: the sign in waits, and the old sync writes nothing afterwards.
11. After a sign out the index stays empty, whatever the check says.
12. After a rebind a delete sends the id of the photo on the screen. After a clear no old id can be sent.

Run an adversarial review before it ships, because a mistake here reaches delete.

## 6. Facts to measure on the real NAS

Read only calls. Use one admin account and **one account without admin rights**. Write no serial, host name or id into the repo, only "same", "different" or "refused".

| Id | Question | Why |
|---|---|---|
| M1 | Is there a `SYNO.Foto.Browse.Item` call that returns given ids with `additional=["thumbnail"]`? Which version, how fast for 20 ids, and what comes back for an id that does not exist? | The check |
| M2 | Are `id`, `unit_id`, file name and `cache_key` the same over the LAN address and the Tailscale name? | The whole proposal rests on it |
| M3 | Do they stay the same after a new index run and after a DSM or Photos update? | How often the check says "different" for no reason |
| M4 | What do `SYNO.DSM.Info`, `SYNO.Core.System`, `SYNO.FileStation.Info` and `SYNO.Foto.UserInfo` return to each of the two accounts? | The veto |
| M5 | Does `webman/pingpong.cgi` return an id, and is it the same over both addresses? | The veto |
| M6 | Is the certificate the same over both addresses? | How often the check runs |

Stop and plan again if M2 is not "the same". M4 and M5 may fail, the proposal works without them.

## 7. Decisions for Sahil

1. Run the check at every full sign in, or only when the address or the certificate changed? Assumed: every full sign in if M1 is fast.
2. Is problem 2 worth doing first? It is the same code. Assumed: both together.

## 8. Order of work

1. Measure section 6.
2. The sample and the rebind in `core/persistence`, with tests.
3. The request in `core/synology-api`, with an exact mock.
4. The check in `core/photoscore`, tests 1 to 12.
5. Adversarial review, then a try on the real NAS with both addresses.

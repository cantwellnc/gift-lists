# Gift lists: Quint spec

`giftlists.qnt` models the sharing rules of the gift list app. It has four configurations:

- `v1`: the first draft of the code.
- `v2`: the fixed two-write design used by the earlier claude.ai version (removed from the repo; it's still in git history).
- `v3`: the first Cloudflare version. Each operation is one atomic SQL statement, so there are no half-finished writes to crash between. All 8 properties pass in v3.
- `v4`: the current Cloudflare version (`src/worker.js`). It's v3 with no undo time limit: the claimer can undo at any time (`UNDO_W` is larger than `MAX_TIME`). All 8 properties pass. `noLateRemoval` holds trivially, and `wPermanentClaim` is never reached, which is expected.

Run the checks with Quint 0.35 (`npm i @informalsystems/quint`):

```
quint run giftlists.qnt --main=v4 --max-steps 30 --max-samples 20000 --invariant safety
quint run giftlists.qnt --main=v4 --max-steps 30 --max-samples 3000 \
  --witnesses wSingleClaimed wMultiTwice wUndone wPublishedWithItems wPermanentClaim wCrashed wAborted
```

## Properties

| Property | v1 | v2 | v3 | v4 (live) |
|---|---|---|---|---|
| `singleExclusive`: a single-claim item never has two live claims | ok | ok | ok | ok |
| `publishedIsFrozen`: published items are never removed or changed | **violated** (a second owner tab with a stale view removes an item after publish) | ok | ok | ok |
| `noSelfClaim`: nobody claims an item on their own list | ok | ok | ok | ok |
| `noLateRemoval`: claims can't be removed after the undo window (5 minutes in v1 to v3; v4 has no window, so it holds trivially) | ok | ok | ok | ok (trivial) |
| `onlyClaimerUndoes`: only the claimer can undo a claim | **violated** (a stale private record reuses the item id and matches someone else's claim) | ok | ok | ok |
| `youClaimedIsTrue`: "You claimed this" is always true | **violated** (same cause) | ok | ok | ok |
| `noOrphanClaims`: every claim is known to its claimer | **violated** (a crash between the shared write and the private write leaves a claim nobody will buy) | ok | ok | ok |
| `unclaimedIsClaimable`: an unclaimed item can always be claimed (liveness proxy) | ok | ok | ok | ok |

Every witness is reached in more than 0 traces, with a few expected exceptions. `wAborted` is 0 in v1, v3 and v4, which have no abort path. `wCrashed` is 0 in v3 and v4, which have no half-finished operations. `wPermanentClaim` is 0 in v4, because no claim ever becomes permanent.

## Design fixes (v1 to v2)

1. Every claim gets a fresh unique id, so a leftover private record can never match a later claim.
2. The private record is written first and the shared claim second. A crash then leaves at most an unused private record, which the page ignores.
3. Single-claim items use a lease on `locks/<itemId>`. Under the lease, the page re-checks for an existing claim before writing. If the item is already taken, the page deletes its private record.
4. Draft edits and removals re-read the list doc and refuse to write if the list is published.

## How each action maps to the real system

The model treats every action as one indivisible step. Whether that matches reality depends on the version.

- **v3 and v4 (live):** each action is one SQL statement, which D1 runs atomically. For example, a claim is a single `INSERT … SELECT … WHERE` that checks the list is published and the claimer isn't the owner. A unique partial index allows at most one claim on a single-claim item. The check and the write happen together inside the database, so no slow client can get between them. Of 20 concurrent claims on one item, exactly 1 succeeds (checked in `tests/api_test.py`).
- **v2 (old claude.ai version):** the artifact database had no transactions or conditional writes. A claim took three round trips from the browser: take a 10-second lease, read, write. The model treats those three steps as one, but that only holds if the browser finishes before the lease expires. If the tab stalls (sleep, lid closed, hung connection), the lease can expire and someone else can claim the item. The stalled write can then still land, giving two claims on a single item. The code gave up once half the lease had passed, but a write already sent can't be recalled. The proper fix is fencing tokens, which that database didn't support. The draft re-read in fix 4 had the same kind of gap: a read followed by a write, leaving a window of a few milliseconds between two tabs owned by the same person.

## What the model does not cover

- **Enforcement:** in v1 and v2, every protection is enforced by the page code, so a member using devtools could get around them. In v3 and v4, the server enforces every rule, and `tests/api_test.py` checks each one against a running server.
- **Not modelled:** anonymity. In the model, `by` is a ghost field. In the live version, a claim stores only `HMAC(member secret, claim id)`, so the database never records who claimed what.
- **Not modelled:** group membership. Groups only scope what each view shows.
- **Not model-checked:** liveness is checked as an invariant proxy (`unclaimedIsClaimable`), not as temporal properties under fairness.

When the claim, undo or publish logic in `src/worker.js` changes, update this spec first and re-run the checks.

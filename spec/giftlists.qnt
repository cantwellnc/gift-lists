// Gift list tracker: model of the shared-state rules (the earlier claude.ai version for v1/v2,
// src/worker.js for v3/v4).
//
// Actors: signed-in users. Each user owns at most one list; items are pre-allocated
// slots owned by a user. Coordination is via a shared document store (no messages):
// every action below is treated as one atomic step. In v3/v4 that is exact (one SQL
// statement each). In v1/v2 a claim was a lease-protected read-check-write over several
// round trips, which is atomic only if it finishes before the lease expires (see README).
//
// V1 = the code as first written. V2 = the proposed fix. V3, V4 = the Cloudflare versions.
// Properties are checked against all four.
//   V1: claim writes the SHARED claim first, then the PRIVATE record;
//       a single-claim item uses claimId = itemId;
//       draft edits/removals trust the owner's (possibly stale) view of "published".
//   V2: claim writes the PRIVATE record first, then the shared claim (under a lease, re-checked);
//       every claim gets a fresh unique id;
//       draft edits/removals re-read the list doc and refuse if it's published.
//   V3 (ATOMIC): each operation is one atomic SQL statement; undo allowed for 5 minutes.
//   V4 (live):   V3 with no undo time limit. The claimer can undo at any time.
module giftlists {
  const USERS: Set[str]
  const ITEMS: Set[int]
  const OWNER: int -> str
  const MULTI: Set[int]        // items where "more than one is fine"
  const UNDO_W: int            // undo window, in clock ticks (set above MAX_TIME for "no limit")
  const MAX_TIME: int
  const V1: bool
  const ATOMIC: bool           // v3: each operation is one atomic SQL statement on the server

  // `by` is a GHOST field: the stored claim doc does not contain the claimer.
  // It exists in the model only so properties can talk about who made a claim.
  type Claim = { id: int, item: int, by: str, t: int }
  type Priv = { id: int, item: int, t: int }                 // data/users/<me>/<claimId>
  type Pending = { kind: int, id: int, item: int, t: int }   // kind: 0 none, 1 claiming, 2 undoing

  type State = {
    published: str -> bool,     // list doc's published flag
    seen: str -> bool,          // the published flag as seen by the owner's OTHER open tab (may be stale)
    itemVer: int -> int,        // -1 = absent, else content version
    frozen: int -> int,         // ghost: version an item was frozen at by publishing (-1 = not frozen)
    claims: Set[Claim],         // shared claims collection
    priv: str -> Set[Priv],     // each user's private claim records
    pending: str -> Pending,    // a two-write operation in flight
    nextId: int,
    clock: int,
    ever: Set[Claim],           // ghost: every claim ever written
    removedLate: bool,          // ghost: a claim was removed after its undo window
    badUndo: bool,              // ghost: someone removed a claim they didn't make
    undos: int,
    crashes: int,
    aborts: int,
  }

  pure val NOPEND: Pending = { kind: 0, id: 0, item: 0, t: 0 }

  var s: State

  // ---------------- functional layer ----------------

  pure def claimsOn(st: State, i: int): Set[Claim] = st.claims.filter(c => c.item == i)
  pure def isMulti(i: int): bool = MULTI.contains(i)

  pure def canClaimItem(st: State, u: str, i: int): bool = and {
    OWNER.get(i) != u,
    st.published.get(OWNER.get(i)),
    st.itemVer.get(i) >= 0,
    st.pending.get(u).kind == 0,
  }
  // the lease-protected "is it still free?" check for single-claim items
  pure def stillFree(st: State, i: int): bool = isMulti(i) or st.claimsOn(i) == Set()

  // owner believes the list is a draft (V1 uses the cached view, V2 re-reads)
  pure def ownerSeesDraft(st: State, u: str): bool =
    if (V1) not(st.seen.get(u)) else not(st.published.get(u))

  pure def addClaim(st: State, c: Claim): State =
    { ...st, claims: st.claims.union(Set(c)), ever: st.ever.union(Set(c)) }
  pure def addPriv(st: State, u: str, p: Priv): State =
    { ...st, priv: st.priv.set(u, st.priv.get(u).union(Set(p))) }
  pure def dropPriv(st: State, u: str, id: int): State =
    { ...st, priv: st.priv.set(u, st.priv.get(u).filter(p => p.id != id)) }

  // ---------------- state machine ----------------

  action init = all {
    s' = {
      published: USERS.mapBy(_ => false),
      seen: USERS.mapBy(_ => false),
      itemVer: ITEMS.mapBy(_ => -1),
      frozen: ITEMS.mapBy(_ => -1),
      claims: Set(),
      priv: USERS.mapBy(_ => Set()),
      pending: USERS.mapBy(_ => NOPEND),
      nextId: 100,
      clock: 0,
      ever: Set(),
      removedLate: false,
      badUndo: false,
      undos: 0,
      crashes: 0,
      aborts: 0,
    }
  }

  // Owner adds an item (draft or published; after publishing it is frozen at once).
  action addItem(u: str, i: int): bool = all {
    OWNER.get(i) == u,
    s.itemVer.get(i) == -1,
    s' = { ...s,
      itemVer: s.itemVer.set(i, 0),
      frozen: if (s.published.get(u)) s.frozen.set(i, 0) else s.frozen },
  }

  // Draft-only edits.
  action editItem(u: str, i: int): bool = all {
    OWNER.get(i) == u,
    s.itemVer.get(i) >= 0,
    s.itemVer.get(i) < 2,
    ownerSeesDraft(s, u),
    s' = { ...s, itemVer: s.itemVer.set(i, s.itemVer.get(i) + 1) },
  }

  action removeItem(u: str, i: int): bool = all {
    OWNER.get(i) == u,
    s.itemVer.get(i) >= 0,
    ownerSeesDraft(s, u),
    s' = { ...s, itemVer: s.itemVer.set(i, -1) },
  }

  action publish(u: str): bool = all {
    not(s.published.get(u)),
    s' = { ...s,
      published: s.published.set(u, true),
      frozen: ITEMS.mapBy(i =>
        if (OWNER.get(i) == u and s.itemVer.get(i) >= 0) s.itemVer.get(i) else s.frozen.get(i)) },
  }

  // Another tab of the owner catches up with the store.
  action syncView(u: str): bool = all {
    s.seen.get(u) != s.published.get(u),
    s' = { ...s, seen: s.seen.set(u, s.published.get(u)) },
  }

  // First write of a claim.
  action claimStart(u: str, i: int): bool = all {
    canClaimItem(s, u, i),
    if (V1) {
      // lease + get + check + shared write, then (later) the private write
      val id = if (isMulti(i)) s.nextId else i
      all {
        stillFree(s, i),
        s' = { ...addClaim(s, { id: id, item: i, by: u, t: s.clock }),
               pending: s.pending.set(u, { kind: 1, id: id, item: i, t: s.clock }),
               nextId: s.nextId + 1 },
      }
    } else if (ATOMIC) {
      // v3: one INSERT ... WHERE; the unique index rejects a second single claim.
      // "priv" here is the server recognising the claim via HMAC(secret, claimId).
      val id = s.nextId
      all {
        stillFree(s, i),
        s' = { ...addClaim(addPriv(s, u, { id: id, item: i, t: s.clock }), { id: id, item: i, by: u, t: s.clock }),
               nextId: s.nextId + 1 },
      }
    } else {
      // private record first; the shared write happens in claimFinish
      val id = s.nextId
      s' = { ...addPriv(s, u, { id: id, item: i, t: s.clock }),
             pending: s.pending.set(u, { kind: 1, id: id, item: i, t: s.clock }),
             nextId: s.nextId + 1 }
    },
  }

  // Second write of a claim.
  action claimFinish(u: str): bool = {
    val p = s.pending.get(u)
    all {
      p.kind == 1,
      if (V1) {
        s' = { ...addPriv(s, u, { id: p.id, item: p.item, t: p.t }), pending: s.pending.set(u, NOPEND) }
      } else all {
        // lease + get + re-check + shared write
        stillFree(s, p.item),
        s' = { ...addClaim(s, { id: p.id, item: p.item, by: u, t: p.t }), pending: s.pending.set(u, NOPEND) },
      },
    }
  }

  // V2 only: someone else won the race between our two writes. Clean up our private record.
  action claimAbort(u: str): bool = {
    val p = s.pending.get(u)
    all {
      not(V1),
      p.kind == 1,
      not(stillFree(s, p.item)),
      s' = { ...dropPriv(s, u, p.id), pending: s.pending.set(u, NOPEND), aborts: s.aborts + 1 },
    }
  }

  // Undo: allowed if the viewer has a private record for a claim that still exists, within the window.
  // First write deletes the shared claim, second deletes the private record.
  action undoStart(u: str, id: int): bool = all {
    s.pending.get(u).kind == 0,
    s.priv.get(u).exists(p => p.id == id and s.clock - p.t < UNDO_W),
    s.claims.exists(c => c.id == id),
    val removed = s.claims.filter(c => c.id == id)
    val base = if (ATOMIC) dropPriv(s, u, id) else s
    s' = { ...base,
      claims: s.claims.exclude(removed),
      pending: if (ATOMIC) s.pending else s.pending.set(u, { kind: 2, id: id, item: 0, t: s.clock }),
      badUndo: s.badUndo or removed.exists(c => c.by != u),
      removedLate: s.removedLate or removed.exists(c => s.clock - c.t >= UNDO_W),
      undos: s.undos + 1 },
  }

  action undoFinish(u: str): bool = all {
    s.pending.get(u).kind == 2,
    s' = { ...dropPriv(s, u, s.pending.get(u).id), pending: s.pending.set(u, NOPEND) },
  }

  // Tab closed / network died between the two writes.
  action crash(u: str): bool = all {
    s.pending.get(u).kind != 0,
    s' = { ...s, pending: s.pending.set(u, NOPEND), crashes: s.crashes + 1 },
  }

  action tick: bool = all {
    s.clock < MAX_TIME,
    s' = { ...s, clock: s.clock + 1 },
  }

  action step = {
    nondet u = USERS.oneOf()
    nondet i = ITEMS.oneOf()
    nondet id = ITEMS.union(100.to(112)).oneOf()
    any {
      addItem(u, i), editItem(u, i), removeItem(u, i), publish(u), syncView(u),
      claimStart(u, i), claimFinish(u), claimAbort(u),
      undoStart(u, id), undoFinish(u), crash(u), tick,
    }
  }

  // ---------------- properties ----------------

  // S1: a single-claim item never has two live claims.
  val singleExclusive: bool =
    ITEMS.forall(i => isMulti(i) or s.claimsOn(i).size() <= 1)

  // S2: nothing that was published is ever removed or changed.
  val publishedIsFrozen: bool =
    ITEMS.forall(i => s.frozen.get(i) >= 0 implies s.itemVer.get(i) == s.frozen.get(i))

  // S3: nobody claims an item on their own list.
  val noSelfClaim: bool = s.claims.forall(c => OWNER.get(c.item) != c.by)

  // S4: claims are monotone once their undo window has passed (trivial in v4: no window).
  val noLateRemoval: bool = not(s.removedLate)

  // S5: only the claimer can undo a claim.
  val onlyClaimerUndoes: bool = not(s.badUndo)

  // S6: when the UI says "You claimed this", it's true.
  val youClaimedIsTrue: bool = USERS.forall(u => s.priv.get(u).forall(p =>
    s.claims.forall(c => c.id == p.id implies c.by == u)))

  // S7: every finished claim is known to its claimer (shows in "Gifts you've claimed" and can be undone).
  // Without this a claim can exist that nobody will ever buy: the claimer's UI shows it as someone else's.
  val noOrphanClaims: bool = s.claims.forall(c =>
    s.priv.get(c.by).exists(p => p.id == c.id) or
    (s.pending.get(c.by).kind == 1 and s.pending.get(c.by).id == c.id))

  // Liveness proxy: an unclaimed single item on a published list stays claimable by every
  // non-owner who is idle, i.e. nothing permanently blocks a claim.
  val unclaimedIsClaimable: bool = ITEMS.forall(i =>
    (s.published.get(OWNER.get(i)) and s.itemVer.get(i) >= 0 and s.claimsOn(i) == Set()) implies
      USERS.forall(u => (u != OWNER.get(i) and s.pending.get(u).kind == 0) implies canClaimItem(s, u, i)))

  val safety: bool = and {
    singleExclusive, publishedIsFrozen, noSelfClaim, noLateRemoval,
    onlyClaimerUndoes, youClaimedIsTrue, noOrphanClaims, unclaimedIsClaimable,
  }

  // ---------------- witnesses (should be reachable) ----------------
  val wSingleClaimed: bool = s.claims.exists(c => not(isMulti(c.item)))
  val wMultiTwice: bool = ITEMS.exists(i => isMulti(i) and s.claimsOn(i).size() >= 2)
  val wUndone: bool = s.undos > 0
  val wPublishedWithItems: bool = USERS.exists(u => s.published.get(u) and ITEMS.exists(i => OWNER.get(i) == u and s.frozen.get(i) >= 0))
  val wPermanentClaim: bool = s.claims.exists(c => s.clock - c.t >= UNDO_W)
  val wCrashed: bool = s.crashes > 0
  val wAborted: bool = s.aborts > 0
}

// Three users. Alice owns items 1 (single) and 2 (multi). Bob owns item 3 (single).
module v1 {
  import giftlists(USERS = Set("alice", "bob", "carol"), ITEMS = Set(1, 2, 3),
                   OWNER = Map(1 -> "alice", 2 -> "alice", 3 -> "bob"), MULTI = Set(2),
                   UNDO_W = 3, MAX_TIME = 8, V1 = true, ATOMIC = false).*
}
module v2 {
  import giftlists(USERS = Set("alice", "bob", "carol"), ITEMS = Set(1, 2, 3),
                   OWNER = Map(1 -> "alice", 2 -> "alice", 3 -> "bob"), MULTI = Set(2),
                   UNDO_W = 3, MAX_TIME = 8, V1 = false, ATOMIC = false).*
}
// v3: the first Cloudflare Worker + D1 version (5-minute undo)
module v3 {
  import giftlists(USERS = Set("alice", "bob", "carol"), ITEMS = Set(1, 2, 3),
                   OWNER = Map(1 -> "alice", 2 -> "alice", 3 -> "bob"), MULTI = Set(2),
                   UNDO_W = 3, MAX_TIME = 8, V1 = false, ATOMIC = true).*
}
// v4: the live version (src/worker.js): v3 with undo allowed at any time (UNDO_W beyond MAX_TIME, so the window never closes)
module v4 {
  import giftlists(USERS = Set("alice", "bob", "carol"), ITEMS = Set(1, 2, 3),
                   OWNER = Map(1 -> "alice", 2 -> "alice", 3 -> "bob"), MULTI = Set(2),
                   UNDO_W = 100, MAX_TIME = 8, V1 = false, ATOMIC = true).*
}

#!/usr/bin/env python3
"""End-to-end checks of the API rules against a running server.

Usage:  python3 tests/api_test.py [base_url]     (default http://127.0.0.1:8787)
Each check mirrors a property in spec/giftlists.qnt.
"""
import json, sys, urllib.request, urllib.error
from concurrent.futures import ThreadPoolExecutor

BASE = sys.argv[1] if len(sys.argv) > 1 else "http://127.0.0.1:8787"
fails = 0


def call(method, path, secret=None, body=None):
    req = urllib.request.Request(BASE + path, method=method,
                                 data=json.dumps(body).encode() if body is not None else None,
                                 headers={"content-type": "application/json", **({"x-member": secret} if secret else {})})
    try:
        with urllib.request.urlopen(req) as r:
            return r.status, json.loads(r.read() or b"{}")
    except urllib.error.HTTPError as e:
        return e.code, json.loads(e.read() or b"{}")


def check(name, cond, detail=""):
    global fails
    print(("PASS " if cond else "FAIL ") + name + ("" if cond else f"   -> {detail}"))
    fails += 0 if cond else 1


st, g = call("POST", "/api/groups", body={"name": "Test Xmas"})
check("create group", st == 200 and "key" in g, g)
G = f"/api/g/{g['key']}"
A = call("POST", G + "/join", body={"name": "Alice"})[1]["secret"]
B = call("POST", G + "/join", body={"name": "Bob"})[1]["secret"]
C = call("POST", G + "/join", body={"name": "Carol"})[1]["secret"]
st, _ = call("POST", G + "/join", body={"name": "alice"})
check("duplicate name rejected (case-insensitive)", st == 409, st)
st, _ = call("GET", G + "/state", "not-a-real-secret")
check("unknown secret rejected", st == 401, st)

LA = call("POST", G + "/lists", A)[1]["id"]
check("start list is idempotent", call("POST", G + "/lists", A)[1]["id"] == LA)
I1 = call("POST", G + "/items", A, {"listId": LA, "text": "Slippers", "url": "example.com/x"})[1]["id"]
I2 = call("POST", G + "/items", A, {"listId": LA, "text": "Chocolate", "multi": True})[1]["id"]
st, _ = call("POST", G + "/items", B, {"listId": LA, "text": "sneaky"})
check("can't add to someone else's list", st == 409, st)
s = call("GET", G + "/state", B)[1]
check("drafts are invisible to others", s["lists"] == [] and s["items"] == [], s)
st, _ = call("POST", f"{G}/items/{I1}/claims", B)
check("can't claim on a draft", st == 404, st)
st, _ = call("PATCH", f"{G}/items/{I1}", B, {"text": "hacked"})
check("can't edit someone else's draft", st == 409, st)
st, _ = call("PATCH", f"{G}/items/{I1}", A, {"text": "Fuzzy slippers", "url": "example.com/x"})
check("owner edits draft", st == 200, st)

st, _ = call("POST", f"{G}/lists/{LA}/publish", A)
check("publish", st == 200, st)
st, _ = call("POST", f"{G}/lists/{LA}/publish", A)
check("publish is one-way (second publish refused)", st == 409, st)
st, _ = call("PATCH", f"{G}/items/{I1}", A, {"text": "changed"})
check("publishedIsFrozen: no edits after publish", st == 409, st)
st, _ = call("DELETE", f"{G}/items/{I1}", A)
check("publishedIsFrozen: no deletes after publish", st == 409, st)
st, _ = call("POST", f"{G}/items/{I1}/notes", A, {"text": "size 9"})
check("notes can be appended after publish", st == 200, st)
st, _ = call("POST", G + "/items", A, {"listId": LA, "text": "Book"})
check("items can be added after publish", st == 200, st)

st, _ = call("POST", f"{G}/items/{I1}/claims", A)
check("noSelfClaim", st == 404, st)
st, r = call("POST", f"{G}/items/{I1}/claims", B)
check("Bob claims single item", st == 200, r)
CB = r.get("claimId")
st, _ = call("POST", f"{G}/items/{I1}/claims", C)
check("singleExclusive: Carol can't claim it too", st == 409, st)
st, _ = call("POST", f"{G}/items/{I1}/claims", B)
check("singleExclusive: Bob can't double-claim it", st == 409, st)
check("multi: Carol claims", call("POST", f"{G}/items/{I2}/claims", C)[0] == 200)
check("multi: Bob claims too", call("POST", f"{G}/items/{I2}/claims", B)[0] == 200)
st, _ = call("DELETE", f"{G}/claims/{CB}", C)
check("onlyClaimerUndoes: Carol can't undo Bob's claim", st == 409, st)

sa = call("GET", G + "/state", A)[1]
check("owner sees no claim info on own list", sa["counts"] == {} and sa["mine"] == [], sa["counts"])
check("note stored", sa["items"] and any(i["notes"] for i in sa["items"]))
check("link normalised to https", any(i["url"] == "https://example.com/x" for i in sa["items"]), [i["url"] for i in sa["items"]])
sb = call("GET", G + "/state", B)[1]
check("counts visible to others", sb["counts"].get(I1) == 1 and sb["counts"].get(I2) == 2, sb["counts"])
check("youClaimedIsTrue: Bob's 'mine' is exactly his claims", sorted(m["itemId"] for m in sb["mine"]) == sorted([I1, I2]), sb["mine"])
check("no claimer identity in state", all(set(m) == {"claimId", "itemId", "createdAt"} for m in sb["mine"]))
sc = call("GET", G + "/state", C)[1]
check("Carol's 'mine' is only her multi claim", [m["itemId"] for m in sc["mine"]] == [I2], sc["mine"])

st, _ = call("DELETE", f"{G}/claims/{CB}", B)
check("Bob undoes his claim", st == 200, st)
st, _ = call("POST", f"{G}/items/{I1}/claims", C)
check("after undo, item is claimable again", st == 200, st)

# singleExclusive under contention: 20 members race to claim one single-claim item.
I3 = call("POST", G + "/items", A, {"listId": LA, "text": "Scarf"})[1]["id"]
racers = [call("POST", G + "/join", body={"name": f"Racer {n}"})[1]["secret"] for n in range(20)]
with ThreadPoolExecutor(max_workers=20) as pool:
    codes = list(pool.map(lambda sec: call("POST", f"{G}/items/{I3}/claims", sec)[0], racers))
check("singleExclusive: of 20 concurrent claims, exactly 1 succeeds",
      codes.count(200) == 1 and codes.count(409) == 19, sorted(codes))
check("singleExclusive: one claim recorded after the race",
      call("GET", G + "/state", B)[1]["counts"].get(I3) == 1)

print(f"\n{'ALL PASSED' if not fails else f'{fails} FAILED'}")
sys.exit(1 if fails else 0)

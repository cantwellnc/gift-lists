-- Gift lists: D1 schema. Every rule that matters is enforced here or by a single
-- atomic SQL statement in src/worker.js (see spec/giftlists.qnt, instance v4).

-- id is the secret group key that appears in the group link.
CREATE TABLE IF NOT EXISTS groups (
  id         TEXT PRIMARY KEY,
  name       TEXT NOT NULL,
  created_at INTEGER NOT NULL
);

-- A member's secret never touches the DB; only its SHA-256.
CREATE TABLE IF NOT EXISTS members (
  id          TEXT PRIMARY KEY,
  group_id    TEXT NOT NULL REFERENCES groups(id),
  name        TEXT NOT NULL,
  secret_hash TEXT NOT NULL UNIQUE,
  created_at  INTEGER NOT NULL
);
CREATE UNIQUE INDEX IF NOT EXISTS members_unique_name ON members(group_id, name COLLATE NOCASE);

CREATE TABLE IF NOT EXISTS lists (
  id           TEXT PRIMARY KEY,
  group_id     TEXT NOT NULL REFERENCES groups(id),
  owner_id     TEXT NOT NULL REFERENCES members(id),
  published    INTEGER NOT NULL DEFAULT 0,
  created_at   INTEGER NOT NULL,
  published_at INTEGER
);
CREATE UNIQUE INDEX IF NOT EXISTS one_list_per_member ON lists(group_id, owner_id);

CREATE TABLE IF NOT EXISTS items (
  id         TEXT PRIMARY KEY,
  list_id    TEXT NOT NULL REFERENCES lists(id),
  text       TEXT NOT NULL,
  url        TEXT NOT NULL DEFAULT '',
  multi      INTEGER NOT NULL DEFAULT 0,
  notes      TEXT NOT NULL DEFAULT '[]',
  created_at INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS items_by_list ON items(list_id);

-- Claims never store who made them. claimer_tag = HMAC-SHA256(member secret, claim id):
-- the server can recognise "yours" while you're making a request, but the database alone
-- can't link a claim to a person.
CREATE TABLE IF NOT EXISTS claims (
  id          TEXT PRIMARY KEY,
  item_id     TEXT NOT NULL REFERENCES items(id),
  single      INTEGER NOT NULL,
  claimer_tag TEXT NOT NULL,
  created_at  INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS claims_by_item ON claims(item_id);
-- A single-claim item can have at most one claim, enforced by the database.
CREATE UNIQUE INDEX IF NOT EXISTS one_claim_per_single_item ON claims(item_id) WHERE single = 1;

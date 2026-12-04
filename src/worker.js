// Gift lists API (Cloudflare Worker + D1).
//
// Identity: a group is a secret link (/g/<key>). Joining gives you a random member secret,
// kept in your browser and sent as the X-Member header. The DB stores only its hash.
//
// Every write below is ONE atomic SQL statement whose WHERE clause carries the rule,
// so there's no read-then-write race (spec/giftlists.qnt, instance v3):
//   - items change or disappear only while their list is an unpublished draft
//   - a single-claim item has at most one claim (unique partial index)
//   - only the claimer can undo a claim (any time)
//   - nobody claims on their own list; owners never receive claim info for their own list

const LIMITS = { groupName: 80, memberName: 40, text: 200, url: 1000, note: 200, notes: 20, items: 200, members: 100 };
const B62 = '0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz';
const enc = new TextEncoder();

function rid(n) {
  // rejection sampling so every character is uniform
  let out = '';
  while (out.length < n) {
    for (const b of crypto.getRandomValues(new Uint8Array(n * 2))) {
      if (b < 248 && out.length < n) out += B62[b % 62];
    }
  }
  return out;
}
const hex = buf => [...new Uint8Array(buf)].map(b => b.toString(16).padStart(2, '0')).join('');
const sha256 = async s => hex(await crypto.subtle.digest('SHA-256', enc.encode(s)));
async function tagger(secret) {
  const key = await crypto.subtle.importKey('raw', enc.encode(secret), { name: 'HMAC', hash: 'SHA-256' }, false, ['sign']);
  return async claimId => hex(await crypto.subtle.sign('HMAC', key, enc.encode('claim:' + claimId)));
}

class HttpError extends Error { constructor(status, msg) { super(msg); this.status = status; } }
const json = (data, status = 200) => new Response(JSON.stringify(data), {
  status, headers: { 'content-type': 'application/json', 'cache-control': 'no-store', 'referrer-policy': 'no-referrer' },
});

function str(v, max, { required = true, field = 'text' } = {}) {
  const s = typeof v === 'string' ? v.trim().replace(/\s+/g, ' ') : '';
  if (required && !s) throw new HttpError(400, `Missing ${field}.`);
  if (s.length > max) throw new HttpError(400, `That ${field} is too long (max ${max}).`);
  return s;
}
function normUrl(v) {
  let u = str(v, LIMITS.url, { required: false, field: 'link' });
  if (!u) return '';
  if (!/^https?:\/\//i.test(u)) u = 'https://' + u;
  u = u.replace(/^http:/i, 'https:');
  try { const p = new URL(u); return p.protocol === 'https:' ? p.href : ''; } catch { return ''; }
}
async function body(req) {
  const t = await req.text();
  if (t.length > 10000) throw new HttpError(413, 'Too much data.');
  try { return t ? JSON.parse(t) : {}; } catch { throw new HttpError(400, 'Bad JSON.'); }
}
const isUnique = e => /UNIQUE constraint failed/i.test(String(e?.message || e));

export default {
  async fetch(req, env) {
    const url = new URL(req.url);
    if (!url.pathname.startsWith('/api/')) return env.ASSETS.fetch(req);
    try {
      return await route(req, env, url);
    } catch (e) {
      if (e instanceof HttpError) return json({ error: e.message }, e.status);
      console.error(e);
      return json({ error: 'Something went wrong on our end.' }, 500);
    }
  },
};

async function route(req, env, url) {
  const db = env.DB;
  const m = req.method;
  const parts = url.pathname.split('/').filter(Boolean).slice(1); // drop "api"
  const now = Date.now();

  if (parts[0] === 'config' && m === 'GET') return json({ needsCode: !!env.CREATE_CODE });

  if (parts[0] === 'groups' && parts.length === 1 && m === 'POST') {
    const b = await body(req);
    if (env.CREATE_CODE && b.code !== env.CREATE_CODE) throw new HttpError(403, 'That code isn’t right.');
    const name = str(b.name, LIMITS.groupName, { field: 'group name' });
    const key = rid(22);
    await db.prepare('INSERT INTO groups (id, name, created_at) VALUES (?, ?, ?)').bind(key, name, now).run();
    return json({ key });
  }

  if (parts[0] !== 'g' || !/^[A-Za-z0-9]{22}$/.test(parts[1] || '')) throw new HttpError(404, 'Not found.');
  const gid = parts[1];
  const group = await db.prepare('SELECT id, name FROM groups WHERE id = ?').bind(gid).first();
  if (!group) throw new HttpError(404, 'That group doesn’t exist. Check the link?');
  const [, , res, id, sub] = parts;

  // ---- no auth needed ----
  if (res === 'info' && m === 'GET') {
    const { results } = await db.prepare('SELECT name FROM members WHERE group_id = ? ORDER BY created_at').bind(gid).all();
    return json({ name: group.name, members: results.map(r => r.name) });
  }
  if (res === 'join' && m === 'POST') {
    const name = str((await body(req)).name, LIMITS.memberName, { field: 'name' });
    const secret = rid(32);
    const memberId = rid(12);
    try {
      const r = await db.prepare(`INSERT INTO members (id, group_id, name, secret_hash, created_at)
        SELECT ?, ?, ?, ?, ? WHERE (SELECT COUNT(*) FROM members WHERE group_id = ?) < ?`)
        .bind(memberId, gid, name, await sha256(secret), now, gid, LIMITS.members).run();
      if (!r.meta.changes) throw new HttpError(409, 'This group is full.');
    } catch (e) {
      if (isUnique(e)) throw new HttpError(409, 'Someone here already goes by that name. Try another?');
      throw e;
    }
    return json({ secret });
  }

  // ---- member auth ----
  const secret = req.headers.get('x-member') || '';
  const me = secret && await db.prepare('SELECT id, name FROM members WHERE group_id = ? AND secret_hash = ?')
    .bind(gid, await sha256(secret)).first();
  if (!me) throw new HttpError(401, 'We don’t recognise you in this group.');
  const tag = await tagger(secret);

  // A predicate (as SQL) for "list ?L belongs to me in this group".
  const MY_LIST = 'SELECT id FROM lists WHERE owner_id = ? AND group_id = ?';

  if (res === 'state' && m === 'GET') {
    const [members, lists, items, claims] = await db.batch([
      db.prepare('SELECT id, name FROM members WHERE group_id = ? ORDER BY created_at').bind(gid),
      db.prepare('SELECT id, owner_id, published, created_at FROM lists WHERE group_id = ?1 AND (published = 1 OR owner_id = ?2)').bind(gid, me.id),
      db.prepare(`SELECT i.id, i.list_id, i.text, i.url, i.multi, i.notes, i.created_at FROM items i
        JOIN lists l ON l.id = i.list_id WHERE l.group_id = ?1 AND (l.published = 1 OR l.owner_id = ?2)`).bind(gid, me.id),
      // claims on OTHER people's published lists only: owners never get claim info about their own list
      db.prepare(`SELECT c.id, c.item_id, c.claimer_tag, c.created_at FROM claims c
        JOIN items i ON i.id = c.item_id JOIN lists l ON l.id = i.list_id
        WHERE l.group_id = ?1 AND l.published = 1 AND l.owner_id != ?2`).bind(gid, me.id),
    ]);
    const counts = {};
    const mine = [];
    for (const c of claims.results) {
      counts[c.item_id] = (counts[c.item_id] || 0) + 1;
      if (c.claimer_tag === await tag(c.id)) mine.push({ claimId: c.id, itemId: c.item_id, createdAt: c.created_at });
    }
    return json({
      now,
      group: { name: group.name },
      me: { id: me.id, name: me.name },
      members: members.results,
      lists: lists.results.map(l => ({ id: l.id, ownerId: l.owner_id, published: !!l.published, createdAt: l.created_at })),
      items: items.results.map(i => ({ id: i.id, listId: i.list_id, text: i.text, url: i.url, multi: !!i.multi,
        notes: JSON.parse(i.notes || '[]'), createdAt: i.created_at })),
      counts, mine,
    });
  }

  if (res === 'lists' && !id && m === 'POST') {
    await db.prepare('INSERT OR IGNORE INTO lists (id, group_id, owner_id, published, created_at) VALUES (?, ?, ?, 0, ?)')
      .bind(rid(12), gid, me.id, now).run();
    const l = await db.prepare('SELECT id FROM lists WHERE group_id = ? AND owner_id = ?').bind(gid, me.id).first();
    return json({ id: l.id });
  }

  if (res === 'lists' && id && sub === 'publish' && m === 'POST') {
    const r = await db.prepare(`UPDATE lists SET published = 1, published_at = ?
      WHERE id = ? AND owner_id = ? AND group_id = ? AND published = 0
        AND EXISTS (SELECT 1 FROM items WHERE list_id = lists.id)`).bind(now, id, me.id, gid).run();
    if (!r.meta.changes) throw new HttpError(409, 'Couldn’t send that list out. Is it already out, or empty?');
    return json({ ok: true });
  }

  if (res === 'items' && !id && m === 'POST') {
    const b = await body(req);
    const text = str(b.text, LIMITS.text, { field: 'item' });
    const itemId = rid(12);
    const r = await db.prepare(`INSERT INTO items (id, list_id, text, url, multi, notes, created_at)
      SELECT ?1, ?2, ?3, ?4, ?5, '[]', ?6
      WHERE ?2 IN (SELECT id FROM lists WHERE owner_id = ?7 AND group_id = ?8)
        AND (SELECT COUNT(*) FROM items WHERE list_id = ?2) < ?9`)
      .bind(itemId, String(b.listId || ''), text, normUrl(b.url), b.multi ? 1 : 0, now, me.id, gid, LIMITS.items).run();
    if (!r.meta.changes) throw new HttpError(409, 'Couldn’t add that. Is the list full?');
    return json({ id: itemId });
  }

  if (res === 'items' && id && !sub && m === 'PATCH') {
    const b = await body(req);
    const r = await db.prepare(`UPDATE items SET text = ?, url = ?, multi = ?
      WHERE id = ? AND list_id IN (SELECT id FROM lists WHERE owner_id = ? AND group_id = ? AND published = 0)`)
      .bind(str(b.text, LIMITS.text, { field: 'item' }), normUrl(b.url), b.multi ? 1 : 0, id, me.id, gid).run();
    if (!r.meta.changes) throw new HttpError(409, 'This list is already out, so that can’t change.');
    return json({ ok: true });
  }

  if (res === 'items' && id && !sub && m === 'DELETE') {
    const r = await db.prepare(`DELETE FROM items
      WHERE id = ? AND list_id IN (SELECT id FROM lists WHERE owner_id = ? AND group_id = ? AND published = 0)`)
      .bind(id, me.id, gid).run();
    if (!r.meta.changes) throw new HttpError(409, 'This list is already out, so that can’t change.');
    return json({ ok: true });
  }

  if (res === 'items' && id && sub === 'notes' && m === 'POST') {
    const text = str((await body(req)).text, LIMITS.note, { field: 'note' });
    const r = await db.prepare(`UPDATE items SET notes = json_insert(notes, '$[#]', json_object('text', ?, 'at', ?))
      WHERE id = ? AND json_array_length(notes) < ? AND list_id IN (${MY_LIST})`)
      .bind(text, now, id, LIMITS.notes, me.id, gid).run();
    if (!r.meta.changes) throw new HttpError(409, 'Couldn’t add that note.');
    return json({ ok: true });
  }

  if (res === 'items' && id && sub === 'claims' && m === 'POST') {
    const claimId = rid(16);
    try {
      const r = await db.prepare(`INSERT INTO claims (id, item_id, single, claimer_tag, created_at)
        SELECT ?, i.id, 1 - i.multi, ?, ? FROM items i JOIN lists l ON l.id = i.list_id
        WHERE i.id = ? AND l.group_id = ? AND l.published = 1 AND l.owner_id != ?`)
        .bind(claimId, await tag(claimId), now, id, gid, me.id).run();
      if (!r.meta.changes) throw new HttpError(404, 'Can’t claim that one.');
    } catch (e) {
      if (isUnique(e)) throw new HttpError(409, 'Too slow, someone just got it.');
      throw e;
    }
    return json({ claimId });
  }

  if (res === 'claims' && id && !sub && m === 'DELETE') {
    const r = await db.prepare(`DELETE FROM claims WHERE id = ? AND claimer_tag = ?
      AND item_id IN (SELECT i.id FROM items i JOIN lists l ON l.id = i.list_id WHERE l.group_id = ?)`)
      .bind(id, await tag(id), gid).run();
    if (!r.meta.changes) throw new HttpError(409, 'That claim isn’t yours, or it’s already gone.');
    return json({ ok: true });
  }

  throw new HttpError(404, 'Not found.');
}

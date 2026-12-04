# Gift lists

A shared Christmas gift list app. Start a group, send the link round, and everyone writes a list. Others call dibs anonymously, and can undo their own claims at any time.

It runs on Cloudflare's free tier: one Worker serves the page and the API, and a D1 (SQLite) database stores the data.

```
public/index.html   the page (notepad and snow)
src/worker.js       the API; every rule is one atomic SQL statement
schema.sql          database tables
spec/               Quint model of the rules (see spec/README.md)
tests/api_test.py   end-to-end checks of every rule
legacy/             the earlier claude.ai artifact version
```

## Deploy (about 10 minutes)

You need **Node 22 or newer**, because wrangler (Cloudflare's CLI) requires it. Check with `node --version`. To upgrade, run `brew install node@22`, or use nvm or volta.

1. **Create a free Cloudflare account** at https://dash.cloudflare.com/sign-up.
2. **Install and log in:**
   ```
   cd ~/projects/gift-lists
   npm install
   npx wrangler login
   ```
3. **Create the database:**
   ```
   npx wrangler d1 create gift-lists
   ```
   Copy the `database_id` it prints into `wrangler.toml`, replacing the zeros.
4. **Create the tables:**
   ```
   npm run db:init
   ```
5. **Optional but recommended: set a group-creation code.** Without it, anyone who finds your site can create groups.
   ```
   npx wrangler secret put CREATE_CODE
   ```
6. **Ship it:**
   ```
   npm run deploy
   ```
   It prints your URL, something like `https://gift-lists.<you>.workers.dev`. Open it, make a group, and send the group link to the family.

**Custom domain:** if you own a domain on Cloudflare, go to the dashboard, then Workers & Pages, then gift-lists, then Settings, then Domains & Routes, and add it.

**Updating later:** edit the files, then run `npm run deploy` again. Your data stays put.

## How people are identified

- **Groups:** the group link (`/g/<random key>`) is the invitation. Anyone with it can join.
- **Joining:** you pick a name once, and your browser keeps a random secret. The database only stores a hash of that secret.
- **Other devices:** go to "Use this on another device" on the group page. It shows your **personal link**, which logs you in anywhere you open it. Keep it private.
- **Lost secret:** if you clear your browser data without saving your personal link, you'll need to rejoin under a new name. Your old claims will still count, but they won't show as yours.
- **Anonymous claims:** claims store `HMAC(your secret, claim id)`, never who you are. Someone reading the database can't tell who claimed what. The server can only tell which claims are yours while you're making a request.

## Run locally

```
npm run db:init:local
npm run dev                      # http://127.0.0.1:8787
python3 tests/api_test.py        # in another terminal
```

## Free tier limits

The free tier allows 100k Worker requests a day and 5 GB of D1 storage. Each open tab polls every 15 seconds, which is about 240 requests an hour. A family of 20 with the page open all day would use roughly 100k, so in practice there's plenty of room.

# Hatl3ab Backend

Supabase backend for **Hatl3ab (هتلعب)**, a two-team party trivia game (Flutter app in a separate repo).
Database schema, security rules (RLS), server functions (RPCs) and edge functions live here.

See [docs/DATABASE.md](docs/DATABASE.md) for the tables, functions and rules, and
[docs/GOOGLE_SHEETS.md](docs/GOOGLE_SHEETS.md) for managing content from Google Sheets, and
[docs/CLOUD_SETUP.md](docs/CLOUD_SETUP.md) for creating the Supabase Cloud project, and
[docs/STORE_SETUP.md](docs/STORE_SETUP.md) for setting up in-app purchases on Google Play and the App Store.

## Requirements

- Node.js 20+
- Docker Desktop (running) — needed to run Supabase locally

The Supabase CLI is installed per project through npm (pinned in `package.json`).

## First run

```powershell
npm install
npm run db:start      # starts local Supabase in Docker (first time downloads images)
```

`db:start` prints the local URLs and keys:

| What | URL |
|---|---|
| Studio (dashboard) | http://127.0.0.1:54323 |
| API (for the app) | http://127.0.0.1:54321 |
| Emails (password reset links) | http://127.0.0.1:54324 |

## Everyday commands

| Command | What it does |
|---|---|
| `npm run db:reset` | Rebuilds the local database from the migrations + `supabase/seed.sql` |
| `npm run db:test` | Runs the database tests in `supabase/tests/` |
| `npm run rt:test` | Plays an online room end to end over Realtime on the local stack (4 players + an outsider) |
| `npm run fn:test` | Runs the purchase functions (`verify-purchase`, `store-notifications`) end to end on the local stack, against fake Google/Apple servers |
| `npm run db:lint` | Checks the SQL functions for problems |
| `npm run seed:build` | Regenerates `supabase/seed.sql` from the app's `content.json` |
| `npm run demo:publish -- local\|cloud` | Publishes the demo content (6 categories, 78 questions, generated images/audio/video) through `content-publish`, like the sheet. **Test data, never production** (needs ffmpeg) |
| `npm run functions:serve` | Runs the edge functions locally |
| `npm run db:stop` | Stops local Supabase |

## Changing the schema

1. `npx supabase migration new <short_name>` creates a new file in `supabase/migrations/`.
2. Write the SQL there (never edit a migration that was already pushed to a real project).
3. `npm run db:reset` then `npm run db:test`.

## Making the first admin

After signing up in the app (or from Studio → Authentication), run in Studio → SQL editor:

```sql
update public.profiles set role = 'admin'
where id = (select id from auth.users where email = 'admin@example.com');
```

## Secrets

No keys or secrets in this repo. Real project keys stay in the Supabase dashboard and
function secrets (`npx supabase secrets set ...`). The Supabase project belongs to the client.

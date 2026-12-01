# CPUT Shuttle (v0)

Unofficial student web app for CPUT campus shuttles. It installs on a phone like an
app (PWA). It shows a placeholder timetable, crowdsourced "last reported" status
and ETAs that are only shown when a report is fresh. Not affiliated with HG Services
or CPUT Transport.

## Quick start (Windows, no Docker)

You need **Node.js 20+** (nodejs.org, LTS installer). Check with `node -v`.

### 1. Create the database (5 minutes, free)

1. Go to supabase.com, sign in, **New project**. Region: closest to South Africa.
2. Left menu, **SQL Editor**, then **New query**.
3. Open `supabase/setup_all.sql` in VS Code, copy all of it, paste, press **Run**.
   It creates every table, the security rules, the 30-second refresh job and the
   placeholder seed data. Run it once on a fresh project.
4. Left menu, **Authentication**, then **Sign In / Providers**. Turn on
   **Allow anonymous sign-ins** and save.
5. **Project Settings**, then **API** (or **API Keys**). Copy the **Project URL** and the
   **anon / publishable** key. Never use the `service_role` / secret key in the app.

### 2. Run the app

```powershell
cd web
copy .env.example .env.local      # then paste the URL and key into .env.local
npm install
npm run dev
```

Open the `Local:` address it prints (http://localhost:5173).

### 3. Try it on your phone

`npm run dev` also prints a `Network:` address such as http://192.168.1.20:5173.
Open that on a phone on the **same Wi-Fi** (campus Wi-Fi often blocks this, so a phone
hotspot works better). On plain `http://` the phone won't share GPS, so reports use
the stop's pin instead. For real GPS, and for "Add to Home screen", deploy it (below).

### 4. Deploy for a demo (HTTPS link)

Netlify or Vercel, free tier: import the repo, set **base directory** `web`, build
command `npm run build`, publish directory `web/dist`, and add the two `VITE_...`
environment variables. On Android Chrome open the link, then menu, **Add to Home screen**.

## Data

| What | Where to change it |
| --- | --- |
| Stop names and coordinates | `supabase/seed/stops.csv` |
| Routes, stop order, minutes between stops, timetable pattern | `supabase/seed/routes.json` |
| Regenerate the seed | `node supabase/seed/build_seed.mjs`, then run `supabase/seed/seed.sql` in the SQL Editor |
| Service alerts, holidays, quick fixes | Supabase **Table Editor** |

Only Bellville and District Six have coordinates so far: the campus centres from
Wikipedia, marked unverified. Shuttle stops are usually at a gate, so move them.
Stops without coordinates still have timetables; they just don't show on the map
and get "ETA unknown".

**Every timetable row is a placeholder** (`is_placeholder = true`) and the app says so.
Weekdays only, 06:30 to 22:00, every 20 min at peak and 40 min off-peak.

### Making someone an admin or driver

Run in the SQL Editor (find the user ID under Authentication, Users):

```sql
update auth.users
   set raw_app_meta_data = raw_app_meta_data || '{"role":"admin"}'  -- or "driver"
 where id = '<user id>';
```

They need to reopen the app to get the new role.

## How it fits together

```
phone ──report──▶ shuttle_pings (append-only, rate-limited, RLS)
                        │  every 30 s: refresh_route_live_status()   (pg_cron)
                        ▼
                  route_live_status (cache)  ──▶  latest_ping_per_route (view)  ──▶ app
```

* The app reads only the view. If nobody reports, or the job stops, the view says
  `no_data` after 10 minutes and the app shows "No live data" / "ETA unknown".
* ETA = straight-line distance from the last report to your stop ÷ recent average
  speed, clamped to 1 to 15 minutes ("15+ min" when longer). Always shown with
  "last seen X ago".
* Offline: routes, stops, timetable, alerts and the last status are saved on the phone
  (IndexedDB); the app shell and seen map tiles are cached by the service worker.

```
web/                         React + Vite + TypeScript PWA, Leaflet + OpenStreetMap
  src/lib/sources/           ShuttleDataSource, CrowdsourceSource, OfficialGpsSource (stub)
  src/lib/dataSource.ts      the one line to change when switching sources
  src/lib/eta.ts             ETA and freshness rules (tested)
  src/lib/timetable.ts       Cape Town time, day types, upcoming departures (tested)
  src/screens/               Home, RouteDetail, Report, Alerts, Settings
supabase/
  migrations/                schema, RLS, rate limiting, cache, cron
  setup_all.sql              migrations + seed in one file for the SQL Editor
  functions/ingest/          Edge Function for pulling external feeds (official GPS later)
  seed/                      stops.csv, routes.json, build_seed.mjs, seed.sql
  tests/run_local.sh         database tests on plain Postgres (Linux / WSL)
```

Tests: `cd web && npm test` (ETA, timetable, hashing).

## Adding an official GPS source later

1. Implement `OfficialGpsSource.fetchNew()` in `supabase/functions/_shared/ping_source.ts`
   (the contract is in the comment there). Pings use `reporter_type = 'official_gps'`.
2. Deploy the function and set the two Vault secrets described in
   `migrations/20261130000600_realtime_and_cron.sql`, then re-run that block so the
   ingest job is scheduled.
3. Optionally switch `web/src/lib/dataSource.ts` to `OfficialGpsSource` to label data as
   official and turn off student reports. No screen changes.

The worker already prefers official and driver fixes over student reports.

## Privacy

* No name, email or phone number. Each install signs in anonymously.
* The app never reads hardware IDs. It makes a random ID on the phone and sends only
  `sha256("cput-shuttle:v1:" + id)`. The database rejects anything that isn't a
  64-character hash.
* Students can read pings but not the hash or user ID columns, so nobody can follow
  one phone's reports.

## Known limitations of crowdsourced data

* No reports means no status. Early mornings and quiet routes will mostly say "No live data".
* One student can be wrong (wrong route or stop). The app shows how many people
  reported, and drivers and official GPS outrank students.
* Straight-line ETA underestimates on winding roads and can't tell if the shuttle
  already passed your stop.
* Without GPS permission a report uses the stop's pin, and the map says so.
* Rate limits (1 report per minute, 20 per hour per phone) slow abuse but don't stop
  a determined person.

## Branding

CPUT's logo needs approval from CPUT Marketing and Communication before use. Drop
an approved `logo.svg` into `web/public/brand/` and the header uses it. The colours
in `web/src/styles.css` approximate CPUT's three blues; replace them with the official
values from the brand manual.

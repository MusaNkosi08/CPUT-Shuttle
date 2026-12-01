# CPUT-Shuttle

An unofficial web app for CPUT students that shows campus shuttle times and where the shuttle was last reported. It installs on a phone like a normal app (PWA) and still works on weak campus Wi-Fi.

> Not affiliated with CPUT or HG Services. All timetable data is a **placeholder** until the operator confirms it.

## Features

- **Routes:** each route's next departure, plus a live status badge ("Seen 2 min ago" or "No live data").
- **Route map:** stops and the last reported shuttle position on OpenStreetMap, plus today's remaining departures.
- **Report:** one tap for "I'm on the shuttle" or "Shuttle just left". Rate-limited to one report per minute per phone.
- **ETA:** only shown when a report is less than 10 minutes old, and always shows how long ago that report was. Otherwise it says "unknown" and doesn't guess.
- **Alerts:** service notices posted by admins.
- **Offline:** the timetable and last known status are saved on the phone.

## Tech stack

| Part | Tools |
| --- | --- |
| App | React, Vite, TypeScript, Leaflet, vite-plugin-pwa |
| Backend | Supabase (Postgres, Row Level Security, Realtime, pg_cron) |
| Maps | OpenStreetMap (free, no API key) |

## Getting started

**Requirements:** Node.js 20+ and a free Supabase project.

1. **Database:** in the Supabase SQL Editor, run `supabase/setup_all.sql` once.
2. **Auth:** turn on anonymous sign-ins under Authentication → Sign In / Providers.
3. **App:**
   ```bash
   cd web
   cp .env.example .env.local   # Windows: copy .env.example .env.local
   # paste your Supabase Project URL and anon key into .env.local
   npm install
   npm run dev
   ```
4. Open http://localhost:5173.

To test on a phone, open the `Network:` address that `npm run dev` prints. The phone and laptop need to be on the same Wi-Fi. Phones only share GPS over HTTPS, so deploy to Netlify or Vercel (base directory `web`) for a proper demo.

## Project structure

```
web/
  src/screens/        Home, RouteDetail, Report, Alerts, Settings
  src/lib/sources/    data source interface (crowdsourced now, official GPS later)
  src/lib/eta.ts      ETA and freshness rules
supabase/
  migrations/         tables, security rules, rate limits, 30 s refresh job
  seed/               stops.csv, routes.json, build_seed.mjs
  setup_all.sql       migrations and seed in one file
  functions/ingest/   Edge Function for a future official GPS feed
```

## How live data works

Student reports go into `shuttle_pings`. A database job runs every 30 seconds and combines the latest reports into a cache. The app only reads that cache. If no one has reported in the last 10 minutes, the app shows "No live data".

## Editing data

- **Stops and coordinates:** edit `supabase/seed/stops.csv`.
- **Routes and timetable pattern:** edit `supabase/seed/routes.json`.
- **Applying changes:** run `node supabase/seed/build_seed.mjs`, then run the generated `seed.sql` in the SQL Editor.
- **Alerts and quick fixes:** use the Supabase Table Editor.

## Privacy

- No names, emails or phone numbers. Each install signs in anonymously.
- Reports carry a hashed, random per-install ID, never a hardware ID.
- Students can't see who sent a report.

## Known limitations

- With no reports, there's no live status.
- One student report can be wrong. The app shows how many people reported.
- The ETA uses straight-line distance, so it can be optimistic on winding roads.
- The timetable is a placeholder, and most stops don't have map pins yet.

## Roadmap

- "Shuttle 5 min away" push notifications
- Verified stop coordinates and a confirmed timetable
- An official GPS feed from HG Services
- Admin tools

## Testing

```bash
cd web && npm test                 # ETA, timetable, hashing
./supabase/tests/run_local.sh      # database rules (Linux or WSL, needs Postgres)
```

## Branding

The colours approximate CPUT's blue palette and can be changed in `web/src/styles.css`. The CPUT logo is not included because using it needs approval from CPUT Marketing and Communication. Once you have approval, add the logo as `web/public/brand/logo.svg`.

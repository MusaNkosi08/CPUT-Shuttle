// Ingestion worker. Called every 30 s by pg_cron (migration 0600).
// 1. Pull from every enabled PingSource and insert into shuttle_pings.
// 2. Rebuild the serving cache (route_live_status) via refresh_route_live_status().
// A failing source is logged and skipped; the cache refresh still runs.

import { createClient } from "jsr:@supabase/supabase-js@2";
import { sources } from "../_shared/ping_source.ts";

const SUPABASE_URL = Deno.env.get("SUPABASE_URL")!;
const SERVICE_KEY = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;
const INGEST_SECRET = Deno.env.get("INGEST_SECRET");

function timingSafeEqual(a: string, b: string): boolean {
  if (a.length !== b.length) return false;
  let diff = 0;
  for (let i = 0; i < a.length; i++) diff |= a.charCodeAt(i) ^ b.charCodeAt(i);
  return diff === 0;
}

Deno.serve(async (req) => {
  const given = req.headers.get("x-ingest-secret") ?? "";
  if (!INGEST_SECRET || !timingSafeEqual(given, INGEST_SECRET)) {
    return new Response("forbidden", { status: 403 });
  }

  const db = createClient(SUPABASE_URL, SERVICE_KEY, { auth: { persistSession: false } });
  const report: Record<string, unknown> = {};

  for (const source of sources) {
    if (!source.enabled()) {
      report[source.name] = "disabled";
      continue;
    }
    try {
      const rows = await source.fetchNew();
      if (rows.length > 0) {
        const { error } = await db.from("shuttle_pings").insert(rows);
        if (error) throw error;
      }
      report[source.name] = rows.length;
    } catch (e) {
      console.error(`source ${source.name} failed`, e);
      report[source.name] = `error: ${(e as Error).message}`;
    }
  }

  const { data, error } = await db.rpc("refresh_route_live_status");
  if (error) {
    console.error("refresh_route_live_status failed", error);
    return Response.json({ ok: false, sources: report, error: error.message }, { status: 500 });
  }

  return Response.json({ ok: true, sources: report, routes_updated: data });
});

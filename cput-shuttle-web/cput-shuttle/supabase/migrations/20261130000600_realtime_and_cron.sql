-- 0600 Realtime publication + 30 s ingestion schedule.
--
-- Realtime can't stream a view, so the app subscribes to route_live_status
-- and service_alerts, then re-reads the views. Freshness ('live' -> 'no_data')
-- changes with the clock, not with a row change, so the app also re-evaluates
-- status locally every few seconds from last_reported_at.

do $$
begin
  if exists (select 1 from pg_publication where pubname = 'supabase_realtime') then
    alter publication supabase_realtime add table public.route_live_status;
    alter publication supabase_realtime add table public.service_alerts;
  else
    raise notice 'supabase_realtime publication not found; skipping (plain Postgres?)';
  end if;
end;
$$;

-- Schedules (pg_cron 1.5+ supports '30 seconds'). Skipped where pg_cron is missing.
--
-- 1. refresh-route-live-status: rebuilds the serving cache from shuttle_pings in
--    plain SQL. This alone is enough for crowdsourced data, so the demo works
--    without deploying any Edge Function.
-- 2. ingest-shuttle-pings: calls the `ingest` Edge Function, which pulls external
--    sources (the official GPS feed, later). Only scheduled if these Vault
--    secrets exist when the migration runs:
--      select vault.create_secret('https://<project-ref>.supabase.co', 'project_url');
--      select vault.create_secret('<long random string>',            'ingest_secret');
--    Add them later and re-run this block (see README).
do $$
declare
  has_secrets boolean := false;
begin
  if not exists (select 1 from pg_available_extensions where name = 'pg_cron') then
    raise notice 'pg_cron not available; call refresh_route_live_status() yourself (plain Postgres?)';
    return;
  end if;
  create extension if not exists pg_cron;

  perform cron.schedule('refresh-route-live-status', '30 seconds',
                        'select public.refresh_route_live_status()');

  if exists (select 1 from pg_available_extensions where name = 'pg_net')
     and to_regclass('vault.decrypted_secrets') is not null then
    execute $q$select count(*) = 2 from vault.decrypted_secrets
               where name in ('project_url', 'ingest_secret')$q$ into has_secrets;
  end if;

  if has_secrets then
    create extension if not exists pg_net;
    perform cron.schedule(
      'ingest-shuttle-pings',
      '30 seconds',
      $job$
        select net.http_post(
          url     := (select decrypted_secret from vault.decrypted_secrets where name = 'project_url')
                     || '/functions/v1/ingest',
          headers := jsonb_build_object(
                       'Content-Type', 'application/json',
                       'x-ingest-secret',
                       (select decrypted_secret from vault.decrypted_secrets where name = 'ingest_secret')),
          body    := '{}'::jsonb,
          timeout_milliseconds := 20000
        );
      $job$
    );
  else
    raise notice 'Vault secrets project_url/ingest_secret not set; Edge Function ingest not scheduled (fine for crowdsourced v0)';
  end if;
end;
$$;

-- CPUT Shuttle: full database setup for the Supabase SQL Editor.
-- Paste into a NEW query on a fresh project and press Run. Generated from migrations/ + seed/seed.sql.

-- ===== 20261130000100_foundation.sql =====
-- 0100 Foundation: extensions, enums, role helpers, shared trigger functions.
--
-- Roles
--   anon           : not signed in. Read-only on public network data.
--   authenticated  : every app install signs in anonymously (Supabase anonymous auth),
--                    so "student" = authenticated with no special app_metadata role.
--   app_metadata.role = 'driver' : may post driver pings.
--   app_metadata.role = 'admin'  : may write timetable, stops, routes, alerts.
--   service_role   : Edge Functions (ingestion worker, push). Bypasses RLS.
--
-- app_metadata can only be set with the service key, so a client cannot promote itself.

create extension if not exists pgcrypto with schema extensions;

create type public.day_type      as enum ('weekday', 'sat', 'sun', 'holiday');
-- official_gps is reserved for the future HG Services / CPUT feed (see README).
create type public.reporter_type as enum ('driver', 'student', 'official_gps');
-- on_board  = "I'm on the shuttle at [stop]"
-- departed  = "Shuttle just left [stop]"
-- position  = periodic GPS fix (driver app or official feed)
create type public.ping_event     as enum ('on_board', 'departed', 'position');
create type public.alert_severity as enum ('info', 'warning', 'critical');

create or replace function public.app_role()
returns text
language sql
stable
set search_path = ''
as $$
  select coalesce(auth.jwt() -> 'app_metadata' ->> 'role', 'student');
$$;

create or replace function public.is_admin()
returns boolean language sql stable set search_path = ''
as $$ select public.app_role() = 'admin'; $$;

create or replace function public.is_driver()
returns boolean language sql stable set search_path = ''
as $$ select public.app_role() in ('driver', 'admin'); $$;

create or replace function public.set_updated_at()
returns trigger language plpgsql set search_path = ''
as $$
begin
  new.updated_at := now();
  return new;
end;
$$;

-- Great-circle distance in km. Used by the worker for speed estimates.
-- The app does its own haversine for ETA so it keeps working offline.
create or replace function public.haversine_km(
  lat1 double precision, lng1 double precision,
  lat2 double precision, lng2 double precision
)
returns double precision
language sql
immutable
parallel safe
set search_path = ''
as $$
  select 2 * 6371.0088 * asin(sqrt(
    power(sin(radians(lat2 - lat1) / 2), 2) +
    cos(radians(lat1)) * cos(radians(lat2)) * power(sin(radians(lng2 - lng1) / 2), 2)
  ));
$$;

-- All service times are local to Cape Town.
create or replace function public.local_now()
returns timestamp language sql stable set search_path = ''
as $$ select now() at time zone 'Africa/Johannesburg'; $$;

-- ===== 20261130000200_network.sql =====
-- 0200 Network: routes, stops, route_stops, holidays, timetable.
-- This is static-ish reference data. Only admins write it.

create table public.routes (
  id          text primary key check (id ~ '^[a-z0-9-]{1,40}$'),
  name        text not null check (length(name) between 1 and 80),
  description text,
  active      boolean not null default true,
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now()
);

create table public.stops (
  id              text primary key check (id ~ '^[a-z0-9-]{1,40}$'),
  name            text not null check (length(name) between 1 and 80),
  lat             double precision,
  lng             double precision,
  -- false until someone has confirmed the pin on the ground.
  coords_verified boolean not null default false,
  campus          text,
  -- Denormalised copy of route_stops, kept in sync by trigger. Do not write directly.
  route_ids       text[] not null default '{}',
  created_at      timestamptz not null default now(),
  updated_at      timestamptz not null default now(),
  constraint stops_coords_pair check ((lat is null) = (lng is null)),
  -- Catches swapped lat/lng and typos. All CPUT campuses sit inside this box
  -- (Cape Town CBD, Bellville, Mowbray, Granger Bay, Wellington).
  constraint stops_in_western_cape check (
    lat is null or (lat between -34.5 and -33.0 and lng between 18.0 and 19.5)
  )
);

create table public.route_stops (
  route_id               text not null references public.routes (id) on delete cascade,
  stop_id                text not null references public.stops (id) on delete restrict,
  sequence               integer not null check (sequence >= 1),
  est_minutes_from_start integer not null check (est_minutes_from_start >= 0),
  primary key (route_id, sequence)
  -- No unique (route_id, stop_id): a loop (Route C) may visit its start stop again.
);
create index route_stops_stop_idx on public.route_stops (stop_id);

-- est_minutes_from_start must not go backwards along the route.
create or replace function public.route_stops_check_order()
returns trigger language plpgsql set search_path = ''
as $$
begin
  if exists (
    select 1 from public.route_stops rs
    where rs.route_id = new.route_id
      and ((rs.sequence < new.sequence and rs.est_minutes_from_start > new.est_minutes_from_start)
        or (rs.sequence > new.sequence and rs.est_minutes_from_start < new.est_minutes_from_start))
  ) then
    raise exception 'est_minutes_from_start for % seq % breaks route order', new.route_id, new.sequence;
  end if;
  return new;
end;
$$;

create constraint trigger route_stops_order
  after insert or update on public.route_stops
  deferrable initially deferred
  for each row execute function public.route_stops_check_order();

-- Keep stops.route_ids in sync with route_stops.
create or replace function public.sync_stop_route_ids()
returns trigger language plpgsql set search_path = ''
as $$
declare
  affected text[];
begin
  affected := array_remove(array[
    case when tg_op in ('INSERT', 'UPDATE') then new.stop_id end,
    case when tg_op in ('UPDATE', 'DELETE') then old.stop_id end
  ], null);

  update public.stops s
     set route_ids = coalesce(
           (select array_agg(distinct rs.route_id order by rs.route_id)
              from public.route_stops rs where rs.stop_id = s.id),
           '{}')
   where s.id = any (affected);
  return null;
end;
$$;

create trigger route_stops_sync_route_ids
  after insert or update or delete on public.route_stops
  for each row execute function public.sync_stop_route_ids();

create table public.public_holidays (
  holiday_date date primary key,
  name         text not null
);

create or replace function public.day_type_for(d date)
returns public.day_type language sql stable set search_path = ''
as $$
  select case
    when exists (select 1 from public.public_holidays h where h.holiday_date = d) then 'holiday'
    when extract(isodow from d) = 6 then 'sat'
    when extract(isodow from d) = 7 then 'sun'
    else 'weekday'
  end::public.day_type;
$$;

create table public.timetable (
  id             bigint generated always as identity primary key,
  route_id       text not null references public.routes (id) on delete cascade,
  stop_id        text not null references public.stops (id) on delete cascade,
  day_type       public.day_type not null,
  departure_time time not null,
  -- Every seeded row is a placeholder until HG Services / CPUT confirm it.
  -- The app shows a "Placeholder timetable" label while this is true.
  is_placeholder boolean not null default true,
  source         text not null default 'PLACEHOLDER - not an official timetable',
  created_at     timestamptz not null default now(),
  updated_at     timestamptz not null default now(),
  unique (route_id, stop_id, day_type, departure_time)
);
create index timetable_lookup_idx on public.timetable (route_id, day_type, departure_time);

-- A departure must be at a stop that is actually on the route.
create or replace function public.timetable_check_stop_on_route()
returns trigger language plpgsql set search_path = ''
as $$
begin
  if not exists (select 1 from public.route_stops rs
                 where rs.route_id = new.route_id and rs.stop_id = new.stop_id) then
    raise exception 'stop % is not on route %', new.stop_id, new.route_id;
  end if;
  return new;
end;
$$;

create trigger timetable_stop_on_route
  before insert or update on public.timetable
  for each row execute function public.timetable_check_stop_on_route();

create trigger routes_updated_at    before update on public.routes    for each row execute function public.set_updated_at();
create trigger stops_updated_at     before update on public.stops     for each row execute function public.set_updated_at();
create trigger timetable_updated_at before update on public.timetable for each row execute function public.set_updated_at();

-- Remaining departures today (Cape Town time) for a route, optionally at one stop.
-- The app computes the same thing from its offline cache; this is for the push
-- worker and for quick checks in the SQL editor.
create or replace function public.upcoming_departures(
  p_route_id text,
  p_stop_id  text default null,
  p_limit    integer default 20
)
returns table (
  route_id       text,
  stop_id        text,
  departure_time time,
  departs_at     timestamptz,
  is_placeholder boolean
)
language sql
stable
set search_path = ''
as $$
  with clock as (
    select public.local_now()::date as d, public.local_now()::time as t
  )
  select tt.route_id, tt.stop_id, tt.departure_time,
         ((c.d + tt.departure_time) at time zone 'Africa/Johannesburg') as departs_at,
         tt.is_placeholder
    from public.timetable tt
    cross join clock c
   where tt.route_id = p_route_id
     and (p_stop_id is null or tt.stop_id = p_stop_id)
     and tt.day_type = public.day_type_for(c.d)
     and tt.departure_time >= c.t
   order by tt.departure_time, tt.stop_id
   limit greatest(1, least(p_limit, 200));
$$;

-- ===== 20261130000300_pings_and_live_status.sql =====
-- 0300 Live data.
--
-- Ingestion side : shuttle_pings (append-only raw reports from any source)
-- Serving side   : route_live_status (written only by the ingestion worker)
--                  latest_ping_per_route (view the app reads)
--
-- The app never reads shuttle_pings to decide what to show. If the worker stops,
-- route_live_status stops updating and the view falls back to 'no_data' after
-- 10 minutes. Nothing in the UI waits on a live feed.

create table public.shuttle_pings (
  id                 bigint generated always as identity primary key,
  route_id           text not null references public.routes (id) on delete cascade,
  stop_id            text references public.stops (id) on delete set null,
  event              public.ping_event not null default 'position',
  reporter_type      public.reporter_type not null,
  lat                double precision,
  lng                double precision,
  location_source    text not null default 'device_gps'
                     check (location_source in ('device_gps', 'stop_coords', 'vehicle_gps')),
  accuracy_m         real check (accuracy_m is null or accuracy_m >= 0),
  reported_at        timestamptz not null,
  received_at        timestamptz not null default now(),
  -- SHA-256 hex of a random per-install ID (see README, Privacy). Raw IDs are
  -- rejected by the format check: only 64 lowercase hex characters fit.
  source_device_hash text not null check (source_device_hash ~ '^[0-9a-f]{64}$'),
  reporter_user_id   uuid default auth.uid() references auth.users (id) on delete set null,

  constraint pings_reported_at_sane check (
    reported_at <= received_at + interval '1 minute'
    and reported_at >= received_at - interval '15 minutes'
  ),
  constraint pings_in_western_cape check (
    lat is null or (lat between -34.5 and -33.0 and lng between 18.0 and 19.5)
  ),
  -- Student reports are always tied to a stop ("at [stop]" / "left [stop]").
  constraint pings_student_needs_stop check (reporter_type <> 'student' or stop_id is not null),
  constraint pings_student_events check (reporter_type <> 'student' or event in ('on_board', 'departed'))
);

create index shuttle_pings_route_time_idx  on public.shuttle_pings (route_id, reported_at desc);
create index shuttle_pings_device_time_idx on public.shuttle_pings (source_device_hash, received_at desc);
create index shuttle_pings_user_time_idx   on public.shuttle_pings (reporter_user_id, received_at desc);

-- Validation + rate limiting. Runs as definer so it can see other rows
-- regardless of the caller's column grants.
--   student : 1 report / 60 s and 20 / hour, per device hash AND per user
--   driver  : 1 report / 10 s per device hash
--   official_gps : not limited here (service role only)
create or replace function public.shuttle_pings_before_insert()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  stop_lat double precision;
  stop_lng double precision;
  last_at  timestamptz;
  hour_count integer;
  min_gap  interval;
begin
  if new.stop_id is not null then
    if not exists (select 1 from public.route_stops rs
                   where rs.route_id = new.route_id and rs.stop_id = new.stop_id) then
      raise exception 'stop % is not on route %', new.stop_id, new.route_id
        using errcode = '22023';
    end if;
  end if;

  -- No device fix: use the stop's pin, and say so.
  if new.lat is null then
    select s.lat, s.lng into stop_lat, stop_lng from public.stops s where s.id = new.stop_id;
    if stop_lat is null then
      raise exception 'no location: device sent none and stop has no coordinates'
        using errcode = '22023';
    end if;
    new.lat := stop_lat;
    new.lng := stop_lng;
    new.location_source := 'stop_coords';
  end if;

  if new.reporter_type = 'official_gps' then
    return new;
  end if;

  -- Serialise concurrent inserts from the same device so the limit can't be raced.
  perform pg_advisory_xact_lock(hashtextextended(new.source_device_hash, 0));

  select max(p.received_at) into last_at
    from public.shuttle_pings p
   where (p.source_device_hash = new.source_device_hash
          or (new.reporter_user_id is not null and p.reporter_user_id = new.reporter_user_id))
     and p.received_at > now() - interval '1 hour';

  min_gap := case new.reporter_type when 'driver' then interval '10 seconds'
                                    else interval '60 seconds' end;

  if last_at is not null and last_at > now() - min_gap then
    raise exception 'rate_limited'
      using errcode = 'PT429',
            hint = greatest(1, ceil(extract(epoch from (last_at + min_gap) - now())))::text;
  end if;

  if new.reporter_type = 'student' then
    select count(*) into hour_count
      from public.shuttle_pings p
     where (p.source_device_hash = new.source_device_hash
            or (new.reporter_user_id is not null and p.reporter_user_id = new.reporter_user_id))
       and p.received_at > now() - interval '1 hour';
    if hour_count >= 20 then
      raise exception 'rate_limited' using errcode = 'PT429', hint = '3600';
    end if;
  end if;

  return new;
end;
$$;

create trigger shuttle_pings_validate
  before insert on public.shuttle_pings
  for each row execute function public.shuttle_pings_before_insert();

-- Pings are append-only. Even admins correct data by adding, not editing.
create or replace function public.shuttle_pings_immutable()
returns trigger language plpgsql set search_path = ''
as $$
begin
  raise exception 'shuttle_pings is append-only';
end;
$$;

create trigger shuttle_pings_no_update
  before update on public.shuttle_pings
  for each row execute function public.shuttle_pings_immutable();

-- Serving cache. One row per route, written by refresh_route_live_status().
create table public.route_live_status (
  route_id        text primary key references public.routes (id) on delete cascade,
  lat             double precision not null,
  lng             double precision not null,
  reported_at     timestamptz not null,
  reporter_type   public.reporter_type not null,
  location_source text not null,
  last_stop_id    text references public.stops (id) on delete set null,
  last_event      public.ping_event not null,
  -- distinct devices that reported on this route in the last 10 minutes
  reporters_10m   integer not null default 0,
  -- single_report | corroborated | driver | official
  confidence      text not null,
  avg_speed_kmh   real not null,
  speed_source    text not null check (speed_source in ('measured', 'default')),
  computed_at     timestamptz not null default now()
);

-- Ingestion worker body. Called by the `ingest` Edge Function every 30 s.
-- Returns the number of routes updated.
create or replace function public.refresh_route_live_status(
  p_window          interval default interval '10 minutes',
  p_default_speed   real default 25.0
)
returns integer
language plpgsql
security definer
set search_path = ''
as $$
declare
  updated integer;
begin
  with recent as (
    select p.*
      from public.shuttle_pings p
      join public.routes r on r.id = p.route_id and r.active
     where p.reported_at > now() - p_window
  ),
  -- Prefer official/driver fixes from the last 3 minutes over student reports.
  ranked as (
    select r.*,
           row_number() over (
             partition by r.route_id
             order by (r.reporter_type in ('official_gps', 'driver')
                       and r.reported_at > now() - interval '3 minutes') desc,
                      r.reported_at desc,
                      case r.reporter_type when 'official_gps' then 0 when 'driver' then 1 else 2 end
           ) as rn
      from recent r
  ),
  chosen as (select * from ranked where rn = 1),
  reporters as (
    select route_id, count(distinct source_device_hash)::int as n
      from recent group by route_id
  ),
  corroboration as (
    select c.route_id, count(distinct r.source_device_hash)::int as n
      from chosen c
      join recent r on r.route_id = c.route_id
                   and abs(extract(epoch from r.reported_at - c.reported_at)) <= 180
     group by c.route_id
  ),
  -- Speed from consecutive reports on the same route. Noisy with crowdsourcing,
  -- so keep only plausible pairs: 1-15 min apart, 5-80 km/h.
  legs as (
    select route_id,
           public.haversine_km(lag(lat) over w, lag(lng) over w, lat, lng) as km,
           extract(epoch from reported_at - lag(reported_at) over w) / 3600.0 as hours
      from recent
    window w as (partition by route_id order by reported_at)
  ),
  speeds as (
    select route_id, avg(km / hours)::real as kmh
      from legs
     where hours between (1.0 / 60) and (15.0 / 60)
       and km / hours between 5 and 80
     group by route_id
  )
  insert into public.route_live_status as s (
    route_id, lat, lng, reported_at, reporter_type, location_source,
    last_stop_id, last_event, reporters_10m, confidence,
    avg_speed_kmh, speed_source, computed_at
  )
  select c.route_id, c.lat, c.lng, c.reported_at, c.reporter_type, c.location_source,
         c.stop_id, c.event, coalesce(rp.n, 0),
         case
           when c.reporter_type = 'official_gps' then 'official'
           when c.reporter_type = 'driver' then 'driver'
           when coalesce(co.n, 1) >= 2 then 'corroborated'
           else 'single_report'
         end,
         coalesce(sp.kmh, p_default_speed),
         case when sp.kmh is null then 'default' else 'measured' end,
         now()
    from chosen c
    left join reporters rp on rp.route_id = c.route_id
    left join corroboration co on co.route_id = c.route_id
    left join speeds sp on sp.route_id = c.route_id
  on conflict (route_id) do update set
    lat = excluded.lat, lng = excluded.lng, reported_at = excluded.reported_at,
    reporter_type = excluded.reporter_type, location_source = excluded.location_source,
    last_stop_id = excluded.last_stop_id, last_event = excluded.last_event,
    reporters_10m = excluded.reporters_10m, confidence = excluded.confidence,
    avg_speed_kmh = excluded.avg_speed_kmh, speed_source = excluded.speed_source,
    computed_at = excluded.computed_at
  -- Never overwrite a newer cached fix with an older one.
  where excluded.reported_at >= s.reported_at;

  get diagnostics updated = row_count;
  return updated;
end;
$$;

-- What the app reads. One row per active route, always.
-- status = 'live'    : a report exists from the last 10 minutes; position fields set.
-- status = 'no_data' : nothing fresh. Position, speed and confidence are NULL so
--                      no client can accidentally draw a stale marker or fake ETA.
-- last_reported_at is always exposed so the UI can say "last report 47 min ago".
create view public.latest_ping_per_route
with (security_invoker = true)
as
select r.id   as route_id,
       r.name as route_name,
       case when s.reported_at > now() - interval '10 minutes' then 'live' else 'no_data' end as status,
       case when s.reported_at > now() - interval '10 minutes' then s.lat end            as lat,
       case when s.reported_at > now() - interval '10 minutes' then s.lng end            as lng,
       case when s.reported_at > now() - interval '10 minutes' then s.reporter_type end  as reporter_type,
       case when s.reported_at > now() - interval '10 minutes' then s.location_source end as location_source,
       case when s.reported_at > now() - interval '10 minutes' then s.last_stop_id end   as last_stop_id,
       case when s.reported_at > now() - interval '10 minutes' then s.last_event end     as last_event,
       case when s.reported_at > now() - interval '10 minutes' then s.confidence end     as confidence,
       case when s.reported_at > now() - interval '10 minutes' then s.avg_speed_kmh end  as avg_speed_kmh,
       case when s.reported_at > now() - interval '10 minutes' then s.speed_source end   as speed_source,
       case when s.reported_at > now() - interval '10 minutes' then s.reporters_10m else 0 end as reporters_10m,
       s.reported_at as last_reported_at,
       floor(extract(epoch from now() - s.reported_at))::int as seconds_since_report,
       -- If this is old, the worker itself is down. The app shows a small notice.
       s.computed_at as worker_computed_at
  from public.routes r
  left join public.route_live_status s on s.route_id = r.id
 where r.active;

-- ===== 20261130000400_alerts_and_settings.sql =====
-- 0400 Service alerts, per-user settings, push dedupe log.

create table public.service_alerts (
  id         bigint generated always as identity primary key,
  route_id   text references public.routes (id) on delete cascade,  -- null = all routes
  message    text not null check (length(message) between 1 and 500),
  severity   public.alert_severity not null default 'info',
  starts_at  timestamptz not null default now(),
  ends_at    timestamptz,
  created_by uuid default auth.uid() references auth.users (id) on delete set null,
  created_at timestamptz not null default now(),
  constraint alerts_window check (ends_at is null or ends_at > starts_at)
);
create index service_alerts_active_idx on public.service_alerts (starts_at, ends_at);

create view public.active_service_alerts
with (security_invoker = true)
as
select id, route_id, message, severity, starts_at, ends_at, created_at
  from public.service_alerts
 where starts_at <= now()
   and (ends_at is null or ends_at > now());

create table public.user_settings (
  user_id             uuid primary key default auth.uid() references auth.users (id) on delete cascade,
  home_stop_id        text references public.stops (id) on delete set null,
  notify_enabled      boolean not null default false,
  notify_lead_minutes integer not null default 5 check (notify_lead_minutes between 1 and 15),
  -- FCM registration token. Needed to deliver pushes. Only the owner and the
  -- service role can read it; it is never joined to pings in anything the app reads.
  fcm_token           text,
  updated_at          timestamptz not null default now()
);

create trigger user_settings_updated_at
  before update on public.user_settings
  for each row execute function public.set_updated_at();

-- One "5 min away" push per user, route and stop per 20 minutes.
-- Server-side only. Rows older than 7 days can be pruned.
create table public.notification_log (
  id          bigint generated always as identity primary key,
  user_id     uuid not null references auth.users (id) on delete cascade,
  route_id    text not null references public.routes (id) on delete cascade,
  stop_id     text not null references public.stops (id) on delete cascade,
  eta_minutes integer not null,
  ping_reported_at timestamptz not null,
  sent_at     timestamptz not null default now()
);
create index notification_log_dedupe_idx on public.notification_log (user_id, route_id, stop_id, sent_at desc);

-- ===== 20261130000500_rls.sql =====
-- 0500 Row Level Security and grants.
--
-- Supabase grants ALL on new public tables to anon/authenticated by default.
-- We revoke that and grant back only what each role needs, then let RLS
-- decide row access. Two layers: a missing policy OR a missing grant blocks.

-- Start from nothing.
revoke all on all tables    in schema public from anon, authenticated;
revoke all on all functions in schema public from public, anon, authenticated;

-- RLS on every table.
alter table public.routes            enable row level security;
alter table public.stops             enable row level security;
alter table public.route_stops       enable row level security;
alter table public.public_holidays   enable row level security;
alter table public.timetable         enable row level security;
alter table public.shuttle_pings     enable row level security;
alter table public.route_live_status enable row level security;
alter table public.service_alerts    enable row level security;
alter table public.user_settings     enable row level security;
alter table public.notification_log  enable row level security;

-- Reference data: everyone reads, admins write.
do $$
declare t text;
begin
  foreach t in array array['routes', 'stops', 'route_stops', 'public_holidays', 'timetable', 'service_alerts']
  loop
    execute format('grant select on public.%I to anon, authenticated', t);
    execute format('grant insert, update, delete on public.%I to authenticated', t);
    execute format('create policy %I on public.%I for select to anon, authenticated using (true)',
                   t || '_read_all', t);
    execute format('create policy %I on public.%I for insert to authenticated with check (public.is_admin())',
                   t || '_admin_insert', t);
    execute format('create policy %I on public.%I for update to authenticated using (public.is_admin()) with check (public.is_admin())',
                   t || '_admin_update', t);
    execute format('create policy %I on public.%I for delete to authenticated using (public.is_admin())',
                   t || '_admin_delete', t);
  end loop;
end;
$$;

-- stops.route_ids is maintained by trigger; even admins should not hand-edit it.
revoke update on public.stops from authenticated;
grant update (name, lat, lng, coords_verified, campus) on public.stops to authenticated;

-- Pings.
-- Read: everyone may read pings, but NOT who sent them. Column grants hide
-- source_device_hash and reporter_user_id, so a student cannot track another
-- device's movements by its hash.
grant select (id, route_id, stop_id, event, reporter_type, lat, lng, location_source,
              accuracy_m, reported_at, received_at)
  on public.shuttle_pings to anon, authenticated;

create policy shuttle_pings_read_all on public.shuttle_pings
  for select to anon, authenticated using (true);

-- Write: signed-in users insert only their own rows. Students post student
-- reports; drivers (app_metadata.role) may post driver reports. official_gps is
-- service-role only. No update/delete grants at all.
grant insert (route_id, stop_id, event, reporter_type, lat, lng, accuracy_m,
              reported_at, source_device_hash, reporter_user_id)
  on public.shuttle_pings to authenticated;

create policy shuttle_pings_insert_own on public.shuttle_pings
  for insert to authenticated
  with check (
    reporter_user_id = auth.uid()
    and (
      reporter_type = 'student'
      or (reporter_type = 'driver' and public.is_driver())
    )
  );

-- Serving cache: read-only for clients. Only the worker (service role) writes.
grant select on public.route_live_status to anon, authenticated;
create policy route_live_status_read_all on public.route_live_status
  for select to anon, authenticated using (true);

-- Views run as the caller (security_invoker), so the grants above apply.
grant select on public.latest_ping_per_route to anon, authenticated;
grant select on public.active_service_alerts to anon, authenticated;

-- User settings: own row only.
grant select, insert, update, delete on public.user_settings to authenticated;
create policy user_settings_own on public.user_settings
  for all to authenticated
  using (user_id = auth.uid())
  with check (user_id = auth.uid());

-- notification_log: RLS on, no policies, no grants. Service role only.

-- Functions clients may call.
grant execute on function public.app_role()     to anon, authenticated;
grant execute on function public.is_admin()     to anon, authenticated;
grant execute on function public.is_driver()    to anon, authenticated;
grant execute on function public.local_now()    to anon, authenticated;
grant execute on function public.haversine_km(double precision, double precision, double precision, double precision) to anon, authenticated;
grant execute on function public.day_type_for(date) to anon, authenticated;
grant execute on function public.upcoming_departures(text, text, integer) to anon, authenticated;

-- Worker only.
grant execute on function public.refresh_route_live_status(interval, real) to service_role;

-- ===== 20261130000600_realtime_and_cron.sql =====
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

-- ===== seed.sql =====
-- GENERATED by supabase/seed/build_seed.mjs. Edit stops.csv / routes.json, not this file.
-- Every timetable row is PLACEHOLDER (is_placeholder = true). Not an official timetable.
begin;
set constraints all deferred;

-- Stops
insert into public.stops (id, name, campus, lat, lng, coords_verified) values ('bellville-campus', 'Bellville Campus', 'Bellville', -33.93222, 18.64028, false) on conflict (id) do update set name = excluded.name, campus = excluded.campus, lat = excluded.lat, lng = excluded.lng, coords_verified = excluded.coords_verified;
insert into public.stops (id, name, campus, lat, lng, coords_verified) values ('student-junction', 'Student Junction', 'Bellville', null, null, false) on conflict (id) do update set name = excluded.name, campus = excluded.campus, lat = excluded.lat, lng = excluded.lng, coords_verified = excluded.coords_verified;
insert into public.stops (id, name, campus, lat, lng, coords_verified) values ('belpark', 'Belpark', 'Bellville', null, null, false) on conflict (id) do update set name = excluded.name, campus = excluded.campus, lat = excluded.lat, lng = excluded.lng, coords_verified = excluded.coords_verified;
insert into public.stops (id, name, campus, lat, lng, coords_verified) values ('cape-suites', 'Cape Suites', 'Bellville', null, null, false) on conflict (id) do update set name = excluded.name, campus = excluded.campus, lat = excluded.lat, lng = excluded.lng, coords_verified = excluded.coords_verified;
insert into public.stops (id, name, campus, lat, lng, coords_verified) values ('district-six-campus', 'District Six Campus', 'District Six', -33.93111, 18.43028, false) on conflict (id) do update set name = excluded.name, campus = excluded.campus, lat = excluded.lat, lng = excluded.lng, coords_verified = excluded.coords_verified;
insert into public.stops (id, name, campus, lat, lng, coords_verified) values ('wellington-campus', 'Wellington Campus', 'Wellington', null, null, false) on conflict (id) do update set name = excluded.name, campus = excluded.campus, lat = excluded.lat, lng = excluded.lng, coords_verified = excluded.coords_verified;

-- Routes
insert into public.routes (id, name, description, active) values ('route-a', 'Route A: Bellville residences', 'Bellville Campus, Student Junction, Belpark, Cape Suites', true) on conflict (id) do update set name = excluded.name, description = excluded.description, active = true;
insert into public.routes (id, name, description, active) values ('route-b', 'Route B: Intercampus', 'Bellville Campus to District Six Campus', true) on conflict (id) do update set name = excluded.name, description = excluded.description, active = true;
insert into public.routes (id, name, description, active) values ('route-c', 'Route C: Wellington loop', 'Wellington Campus loop (other loop stops still to be added)', true) on conflict (id) do update set name = excluded.name, description = excluded.description, active = true;

-- Route stops and PLACEHOLDER weekday timetable (rebuilt from scratch)
delete from public.timetable where route_id in ('route-a', 'route-b', 'route-c') and is_placeholder;
delete from public.route_stops where route_id in ('route-a', 'route-b', 'route-c');
insert into public.route_stops values ('route-a', 'bellville-campus', 1, 0);
insert into public.route_stops values ('route-a', 'student-junction', 2, 5);
insert into public.route_stops values ('route-a', 'belpark', 3, 10);
insert into public.route_stops values ('route-a', 'cape-suites', 4, 15);
insert into public.timetable (route_id, stop_id, day_type, departure_time, is_placeholder, source) values
  ('route-a', 'bellville-campus', 'weekday', '06:30', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-a', 'student-junction', 'weekday', '06:35', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-a', 'belpark', 'weekday', '06:40', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-a', 'cape-suites', 'weekday', '06:45', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-a', 'bellville-campus', 'weekday', '06:50', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-a', 'student-junction', 'weekday', '06:55', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-a', 'belpark', 'weekday', '07:00', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-a', 'cape-suites', 'weekday', '07:05', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-a', 'bellville-campus', 'weekday', '07:10', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-a', 'student-junction', 'weekday', '07:15', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-a', 'belpark', 'weekday', '07:20', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-a', 'cape-suites', 'weekday', '07:25', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-a', 'bellville-campus', 'weekday', '07:30', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-a', 'student-junction', 'weekday', '07:35', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-a', 'belpark', 'weekday', '07:40', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-a', 'cape-suites', 'weekday', '07:45', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-a', 'bellville-campus', 'weekday', '07:50', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-a', 'student-junction', 'weekday', '07:55', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-a', 'belpark', 'weekday', '08:00', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-a', 'cape-suites', 'weekday', '08:05', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-a', 'bellville-campus', 'weekday', '08:10', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-a', 'student-junction', 'weekday', '08:15', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-a', 'belpark', 'weekday', '08:20', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-a', 'cape-suites', 'weekday', '08:25', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-a', 'bellville-campus', 'weekday', '08:30', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-a', 'student-junction', 'weekday', '08:35', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-a', 'belpark', 'weekday', '08:40', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-a', 'cape-suites', 'weekday', '08:45', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-a', 'bellville-campus', 'weekday', '08:50', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-a', 'student-junction', 'weekday', '08:55', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-a', 'belpark', 'weekday', '09:00', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-a', 'cape-suites', 'weekday', '09:05', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-a', 'bellville-campus', 'weekday', '09:10', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-a', 'student-junction', 'weekday', '09:15', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-a', 'belpark', 'weekday', '09:20', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-a', 'cape-suites', 'weekday', '09:25', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-a', 'bellville-campus', 'weekday', '09:50', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-a', 'student-junction', 'weekday', '09:55', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-a', 'belpark', 'weekday', '10:00', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-a', 'cape-suites', 'weekday', '10:05', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-a', 'bellville-campus', 'weekday', '10:30', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-a', 'student-junction', 'weekday', '10:35', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-a', 'belpark', 'weekday', '10:40', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-a', 'cape-suites', 'weekday', '10:45', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-a', 'bellville-campus', 'weekday', '11:10', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-a', 'student-junction', 'weekday', '11:15', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-a', 'belpark', 'weekday', '11:20', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-a', 'cape-suites', 'weekday', '11:25', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-a', 'bellville-campus', 'weekday', '11:50', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-a', 'student-junction', 'weekday', '11:55', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-a', 'belpark', 'weekday', '12:00', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-a', 'cape-suites', 'weekday', '12:05', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-a', 'bellville-campus', 'weekday', '12:30', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-a', 'student-junction', 'weekday', '12:35', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-a', 'belpark', 'weekday', '12:40', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-a', 'cape-suites', 'weekday', '12:45', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-a', 'bellville-campus', 'weekday', '13:10', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-a', 'student-junction', 'weekday', '13:15', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-a', 'belpark', 'weekday', '13:20', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-a', 'cape-suites', 'weekday', '13:25', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-a', 'bellville-campus', 'weekday', '13:50', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-a', 'student-junction', 'weekday', '13:55', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-a', 'belpark', 'weekday', '14:00', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-a', 'cape-suites', 'weekday', '14:05', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-a', 'bellville-campus', 'weekday', '14:30', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-a', 'student-junction', 'weekday', '14:35', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-a', 'belpark', 'weekday', '14:40', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-a', 'cape-suites', 'weekday', '14:45', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-a', 'bellville-campus', 'weekday', '15:10', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-a', 'student-junction', 'weekday', '15:15', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-a', 'belpark', 'weekday', '15:20', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-a', 'cape-suites', 'weekday', '15:25', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-a', 'bellville-campus', 'weekday', '15:30', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-a', 'student-junction', 'weekday', '15:35', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-a', 'belpark', 'weekday', '15:40', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-a', 'cape-suites', 'weekday', '15:45', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-a', 'bellville-campus', 'weekday', '15:50', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-a', 'student-junction', 'weekday', '15:55', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-a', 'belpark', 'weekday', '16:00', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-a', 'cape-suites', 'weekday', '16:05', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-a', 'bellville-campus', 'weekday', '16:10', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-a', 'student-junction', 'weekday', '16:15', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-a', 'belpark', 'weekday', '16:20', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-a', 'cape-suites', 'weekday', '16:25', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-a', 'bellville-campus', 'weekday', '16:30', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-a', 'student-junction', 'weekday', '16:35', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-a', 'belpark', 'weekday', '16:40', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-a', 'cape-suites', 'weekday', '16:45', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-a', 'bellville-campus', 'weekday', '16:50', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-a', 'student-junction', 'weekday', '16:55', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-a', 'belpark', 'weekday', '17:00', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-a', 'cape-suites', 'weekday', '17:05', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-a', 'bellville-campus', 'weekday', '17:10', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-a', 'student-junction', 'weekday', '17:15', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-a', 'belpark', 'weekday', '17:20', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-a', 'cape-suites', 'weekday', '17:25', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-a', 'bellville-campus', 'weekday', '17:30', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-a', 'student-junction', 'weekday', '17:35', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-a', 'belpark', 'weekday', '17:40', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-a', 'cape-suites', 'weekday', '17:45', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-a', 'bellville-campus', 'weekday', '17:50', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-a', 'student-junction', 'weekday', '17:55', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-a', 'belpark', 'weekday', '18:00', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-a', 'cape-suites', 'weekday', '18:05', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-a', 'bellville-campus', 'weekday', '18:10', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-a', 'student-junction', 'weekday', '18:15', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-a', 'belpark', 'weekday', '18:20', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-a', 'cape-suites', 'weekday', '18:25', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-a', 'bellville-campus', 'weekday', '18:50', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-a', 'student-junction', 'weekday', '18:55', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-a', 'belpark', 'weekday', '19:00', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-a', 'cape-suites', 'weekday', '19:05', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-a', 'bellville-campus', 'weekday', '19:30', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-a', 'student-junction', 'weekday', '19:35', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-a', 'belpark', 'weekday', '19:40', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-a', 'cape-suites', 'weekday', '19:45', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-a', 'bellville-campus', 'weekday', '20:10', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-a', 'student-junction', 'weekday', '20:15', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-a', 'belpark', 'weekday', '20:20', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-a', 'cape-suites', 'weekday', '20:25', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-a', 'bellville-campus', 'weekday', '20:50', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-a', 'student-junction', 'weekday', '20:55', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-a', 'belpark', 'weekday', '21:00', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-a', 'cape-suites', 'weekday', '21:05', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-a', 'bellville-campus', 'weekday', '21:30', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-a', 'student-junction', 'weekday', '21:35', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-a', 'belpark', 'weekday', '21:40', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-a', 'cape-suites', 'weekday', '21:45', true, 'PLACEHOLDER - generated, not an official timetable')
on conflict (route_id, stop_id, day_type, departure_time) do nothing;
insert into public.route_stops values ('route-b', 'bellville-campus', 1, 0);
insert into public.route_stops values ('route-b', 'district-six-campus', 2, 35);
insert into public.timetable (route_id, stop_id, day_type, departure_time, is_placeholder, source) values
  ('route-b', 'bellville-campus', 'weekday', '06:30', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-b', 'district-six-campus', 'weekday', '07:05', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-b', 'bellville-campus', 'weekday', '06:50', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-b', 'district-six-campus', 'weekday', '07:25', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-b', 'bellville-campus', 'weekday', '07:10', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-b', 'district-six-campus', 'weekday', '07:45', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-b', 'bellville-campus', 'weekday', '07:30', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-b', 'district-six-campus', 'weekday', '08:05', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-b', 'bellville-campus', 'weekday', '07:50', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-b', 'district-six-campus', 'weekday', '08:25', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-b', 'bellville-campus', 'weekday', '08:10', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-b', 'district-six-campus', 'weekday', '08:45', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-b', 'bellville-campus', 'weekday', '08:30', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-b', 'district-six-campus', 'weekday', '09:05', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-b', 'bellville-campus', 'weekday', '08:50', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-b', 'district-six-campus', 'weekday', '09:25', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-b', 'bellville-campus', 'weekday', '09:10', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-b', 'district-six-campus', 'weekday', '09:45', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-b', 'bellville-campus', 'weekday', '09:50', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-b', 'district-six-campus', 'weekday', '10:25', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-b', 'bellville-campus', 'weekday', '10:30', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-b', 'district-six-campus', 'weekday', '11:05', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-b', 'bellville-campus', 'weekday', '11:10', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-b', 'district-six-campus', 'weekday', '11:45', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-b', 'bellville-campus', 'weekday', '11:50', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-b', 'district-six-campus', 'weekday', '12:25', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-b', 'bellville-campus', 'weekday', '12:30', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-b', 'district-six-campus', 'weekday', '13:05', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-b', 'bellville-campus', 'weekday', '13:10', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-b', 'district-six-campus', 'weekday', '13:45', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-b', 'bellville-campus', 'weekday', '13:50', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-b', 'district-six-campus', 'weekday', '14:25', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-b', 'bellville-campus', 'weekday', '14:30', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-b', 'district-six-campus', 'weekday', '15:05', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-b', 'bellville-campus', 'weekday', '15:10', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-b', 'district-six-campus', 'weekday', '15:45', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-b', 'bellville-campus', 'weekday', '15:30', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-b', 'district-six-campus', 'weekday', '16:05', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-b', 'bellville-campus', 'weekday', '15:50', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-b', 'district-six-campus', 'weekday', '16:25', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-b', 'bellville-campus', 'weekday', '16:10', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-b', 'district-six-campus', 'weekday', '16:45', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-b', 'bellville-campus', 'weekday', '16:30', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-b', 'district-six-campus', 'weekday', '17:05', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-b', 'bellville-campus', 'weekday', '16:50', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-b', 'district-six-campus', 'weekday', '17:25', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-b', 'bellville-campus', 'weekday', '17:10', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-b', 'district-six-campus', 'weekday', '17:45', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-b', 'bellville-campus', 'weekday', '17:30', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-b', 'district-six-campus', 'weekday', '18:05', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-b', 'bellville-campus', 'weekday', '17:50', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-b', 'district-six-campus', 'weekday', '18:25', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-b', 'bellville-campus', 'weekday', '18:10', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-b', 'district-six-campus', 'weekday', '18:45', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-b', 'bellville-campus', 'weekday', '18:50', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-b', 'district-six-campus', 'weekday', '19:25', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-b', 'bellville-campus', 'weekday', '19:30', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-b', 'district-six-campus', 'weekday', '20:05', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-b', 'bellville-campus', 'weekday', '20:10', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-b', 'district-six-campus', 'weekday', '20:45', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-b', 'bellville-campus', 'weekday', '20:50', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-b', 'district-six-campus', 'weekday', '21:25', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-b', 'bellville-campus', 'weekday', '21:30', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-b', 'district-six-campus', 'weekday', '22:05', true, 'PLACEHOLDER - generated, not an official timetable')
on conflict (route_id, stop_id, day_type, departure_time) do nothing;
insert into public.route_stops values ('route-c', 'wellington-campus', 1, 0);
insert into public.timetable (route_id, stop_id, day_type, departure_time, is_placeholder, source) values
  ('route-c', 'wellington-campus', 'weekday', '06:30', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-c', 'wellington-campus', 'weekday', '06:50', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-c', 'wellington-campus', 'weekday', '07:10', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-c', 'wellington-campus', 'weekday', '07:30', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-c', 'wellington-campus', 'weekday', '07:50', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-c', 'wellington-campus', 'weekday', '08:10', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-c', 'wellington-campus', 'weekday', '08:30', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-c', 'wellington-campus', 'weekday', '08:50', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-c', 'wellington-campus', 'weekday', '09:10', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-c', 'wellington-campus', 'weekday', '09:50', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-c', 'wellington-campus', 'weekday', '10:30', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-c', 'wellington-campus', 'weekday', '11:10', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-c', 'wellington-campus', 'weekday', '11:50', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-c', 'wellington-campus', 'weekday', '12:30', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-c', 'wellington-campus', 'weekday', '13:10', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-c', 'wellington-campus', 'weekday', '13:50', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-c', 'wellington-campus', 'weekday', '14:30', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-c', 'wellington-campus', 'weekday', '15:10', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-c', 'wellington-campus', 'weekday', '15:30', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-c', 'wellington-campus', 'weekday', '15:50', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-c', 'wellington-campus', 'weekday', '16:10', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-c', 'wellington-campus', 'weekday', '16:30', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-c', 'wellington-campus', 'weekday', '16:50', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-c', 'wellington-campus', 'weekday', '17:10', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-c', 'wellington-campus', 'weekday', '17:30', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-c', 'wellington-campus', 'weekday', '17:50', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-c', 'wellington-campus', 'weekday', '18:10', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-c', 'wellington-campus', 'weekday', '18:50', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-c', 'wellington-campus', 'weekday', '19:30', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-c', 'wellington-campus', 'weekday', '20:10', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-c', 'wellington-campus', 'weekday', '20:50', true, 'PLACEHOLDER - generated, not an official timetable'),
  ('route-c', 'wellington-campus', 'weekday', '21:30', true, 'PLACEHOLDER - generated, not an official timetable')
on conflict (route_id, stop_id, day_type, departure_time) do nothing;

commit;

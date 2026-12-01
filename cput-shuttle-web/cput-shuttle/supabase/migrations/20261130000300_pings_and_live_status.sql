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

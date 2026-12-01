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

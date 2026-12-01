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

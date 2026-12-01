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

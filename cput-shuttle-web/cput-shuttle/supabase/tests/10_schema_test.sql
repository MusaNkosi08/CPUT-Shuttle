-- Behavioural tests for migrations 0100-0500.
-- Run: supabase/tests/run_local.sh   (plain Postgres 15+)
-- Each block raises on failure; the script stops at the first error.
\set ON_ERROR_STOP on
\set QUIET on

-- Test fixtures (coordinates here are made-up test values, not seed data).
insert into auth.users (id) values
  ('00000000-0000-0000-0000-00000000000a'),  -- student A
  ('00000000-0000-0000-0000-00000000000b'),  -- student B
  ('00000000-0000-0000-0000-0000000000ad'),  -- admin
  ('00000000-0000-0000-0000-0000000000d1');  -- driver

insert into routes (id, name) values ('t-route', 'Test route'), ('t-idle', 'Idle route');
insert into stops (id, name, lat, lng) values
  ('t-s1', 'Test stop 1', -33.930, 18.640),
  ('t-s2', 'Test stop 2', -33.940, 18.650),
  ('t-s3', 'No coords stop', null, null);
insert into route_stops values ('t-route', 't-s1', 1, 0), ('t-route', 't-s2', 2, 6), ('t-route', 't-s3', 3, 9);
insert into route_stops values ('t-idle', 't-s1', 1, 0);

\echo '1. stops.route_ids is maintained by trigger'
do $$ begin
  assert (select route_ids from stops where id = 't-s1') = array['t-idle', 't-route'], 'route_ids not synced';
end $$;

\echo '2. swapped lat/lng is rejected'
do $$ begin
  begin
    insert into stops (id, name, lat, lng) values ('bad', 'Swapped', 18.64, -33.93);
    raise exception 'swapped coords accepted';
  exception when check_violation then null;
  end;
end $$;

\echo '3. route order check (deferred) rejects backwards minutes'
do $$ begin
  begin
    insert into route_stops values ('t-idle', 't-s2', 2, 0), ('t-idle', 't-s3', 3, 0);
    update route_stops set est_minutes_from_start = 99 where route_id = 't-idle' and sequence = 1;
    set constraints all immediate;
    raise exception 'backwards minutes accepted';
  exception when raise_exception then
    if sqlerrm not like '%breaks route order%' then raise; end if;
  end;
end $$;

\echo '4. timetable rejects stop not on route; defaults to placeholder'
insert into timetable (route_id, stop_id, day_type, departure_time) values ('t-route', 't-s1', 'weekday', '23:59');
do $$ begin
  assert (select is_placeholder and source like 'PLACEHOLDER%' from timetable limit 1), 'not marked placeholder';
  begin
    insert into timetable (route_id, stop_id, day_type, departure_time) values ('t-idle', 't-s2', 'weekday', '07:00');
    raise exception 'off-route stop accepted';
  exception when raise_exception then
    if sqlerrm not like '%is not on route%' then raise; end if;
  end;
end $$;

\echo '5. day_type_for handles weekend and holidays'
insert into public_holidays values ('2026-12-16', 'Day of Reconciliation');
do $$ begin
  assert day_type_for('2026-12-16') = 'holiday';
  assert day_type_for('2026-12-12') = 'sat';
  assert day_type_for('2026-12-13') = 'sun';
  assert day_type_for('2026-12-14') = 'weekday';
end $$;

-- ===== As anonymous (not signed in) =====
\echo '6. anon can read network data, cannot write anything'
set role anon;
set request.jwt.claims = '{"role":"anon"}';
do $$ begin
  assert (select count(*) from routes) = 2;
  assert (select count(*) from latest_ping_per_route) = 2;
  begin
    insert into routes (id, name) values ('x', 'x');
    raise exception 'anon wrote routes';
  exception when insufficient_privilege then null;
  end;
end $$;
reset role;

-- ===== As student A =====
\echo '7. student cannot write timetable/alerts/routes'
set role authenticated;
set request.jwt.claims = '{"sub":"00000000-0000-0000-0000-00000000000a","role":"authenticated"}';
do $$ begin
  begin
    insert into service_alerts (message) values ('fake');
    raise exception 'student wrote alert';
  exception when insufficient_privilege then null;  -- RLS violation is 42501
  end;
  update timetable set departure_time = '00:00';
  assert (select count(*) from timetable where departure_time = '00:00') = 0, 'student updated timetable';
end $$;

\echo '8. student cannot post as driver or as someone else'
do $$ begin
  begin
    insert into shuttle_pings (route_id, stop_id, event, reporter_type, reported_at, source_device_hash)
    values ('t-route', 't-s1', 'position', 'driver', now(), repeat('a', 64));
    raise exception 'student posted driver ping';
  exception when insufficient_privilege then null;
  end;
  begin
    insert into shuttle_pings (route_id, stop_id, event, reporter_type, reported_at, source_device_hash, reporter_user_id)
    values ('t-route', 't-s1', 'on_board', 'student', now(), repeat('a', 64), '00000000-0000-0000-0000-00000000000b');
    raise exception 'student posted as another user';
  exception when insufficient_privilege then null;
  end;
end $$;

\echo '9. raw device id is rejected; hashed id accepted; stop coords used when no GPS'
do $$ begin
  begin
    insert into shuttle_pings (route_id, stop_id, event, reporter_type, reported_at, source_device_hash)
    values ('t-route', 't-s1', 'on_board', 'student', now(), 'a1b2c3d4e5f60718');
    raise exception 'raw id accepted';
  exception when check_violation then null;
  end;
end $$;
insert into shuttle_pings (route_id, stop_id, event, reporter_type, reported_at, source_device_hash)
values ('t-route', 't-s1', 'on_board', 'student', now() - interval '4 minutes', repeat('a', 64));

\echo '10. student cannot read who sent pings'
do $$ begin
  assert (select location_source from shuttle_pings limit 1) = 'stop_coords';
  begin
    perform source_device_hash from shuttle_pings;
    raise exception 'hash readable';
  exception when insufficient_privilege then null;
  end;
end $$;

\echo '11. rate limit: second report within 60 s fails with PT429'
do $$
declare code text; hint text;
begin
  insert into shuttle_pings (route_id, stop_id, event, reporter_type, reported_at, source_device_hash)
  values ('t-route', 't-s2', 'departed', 'student', now(), repeat('a', 64));
  raise exception 'rate limit not enforced';
exception when others then
  get stacked diagnostics code = returned_sqlstate, hint = pg_exception_hint;
  assert code = 'PT429', 'wrong code ' || code || ' ' || sqlerrm;
  assert hint::int between 1 and 60, 'bad retry hint ' || hint;
end $$;

\echo '12. rate limit also applies when the same user changes device hash'
do $$
declare code text;
begin
  insert into shuttle_pings (route_id, stop_id, event, reporter_type, reported_at, source_device_hash)
  values ('t-route', 't-s2', 'departed', 'student', now(), repeat('c', 64));
  raise exception 'hash rotation bypassed limit';
exception when others then
  get stacked diagnostics code = returned_sqlstate;
  assert code = 'PT429', 'wrong code ' || code || ' ' || sqlerrm;
end $$;

\echo '13. stop with no coords and no GPS is rejected (no invented location)'
set request.jwt.claims = '{"sub":"00000000-0000-0000-0000-00000000000b","role":"authenticated"}';
do $$ begin
  begin
    insert into shuttle_pings (route_id, stop_id, event, reporter_type, reported_at, source_device_hash)
    values ('t-route', 't-s3', 'on_board', 'student', now(), repeat('b', 64));
    raise exception 'ping with no location accepted';
  exception when invalid_parameter_value then null;
  end;
end $$;

\echo '14. student B second report (different stop) for corroboration'
insert into shuttle_pings (route_id, stop_id, event, reporter_type, lat, lng, reported_at, source_device_hash)
values ('t-route', 't-s2', 'departed', 'student', -33.9405, 18.6502, now() - interval '2 minutes', repeat('b', 64));

\echo '15. clients cannot run the worker or write the cache'
do $$ begin
  begin
    perform refresh_route_live_status();
    raise exception 'student ran worker';
  exception when insufficient_privilege then null;
  end;
  begin
    insert into route_live_status (route_id, lat, lng, reported_at, reporter_type, location_source,
                                   last_event, confidence, avg_speed_kmh, speed_source)
    values ('t-idle', -33.9, 18.6, now(), 'official_gps', 'vehicle_gps', 'position', 'official', 30, 'measured');
    raise exception 'student wrote cache';
  exception when insufficient_privilege then null;
  end;
end $$;

\echo '16. user_settings: own row only'
insert into user_settings (home_stop_id, notify_enabled) values ('t-s2', true);
set request.jwt.claims = '{"sub":"00000000-0000-0000-0000-00000000000a","role":"authenticated"}';
do $$ begin
  assert (select count(*) from user_settings) = 0, 'saw another user''s settings';
end $$;
reset role;

-- ===== Worker (service role) =====
\echo '17. worker builds cache: corroborated, measured speed'
set role service_role;
do $$
declare n int;
begin
  n := refresh_route_live_status();
  assert n = 1, 'expected 1 route updated, got ' || n;
  assert (select confidence from route_live_status where route_id = 't-route') = 'corroborated';
  assert (select last_stop_id from route_live_status where route_id = 't-route') = 't-s2';
  assert (select speed_source from route_live_status where route_id = 't-route') = 'measured',
         'speed ' || (select avg_speed_kmh from route_live_status where route_id = 't-route');
end $$;
reset role;

\echo '18. view: live route has position, idle route says no_data with NULL position'
set role anon;
do $$ begin
  assert (select status from latest_ping_per_route where route_id = 't-route') = 'live';
  assert (select lat is not null from latest_ping_per_route where route_id = 't-route');
  assert (select status from latest_ping_per_route where route_id = 't-idle') = 'no_data';
  assert (select lat is null and avg_speed_kmh is null from latest_ping_per_route where route_id = 't-idle');
end $$;
reset role;

\echo '19. stale cache (>10 min) flips to no_data and hides position'
update route_live_status set reported_at = now() - interval '11 minutes' where route_id = 't-route';
set role anon;
do $$ begin
  assert (select status from latest_ping_per_route where route_id = 't-route') = 'no_data';
  assert (select lat is null and confidence is null from latest_ping_per_route where route_id = 't-route');
  assert (select seconds_since_report >= 660 from latest_ping_per_route where route_id = 't-route');
end $$;
reset role;

\echo '20. worker never overwrites a newer cached fix with an older ping'
update route_live_status set reported_at = now() + interval '30 seconds' where route_id = 't-route';
set role service_role;
do $$ begin
  perform refresh_route_live_status();
  assert (select reported_at > now() from route_live_status where route_id = 't-route');
end $$;
reset role;

\echo '21. pings are append-only'
do $$ begin
  begin
    update shuttle_pings set lat = -33.95;
    raise exception 'ping edited';
  exception when raise_exception then
    if sqlerrm not like '%append-only%' then raise; end if;
  end;
end $$;

\echo '22. admin can write alerts and timetable; active view filters by window'
set role authenticated;
set request.jwt.claims = '{"sub":"00000000-0000-0000-0000-0000000000ad","role":"authenticated","app_metadata":{"role":"admin"}}';
insert into service_alerts (message, severity) values ('Route B delayed by roadworks', 'warning');
insert into service_alerts (message, starts_at, ends_at) values ('Old alert', now() - interval '2 days', now() - interval '1 day');
insert into timetable (route_id, stop_id, day_type, departure_time) values ('t-route', 't-s2', 'sat', '09:00');
do $$ begin
  assert (select count(*) from active_service_alerts) = 1;
  assert (select created_by from service_alerts where message like 'Route B%') = '00000000-0000-0000-0000-0000000000ad';
end $$;

\echo '23. driver can post driver pings, limited to 1 per 10 s'
set request.jwt.claims = '{"sub":"00000000-0000-0000-0000-0000000000d1","role":"authenticated","app_metadata":{"role":"driver"}}';
insert into shuttle_pings (route_id, event, reporter_type, lat, lng, reported_at, source_device_hash)
values ('t-idle', 'position', 'driver', -33.931, 18.641, now(), repeat('d', 64));
do $$
declare code text;
begin
  insert into shuttle_pings (route_id, event, reporter_type, lat, lng, reported_at, source_device_hash)
  values ('t-idle', 'position', 'driver', -33.932, 18.642, now(), repeat('d', 64));
  raise exception 'driver limit not enforced';
exception when others then
  get stacked diagnostics code = returned_sqlstate;
  assert code = 'PT429', 'wrong code ' || code || ' ' || sqlerrm;
end $$;
reset role;

\echo '23b. clients cannot set location_source themselves'
set role authenticated;
set request.jwt.claims = '{"sub":"00000000-0000-0000-0000-00000000000b","role":"authenticated"}';
do $$ begin
  begin
    insert into shuttle_pings (route_id, stop_id, event, reporter_type, reported_at, source_device_hash, location_source)
    values ('t-route', 't-s1', 'on_board', 'student', now(), repeat('e', 64), 'vehicle_gps');
    raise exception 'client set location_source';
  exception when insufficient_privilege then null;
  end;
end $$;
reset role;

\echo '24. upcoming_departures returns only today''s day type, from now on'
do $$ begin
  assert (select count(*) from upcoming_departures('t-route')) <= 1;
  assert not exists (select 1 from upcoming_departures('t-route') where departure_time < local_now()::time);
end $$;

\echo 'ALL TESTS PASSED'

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

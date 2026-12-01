import type { RouteStatus } from './types';

export const FRESHNESS_MS = 10 * 60 * 1000;
export const DEFAULT_SPEED_KMH = 25;
export const MIN_ETA = 1;
export const MAX_ETA = 15;

export type EtaResult =
  | { kind: 'estimate'; minutes: number; capped: boolean; lastSeenMs: number }
  | { kind: 'unknown'; reason: 'no_report' | 'stale' | 'stop_has_no_coords'; lastSeenMs: number | null };

export function haversineKm(lat1: number, lng1: number, lat2: number, lng2: number): number {
  const rad = (d: number) => (d * Math.PI) / 180;
  const dLat = rad(lat2 - lat1);
  const dLng = rad(lng2 - lng1);
  const h = Math.sin(dLat / 2) ** 2 + Math.cos(rad(lat1)) * Math.cos(rad(lat2)) * Math.sin(dLng / 2) ** 2;
  return 2 * 6371.0088 * Math.asin(Math.sqrt(h));
}

/**
 * Is this status live right now, by the device clock?
 * A cached "live" row from an hour ago must not show as live, so we never
 * trust the server's status field alone.
 */
export function isLive(s: RouteStatus | undefined, now: number): boolean {
  if (!s || s.status !== 'live' || !s.last_reported_at || s.lat == null || s.lng == null) return false;
  return now - Date.parse(s.last_reported_at) <= FRESHNESS_MS;
}

export function lastSeenMs(s: RouteStatus | undefined, now: number): number | null {
  return s?.last_reported_at ? Math.max(0, now - Date.parse(s.last_reported_at)) : null;
}

/**
 * haversine(last ping -> stop) / recent average speed, clamped to [1, 15] minutes.
 * No fresh ping => unknown. There is no code path that guesses.
 */
export function estimateEta(
  s: RouteStatus | undefined,
  stop: { lat: number | null; lng: number | null } | undefined,
  now: number,
): EtaResult {
  const seen = lastSeenMs(s, now);
  if (!s || seen == null) return { kind: 'unknown', reason: 'no_report', lastSeenMs: null };
  if (!isLive(s, now)) return { kind: 'unknown', reason: 'stale', lastSeenMs: seen };
  if (!stop || stop.lat == null || stop.lng == null)
    return { kind: 'unknown', reason: 'stop_has_no_coords', lastSeenMs: seen };

  const speed = s.avg_speed_kmh && s.avg_speed_kmh > 0 ? s.avg_speed_kmh : DEFAULT_SPEED_KMH;
  const raw = Math.ceil((haversineKm(s.lat!, s.lng!, stop.lat, stop.lng) / speed) * 60);
  return {
    kind: 'estimate',
    minutes: Math.min(MAX_ETA, Math.max(MIN_ETA, raw)),
    capped: raw > MAX_ETA,
    lastSeenMs: seen,
  };
}

export function formatAgo(ms: number | null): string {
  if (ms == null) return 'never';
  const s = Math.floor(ms / 1000);
  if (s < 60) return `${s}s ago`;
  const m = Math.floor(s / 60);
  if (m < 60) return `${m} min ago`;
  const h = Math.floor(m / 60);
  if (h < 24) return `${h} h ago`;
  return `${Math.floor(h / 24)} d ago`;
}

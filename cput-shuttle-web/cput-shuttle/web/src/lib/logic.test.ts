import { describe, expect, it } from 'vitest';
import { sha256Fallback } from './device';
import { estimateEta, formatAgo, isLive } from './eta';
import { capeTownClock, upcomingDepartures } from './timetable';
import type { Departure, RouteStatus } from './types';

const now = Date.parse('2026-11-30T08:00:00Z'); // Monday 10:00 in Cape Town
const stop = { lat: -33.94, lng: 18.65 };

function status(agoMs: number, over: Partial<RouteStatus> = {}): RouteStatus {
  return {
    route_id: 'a', route_name: 'A', status: 'live', lat: -33.93, lng: 18.64,
    reporter_type: 'student', location_source: 'device_gps', last_stop_id: null, last_event: 'departed',
    confidence: 'single_report', avg_speed_kmh: 30, speed_source: 'measured', reporters_10m: 1,
    last_reported_at: new Date(now - agoMs).toISOString(), seconds_since_report: agoMs / 1000,
    worker_computed_at: null, ...over,
  };
}

describe('ETA', () => {
  it('fresh ping gives clamped estimate with last seen', () => {
    const r = estimateEta(status(40_000), stop, now);
    expect(r.kind).toBe('estimate');
    if (r.kind === 'estimate') {
      expect(r.minutes).toBeGreaterThanOrEqual(1);
      expect(r.minutes).toBeLessThanOrEqual(15);
      expect(r.lastSeenMs).toBe(40_000);
    }
  });
  it('older than 10 min is unknown, never an ETA', () => {
    expect(estimateEta(status(11 * 60_000), stop, now)).toMatchObject({ kind: 'unknown', reason: 'stale' });
  });
  it('cached row marked live by server still goes stale by device clock', () => {
    expect(isLive(status(30 * 60_000), now)).toBe(false);
  });
  it('server no_data is respected even if timestamp is recent', () => {
    expect(isLive(status(1000, { status: 'no_data', lat: null, lng: null }), now)).toBe(false);
  });
  it('far shuttle caps at 15 and flags it', () => {
    const r = estimateEta(status(5000, { lat: -33.64, lng: 19.0, avg_speed_kmh: 25 }), stop, now);
    expect(r).toMatchObject({ kind: 'estimate', minutes: 15, capped: true });
  });
  it('at the stop is at least 1 minute', () => {
    expect(estimateEta(status(0, { lat: stop.lat, lng: stop.lng }), stop, now)).toMatchObject({ minutes: 1 });
  });
  it('stop without coordinates is unknown', () => {
    expect(estimateEta(status(5000), { lat: null, lng: null }, now)).toMatchObject({ reason: 'stop_has_no_coords' });
  });
  it('no report at all', () => {
    expect(estimateEta(undefined, stop, now)).toMatchObject({ reason: 'no_report' });
    expect(formatAgo(42_000)).toBe('42s ago');
  });
});

describe('timetable', () => {
  const tt: Departure[] = [
    { route_id: 'a', stop_id: 's1', day_type: 'weekday', departure_time: '09:50:00', is_placeholder: true },
    { route_id: 'a', stop_id: 's1', day_type: 'weekday', departure_time: '10:10:00', is_placeholder: true },
    { route_id: 'a', stop_id: 's1', day_type: 'weekday', departure_time: '10:30:00', is_placeholder: true },
    { route_id: 'a', stop_id: 's1', day_type: 'sat', departure_time: '10:20:00', is_placeholder: true },
  ];
  it('uses Cape Town time regardless of device time zone', () => {
    expect(capeTownClock(now)).toEqual({ date: '2026-11-30', minutes: 600, isoDow: 1 });
  });
  it('returns remaining weekday departures in order', () => {
    const u = upcomingDepartures({ timetable: tt, holidays: [] }, { routeId: 'a', now });
    expect(u.map((d) => d.departure_time)).toEqual(['10:10:00', '10:30:00']);
    expect(u[0].minutesUntil).toBe(10);
  });
  it('holiday uses holiday day type (none seeded => nothing)', () => {
    expect(upcomingDepartures({ timetable: tt, holidays: ['2026-11-30'] }, { routeId: 'a', now })).toEqual([]);
  });
});

describe('sha256 fallback (for http:// on a phone)', () => {
  it('matches known vectors', () => {
    const enc = (s: string) => new TextEncoder().encode(s);
    expect(sha256Fallback(enc(''))).toBe('e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855');
    expect(sha256Fallback(enc('abc'))).toBe('ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad');
    expect(sha256Fallback(enc('a'.repeat(1000)))).toBe(
      '41edece42d63e8d9bf515a9ba6932e1c20cbc9f5a5d134645adb5db1b9737ea3',
    );
  });
});

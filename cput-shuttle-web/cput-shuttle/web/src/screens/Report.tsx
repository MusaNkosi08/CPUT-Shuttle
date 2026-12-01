import { useEffect, useState } from 'react';
import { useAppData } from '../hooks/useAppData';
import { dataSource } from '../lib/dataSource';
import { stopsForRoute } from '../lib/select';
import { RateLimitedError } from '../lib/sources/ShuttleDataSource';
import type { ReportEvent } from '../lib/types';

const COOLDOWN_KEY = 'cput-shuttle.report-cooldown-until';

function getPosition(): Promise<GeolocationPosition | null> {
  if (!('geolocation' in navigator)) return Promise.resolve(null);
  return new Promise((resolve) =>
    navigator.geolocation.getCurrentPosition(resolve, () => resolve(null), {
      enableHighAccuracy: true,
      timeout: 8000,
      maximumAge: 30_000,
    }),
  );
}

export function Report({ routeId: initialRoute }: { routeId?: string }) {
  const { network, settings, refresh, userId } = useAppData();
  const [chosenRoute, setRouteId] = useState(initialRoute ?? '');
  // Network may arrive after first render; fall back to the first route.
  const routeId = chosenRoute || network?.routes[0]?.id || '';
  const stops = network && routeId ? stopsForRoute(network, routeId) : [];
  const [stopId, setStopId] = useState('');
  const [useGps, setUseGps] = useState(true);
  const [busy, setBusy] = useState(false);
  const [message, setMessage] = useState<{ kind: 'ok' | 'err'; text: string } | null>(null);
  const [cooldownUntil, setCooldownUntil] = useState(() => Number(localStorage.getItem(COOLDOWN_KEY) ?? 0));
  const [, tick] = useState(0);

  useEffect(() => {
    if (!stops.some((s) => s.id === stopId)) {
      setStopId(stops.some((s) => s.id === settings.homeStopId) ? settings.homeStopId! : (stops[0]?.id ?? ''));
    }
  }, [routeId, stops, stopId, settings.homeStopId]);

  const remaining = Math.max(0, Math.ceil((cooldownUntil - Date.now()) / 1000));
  useEffect(() => {
    if (remaining <= 0) return;
    const t = setInterval(() => tick((n) => n + 1), 1000);
    return () => clearInterval(t);
  }, [remaining]);

  if (!network) return <div className="empty">Loading…</div>;

  const startCooldown = (seconds: number) => {
    const until = Date.now() + seconds * 1000;
    localStorage.setItem(COOLDOWN_KEY, String(until));
    setCooldownUntil(until);
  };

  async function send(event: ReportEvent) {
    setBusy(true);
    setMessage(null);
    const reportedAt = new Date();
    try {
      const pos = useGps ? await getPosition() : null;
      await dataSource.submitReport({
        routeId,
        stopId,
        event,
        reportedAt,
        lat: pos?.coords.latitude,
        lng: pos?.coords.longitude,
        accuracyM: pos?.coords.accuracy,
      });
      startCooldown(60);
      setMessage({
        kind: 'ok',
        text: `Thanks! Other students will see it within about 30 seconds.${useGps && !pos ? ' (No GPS fix, so the stop pin was used.)' : ''}`,
      });
      setTimeout(() => void refresh(), 31_000);
    } catch (e) {
      if (e instanceof RateLimitedError) {
        startCooldown(e.retryAfterSeconds);
        setMessage({ kind: 'err', text: `You reported recently. You can report again in ${e.retryAfterSeconds}s.` });
      } else {
        const msg = (e as { message?: string }).message ?? '';
        setMessage({
          kind: 'err',
          text: msg.includes('no location')
            ? 'This stop has no map pin yet. Turn on "Use my location" and try again.'
            : msg.includes('Western Cape') || msg.includes('pings_in_western_cape')
              ? 'Your location looks outside the CPUT area, so the report was not saved.'
              : !navigator.onLine
                ? "You're offline. Reports need a connection."
                : `Couldn't send: ${msg || 'unknown error'}`,
        });
      }
    } finally {
      setBusy(false);
    }
  }

  const disabled = busy || remaining > 0 || !stopId || !userId || !dataSource.acceptsReports;
  const stop = stops.find((s) => s.id === stopId);

  return (
    <div className="stack">
      <h1>Report the shuttle</h1>
      <p className="muted">One tap helps everyone waiting. Reports are anonymous.</p>

      <section className="card">
        <label className="field">
          <span>Route</span>
          <select value={routeId} onChange={(e) => setRouteId(e.target.value)}>
            {network.routes.map((r) => (
              <option key={r.id} value={r.id}>{r.name}</option>
            ))}
          </select>
        </label>
        <label className="field">
          <span>Stop</span>
          <select value={stopId} onChange={(e) => setStopId(e.target.value)}>
            {stops.map((s) => (
              <option key={s.id + s.sequence} value={s.id}>{s.name}</option>
            ))}
          </select>
        </label>
        <label className="check">
          <input type="checkbox" checked={useGps} onChange={(e) => setUseGps(e.target.checked)} />
          <span>Use my location (more accurate)</span>
        </label>
      </section>

      <button className="btn btn-primary btn-big" disabled={disabled} onClick={() => send('on_board')}>
        I'm on the shuttle at {stop?.name ?? '…'}
      </button>
      <button className="btn btn-outline btn-big" disabled={disabled} onClick={() => send('departed')}>
        Shuttle just left {stop?.name ?? '…'}
      </button>

      {remaining > 0 && <p className="muted center">Next report available in {remaining}s</p>}
      {!userId && <p className="muted center">Connecting… reporting needs a connection.</p>}
      {message && <p className={`toast toast-${message.kind}`} role="status">{message.text}</p>}
    </div>
  );
}

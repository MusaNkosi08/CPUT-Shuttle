import L from 'leaflet';
import 'leaflet/dist/leaflet.css';
import { useMemo, useState } from 'react';
import { CircleMarker, MapContainer, Marker, Polyline, Popup, TileLayer } from 'react-leaflet';
import { EtaLine } from '../components/EtaLine';
import { StatusBadge, confidenceLabel } from '../components/StatusBadge';
import { go } from '../hooks/useHashRoute';
import { useAppData } from '../hooks/useAppData';
import { formatAgo, isLive, lastSeenMs } from '../lib/eta';
import { stopName, stopsForRoute } from '../lib/select';
import { hhmm, upcomingDepartures } from '../lib/timetable';

// Bellville campus area; used only to centre the map when no stop has a pin yet.
const FALLBACK_CENTRE: [number, number] = [-33.93, 18.64];

const shuttleIcon = L.divIcon({
  className: 'shuttle-marker',
  html: '<div class="shuttle-dot"><svg viewBox="0 0 24 24" width="18" height="18"><path fill="#fff" d="M6 4h12a2 2 0 0 1 2 2v10a2 2 0 0 1-1 1.7V20a1 1 0 0 1-1 1h-1a1 1 0 0 1-1-1v-1H8v1a1 1 0 0 1-1 1H6a1 1 0 0 1-1-1v-2.3A2 2 0 0 1 4 16V6a2 2 0 0 1 2-2Zm0 3v5h12V7H6Zm1.5 7a1.5 1.5 0 1 0 0 3 1.5 1.5 0 0 0 0-3Zm9 0a1.5 1.5 0 1 0 0 3 1.5 1.5 0 0 0 0-3Z"/></svg></div>',
  iconSize: [34, 34],
  iconAnchor: [17, 17],
});

export function RouteDetail({ routeId }: { routeId: string }) {
  const { network, statuses, now, settings } = useAppData();
  const stops = useMemo(() => (network ? stopsForRoute(network, routeId) : []), [network, routeId]);
  const [chosenStop, setStopId] = useState<string | undefined>();
  // Data may load after first render (deep link, cold start), so derive the default.
  const stopId =
    chosenStop && stops.some((s) => s.id === chosenStop)
      ? chosenStop
      : stops.some((s) => s.id === settings.homeStopId)
        ? settings.homeStopId!
        : stops[0]?.id;

  if (!network) return <div className="empty">Loading…</div>;
  const route = network.routes.find((r) => r.id === routeId);
  if (!route) return <div className="empty">Route not found.</div>;

  const status = statuses.find((s) => s.route_id === routeId);
  const live = isLive(status, now);
  const pinned = stops.filter((s) => s.lat != null && s.lng != null);
  const missingPins = stops.length - pinned.length;
  const selected = stops.find((s) => s.id === stopId);
  const departures = upcomingDepartures(network, { routeId, stopId, now, limit: 30 });
  // Fit every pinned stop plus the shuttle (when live) into view.
  const points: [number, number][] = pinned.map((s) => [s.lat!, s.lng!]);
  if (live) points.push([status!.lat!, status!.lng!]);
  const bounds = points.length > 1 ? L.latLngBounds(points).pad(0.15) : undefined;
  const centre: [number, number] = points[0] ?? FALLBACK_CENTRE;

  return (
    <div className="stack">
      <div className="detail-head">
        <h1>{route.name}</h1>
        <StatusBadge status={status} now={now} />
      </div>

      <div className="map-wrap">
        <MapContainer
          {...(bounds ? { bounds } : { center: centre, zoom: 14 })}
          scrollWheelZoom={false}
          className="map"
        >
          <TileLayer
            attribution='&copy; <a href="https://www.openstreetmap.org/copyright">OpenStreetMap</a> contributors'
            url="https://tile.openstreetmap.org/{z}/{x}/{y}.png"
          />
          {pinned.length > 1 && (
            <Polyline positions={pinned.map((s) => [s.lat!, s.lng!] as [number, number])} pathOptions={{ color: '#0067B1', weight: 4, opacity: 0.5, dashArray: '6 8' }} />
          )}
          {pinned.map((s) => (
            <CircleMarker
              key={s.id + s.sequence}
              center={[s.lat!, s.lng!]}
              radius={s.id === stopId ? 9 : 7}
              pathOptions={{ color: '#003B71', weight: 3, fillColor: s.id === stopId ? '#00A3E0' : '#fff', fillOpacity: 1 }}
              eventHandlers={{ click: () => setStopId(s.id) }}
            >
              <Popup>
                {s.name}
                {!s.coords_verified && <><br /><small>Pin not yet verified</small></>}
              </Popup>
            </CircleMarker>
          ))}
          {/* Only drawn when fresh. No fresh ping, no marker. */}
          {live && (
            <Marker position={[status!.lat!, status!.lng!]} icon={shuttleIcon}>
              <Popup>
                Last seen {formatAgo(lastSeenMs(status, now))}
                <br />
                {confidenceLabel(status!)}
                {status!.location_source === 'stop_coords' && <><br /><small>Position is the stop pin, not GPS</small></>}
              </Popup>
            </Marker>
          )}
        </MapContainer>
        {missingPins > 0 && (
          <p className="map-note">
            {missingPins} of {stops.length} stops have no map pin yet
          </p>
        )}
      </div>

      <section className="card">
        {live ? (
          <p>
            <strong>Last seen {formatAgo(lastSeenMs(status, now))}</strong>
            {status!.last_stop_id && (
              <> · {status!.last_event === 'departed' ? 'left' : 'at'} {stopName(network, status!.last_stop_id)}</>
            )}
            <br />
            <span className="muted small">{confidenceLabel(status!)}</span>
          </p>
        ) : (
          <p>
            <strong>No live data.</strong>{' '}
            <span className="muted">
              {status?.last_reported_at
                ? `Last report ${formatAgo(lastSeenMs(status, now))}.`
                : 'Nobody has reported this route yet.'}
            </span>
          </p>
        )}
        <EtaLine status={status} stop={selected} now={now} />
        <button className="btn btn-secondary" onClick={() => go(`/report/${routeId}`)}>
          I'm on this shuttle / it just left
        </button>
      </section>

      <section className="card">
        <label className="field">
          <span>Departures from</span>
          <select value={stopId} onChange={(e) => setStopId(e.target.value)}>
            {stops.map((s) => (
              <option key={s.id + s.sequence} value={s.id}>
                {s.name}
              </option>
            ))}
          </select>
        </label>
        {departures.length === 0 ? (
          <p className="muted">No more departures from this stop today.</p>
        ) : (
          <ul className="departures">
            {departures.map((d, i) => (
              <li key={d.departure_time + d.stop_id} className={i === 0 ? 'first' : undefined}>
                <span className="time">{hhmm(d.departure_time)}</span>
                <span className="muted">in {d.minutesUntil} min</span>
                {d.is_placeholder && <span className="chip">placeholder</span>}
              </li>
            ))}
          </ul>
        )}
      </section>
    </div>
  );
}

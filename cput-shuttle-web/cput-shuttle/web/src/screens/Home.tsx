import { EtaLine } from '../components/EtaLine';
import { StatusBadge } from '../components/StatusBadge';
import { go } from '../hooks/useHashRoute';
import { useAppData } from '../hooks/useAppData';
import { firstStopId, routeServesStop, stopName } from '../lib/select';
import { hhmm, todayDayType, upcomingDepartures } from '../lib/timetable';

const dayLabel = { weekday: 'weekday', sat: 'Saturday', sun: 'Sunday', holiday: 'public holiday' } as const;

export function Home() {
  const { network, statuses, alerts, now, settings, loading } = useAppData();

  if (!network) {
    return <div className="empty">{loading ? 'Loading routes…' : 'No route data yet. Connect once to download it.'}</div>;
  }

  const anyPlaceholder = network.timetable.some((d) => d.is_placeholder);
  const dayType = todayDayType(network, now);
  const homeStop = network.stops.find((s) => s.id === settings.homeStopId);

  return (
    <div className="stack">
      {alerts.length > 0 && (
        <button className={`alert-banner sev-${alerts[0].severity}`} onClick={() => go('/alerts')}>
          <span>{alerts[0].message}</span>
          {alerts.length > 1 && <span className="muted">+{alerts.length - 1} more</span>}
        </button>
      )}

      {anyPlaceholder && (
        <p className="placeholder-note">
          <strong>Placeholder timetable.</strong> Times are estimates until HG Services / CPUT confirm them.
        </p>
      )}

      {network.routes.map((route) => {
        const status = statuses.find((s) => s.route_id === route.id);
        const atHome = routeServesStop(network, route.id, settings.homeStopId);
        const stopId = atHome ? settings.homeStopId! : firstStopId(network, route.id);
        const next = stopId ? upcomingDepartures(network, { routeId: route.id, stopId, now, limit: 1 })[0] : undefined;

        return (
          <button key={route.id} className="card route-card" onClick={() => go(`/route/${route.id}`)}>
            <div className="route-card-top">
              <h2>{route.name}</h2>
              <StatusBadge status={status} now={now} />
            </div>
            {route.description && <p className="muted small">{route.description}</p>}
            <div className="next">
              {next ? (
                <>
                  <span className="next-time">{hhmm(next.departure_time)}</span>
                  <span>
                    from {stopName(network, stopId)}
                    <span className="muted"> · in {next.minutesUntil} min</span>
                  </span>
                </>
              ) : (
                <span className="muted">No more {dayLabel[dayType]} departures today</span>
              )}
            </div>
            {atHome && homeStop && <EtaLine status={status} stop={homeStop} now={now} />}
          </button>
        );
      })}
    </div>
  );
}

import { useAppData } from '../hooks/useAppData';

const fmt = new Intl.DateTimeFormat('en-ZA', {
  timeZone: 'Africa/Johannesburg',
  day: 'numeric',
  month: 'short',
  hour: '2-digit',
  minute: '2-digit',
});

export function Alerts() {
  const { alerts, network } = useAppData();
  return (
    <div className="stack">
      <h1>Service alerts</h1>
      {alerts.length === 0 ? (
        <p className="empty">No active alerts.</p>
      ) : (
        alerts.map((a) => (
          <article key={a.id} className={`card alert sev-${a.severity}`}>
            <p className="alert-meta">
              <span className="chip">{a.severity}</span>
              <span className="muted small">
                {a.route_id ? (network?.routes.find((r) => r.id === a.route_id)?.name ?? a.route_id) : 'All routes'}
                {' · '}from {fmt.format(new Date(a.starts_at))}
                {a.ends_at && <> until {fmt.format(new Date(a.ends_at))}</>}
              </span>
            </p>
            <p>{a.message}</p>
          </article>
        ))
      )}
    </div>
  );
}

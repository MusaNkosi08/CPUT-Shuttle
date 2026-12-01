import { estimateEta, formatAgo } from '../lib/eta';
import type { RouteStatus, Stop } from '../lib/types';

/** ETA to a stop with freshness always beside it. "Unknown" when there's no fresh ping. */
export function EtaLine({ status, stop, now }: { status: RouteStatus | undefined; stop: Stop | undefined; now: number }) {
  const eta = estimateEta(status, stop, now);
  if (eta.kind === 'estimate') {
    return (
      <p className="eta">
        <strong>~{eta.capped ? '15+' : eta.minutes} min</strong> to {stop?.name}
        <span className="muted"> · last seen {formatAgo(eta.lastSeenMs)}</span>
      </p>
    );
  }
  const why =
    eta.reason === 'stop_has_no_coords'
      ? `${stop?.name ?? 'This stop'} has no map pin yet`
      : eta.reason === 'stale'
        ? `last report ${formatAgo(eta.lastSeenMs)}`
        : 'no reports yet today';
  return (
    <p className="eta eta-unknown">
      <strong>ETA unknown</strong>
      <span className="muted"> · {why}</span>
    </p>
  );
}

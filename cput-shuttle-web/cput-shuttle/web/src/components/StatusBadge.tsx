import { formatAgo, isLive, lastSeenMs } from '../lib/eta';
import type { RouteStatus } from '../lib/types';

/** "Last seen 2 min ago" when fresh, "No reports" otherwise. Never "On time" without data. */
export function StatusBadge({ status, now }: { status: RouteStatus | undefined; now: number }) {
  const seen = lastSeenMs(status, now);
  if (isLive(status, now)) {
    const official = status!.reporter_type === 'official_gps' || status!.reporter_type === 'driver';
    return (
      <span className={`badge badge-live${official ? ' badge-official' : ''}`}>
        <span className="pulse" aria-hidden />
        Seen {formatAgo(seen)}
      </span>
    );
  }
  return (
    <span className="badge badge-unknown" title={seen != null ? `Last report ${formatAgo(seen)}` : 'No reports yet'}>
      No live data
    </span>
  );
}

export function confidenceLabel(s: RouteStatus): string {
  switch (s.confidence) {
    case 'official':
      return 'Official GPS';
    case 'driver':
      return 'Driver report';
    case 'corroborated':
      return `${s.reporters_10m} students reported`;
    default:
      return '1 student report';
  }
}

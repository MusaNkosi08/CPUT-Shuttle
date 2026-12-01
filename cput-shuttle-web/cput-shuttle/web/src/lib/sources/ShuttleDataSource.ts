import type { ReportEvent, RouteStatus } from '../types';

export interface ShuttleReport {
  routeId: string;
  stopId: string;
  event: ReportEvent;
  reportedAt: Date;
  /** Omitted when the student doesn't share location; the server then uses the stop pin. */
  lat?: number;
  lng?: number;
  accuracyM?: number;
}

export class RateLimitedError extends Error {
  constructor(public retryAfterSeconds: number) {
    super(`Rate limited, retry in ${retryAfterSeconds}s`);
  }
}

/**
 * The only thing the UI knows about live shuttle data.
 * Implementations: CrowdsourceSource (v0) and OfficialGpsSource (stub).
 * Every implementation serves from the cached `latest_ping_per_route` view,
 * never from a live feed, so the screens behave the same whatever is upstream.
 */
export interface ShuttleDataSource {
  readonly id: string;
  readonly label: string; // shown in the UI, e.g. "Reported by students"
  readonly acceptsReports: boolean;
  fetchLatestStatus(): Promise<RouteStatus[]>;
  /** Calls onChange when the server cache updates. Returns an unsubscribe function. */
  subscribe(onChange: () => void): () => void;
  /** Throws RateLimitedError, or Error if !acceptsReports. */
  submitReport(report: ShuttleReport): Promise<void>;
}

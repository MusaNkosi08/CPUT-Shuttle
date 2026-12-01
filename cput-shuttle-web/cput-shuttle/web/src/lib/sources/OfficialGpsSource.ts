import type { SupabaseClient } from '@supabase/supabase-js';
import type { RouteStatus } from '../types';
import type { ShuttleDataSource, ShuttleReport } from './ShuttleDataSource';

/**
 * STUB for when HG Services / CPUT provide vehicle GPS.
 *
 * The official feed is pulled server-side by the `ingest` Edge Function
 * (OfficialGpsSource in supabase/functions/_shared/ping_source.ts) and lands in
 * the same latest_ping_per_route view. So in the app this source reads exactly
 * what CrowdsourceSource reads; it differs in label and in whether students may
 * still report.
 *
 * To switch: change `dataSource` in src/lib/dataSource.ts. No screen changes.
 */
export class OfficialGpsSource implements ShuttleDataSource {
  readonly id = 'official_gps';
  readonly label = 'Official shuttle GPS';
  readonly acceptsReports = false;

  constructor(private db: SupabaseClient) {}

  fetchLatestStatus(): Promise<RouteStatus[]> {
    void this.db;
    return Promise.reject(new Error('OfficialGpsSource: no official feed yet (see README)'));
  }

  subscribe(): () => void {
    throw new Error('OfficialGpsSource: no official feed yet (see README)');
  }

  submitReport(_r: ShuttleReport): Promise<void> {
    return Promise.reject(new Error('The official source does not take student reports'));
  }
}

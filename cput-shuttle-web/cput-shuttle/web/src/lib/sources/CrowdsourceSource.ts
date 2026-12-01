import type { SupabaseClient } from '@supabase/supabase-js';
import { deviceHash } from '../device';
import type { RouteStatus } from '../types';
import { RateLimitedError, type ShuttleDataSource, type ShuttleReport } from './ShuttleDataSource';

/** v0: students report, the server worker aggregates every 30 s. */
export class CrowdsourceSource implements ShuttleDataSource {
  readonly id = 'crowdsource';
  readonly label = 'Reported by students';
  readonly acceptsReports = true;

  constructor(private db: SupabaseClient) {}

  async fetchLatestStatus(): Promise<RouteStatus[]> {
    const { data, error } = await this.db.from('latest_ping_per_route').select('*').order('route_name');
    if (error) throw error;
    return data as RouteStatus[];
  }

  subscribe(onChange: () => void): () => void {
    // Realtime can't stream a view, so watch the cache table and re-read the view.
    const channel = this.db
      .channel('route_live_status')
      .on('postgres_changes', { event: '*', schema: 'public', table: 'route_live_status' }, onChange)
      .subscribe();
    return () => {
      void this.db.removeChannel(channel);
    };
  }

  async submitReport(r: ShuttleReport): Promise<void> {
    const { data: session } = await this.db.auth.getSession();
    const uid = session.session?.user.id;
    if (!uid) throw new Error('Not connected yet. Try again when you have signal.');

    const { error } = await this.db.from('shuttle_pings').insert({
      route_id: r.routeId,
      stop_id: r.stopId,
      event: r.event,
      reporter_type: 'student',
      lat: r.lat ?? null,
      lng: r.lng ?? null,
      accuracy_m: r.accuracyM ?? null,
      reported_at: r.reportedAt.toISOString(),
      source_device_hash: await deviceHash(),
      reporter_user_id: uid,
    });
    if (!error) return;
    // DB trigger raises SQLSTATE PT429 -> PostgREST HTTP 429; hint = seconds to wait.
    if (error.code === 'PT429' || error.message === 'rate_limited') {
      throw new RateLimitedError(Number.parseInt(error.hint ?? '', 10) || 60);
    }
    throw error;
  }
}

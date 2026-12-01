// Server-side pluggable sources. The ingest worker asks every enabled source for
// new pings, writes them to shuttle_pings, then rebuilds route_live_status.
//
// Mirrors the app's ShuttleDataSource idea: adding the official feed means adding
// a source here, nothing else in the pipeline changes.

export type ReporterType = "driver" | "student" | "official_gps";
export type PingEvent = "on_board" | "departed" | "position";

export interface PingRow {
  route_id: string;
  stop_id?: string | null;
  event: PingEvent;
  reporter_type: ReporterType;
  lat: number;
  lng: number;
  location_source: "device_gps" | "stop_coords" | "vehicle_gps";
  accuracy_m?: number | null;
  reported_at: string; // ISO 8601, from the source, not from us
  source_device_hash: string; // sha256 hex
}

export interface PingSource {
  readonly name: string;
  /** False when the source is not configured. The worker skips it silently. */
  enabled(): boolean;
  /** Pings newer than the last fetch. Must never invent positions. */
  fetchNew(): Promise<PingRow[]>;
}

/**
 * Crowdsourced reports arrive straight from the app into shuttle_pings
 * (RLS + rate-limit trigger guard that path), so there is nothing to pull.
 * Kept as a source so the pipeline shape stays the same for every input.
 */
export class CrowdsourceSource implements PingSource {
  readonly name = "crowdsource";
  enabled() {
    return true;
  }
  fetchNew(): Promise<PingRow[]> {
    return Promise.resolve([]);
  }
}

/**
 * STUB: official vehicle GPS from HG Services / CPUT. Not implemented: no feed
 * exists yet. See README "Adding an official GPS source" for the contract.
 *
 * Expected env:
 *   OFFICIAL_GPS_URL      feed endpoint
 *   OFFICIAL_GPS_TOKEN    credential issued by the operator
 *   OFFICIAL_GPS_SALT     secret used to hash vehicle IDs
 *
 * Implementation notes for later:
 *   - map operator vehicle/route codes to our routes.id (a small lookup table)
 *   - reporter_type 'official_gps', location_source 'vehicle_gps', event 'position'
 *   - reported_at = the fix time from the device, never the fetch time
 *   - source_device_hash = sha256(OFFICIAL_GPS_SALT + vehicleId)
 *   - insert with the service role; the rate-limit trigger skips official_gps
 */
export class OfficialGpsSource implements PingSource {
  readonly name = "official_gps";
  enabled() {
    return Boolean(Deno.env.get("OFFICIAL_GPS_URL") && Deno.env.get("OFFICIAL_GPS_TOKEN"));
  }
  fetchNew(): Promise<PingRow[]> {
    throw new Error("OfficialGpsSource is not implemented yet");
  }
}

export const sources: PingSource[] = [new CrowdsourceSource(), new OfficialGpsSource()];

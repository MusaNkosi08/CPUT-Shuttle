export type DayType = 'weekday' | 'sat' | 'sun' | 'holiday';
export type ReporterType = 'driver' | 'student' | 'official_gps';
export type ReportEvent = 'on_board' | 'departed';

export interface Route {
  id: string;
  name: string;
  description: string | null;
  active: boolean;
}

export interface Stop {
  id: string;
  name: string;
  lat: number | null;
  lng: number | null;
  coords_verified: boolean;
  campus: string | null;
}

export interface RouteStop {
  route_id: string;
  stop_id: string;
  sequence: number;
  est_minutes_from_start: number;
}

export interface Departure {
  route_id: string;
  stop_id: string;
  day_type: DayType;
  departure_time: string; // "HH:MM:SS"
  is_placeholder: boolean;
}

export interface ServiceAlert {
  id: number;
  route_id: string | null;
  message: string;
  severity: 'info' | 'warning' | 'critical';
  starts_at: string;
  ends_at: string | null;
}

/** Row of the latest_ping_per_route view. */
export interface RouteStatus {
  route_id: string;
  route_name: string;
  status: 'live' | 'no_data';
  lat: number | null;
  lng: number | null;
  reporter_type: ReporterType | null;
  location_source: string | null;
  last_stop_id: string | null;
  last_event: string | null;
  confidence: 'single_report' | 'corroborated' | 'driver' | 'official' | null;
  avg_speed_kmh: number | null;
  speed_source: 'measured' | 'default' | null;
  reporters_10m: number;
  last_reported_at: string | null;
  seconds_since_report: number | null;
  worker_computed_at: string | null;
}

/** Everything static the app needs, cached for offline use. */
export interface Network {
  routes: Route[];
  stops: Stop[];
  routeStops: RouteStop[];
  timetable: Departure[];
  holidays: string[]; // "YYYY-MM-DD"
  fetchedAt: string;
}

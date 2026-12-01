import { readCache, writeCache } from './cache';
import { supabase } from './supabase';
import type { Network, ServiceAlert } from './types';

const NET_KEY = 'network.v1';
const ALERTS_KEY = 'alerts.v1';

export async function cachedNetwork(): Promise<Network | undefined> {
  return readCache<Network>(NET_KEY);
}

/** Routes, stops, timetable and holidays. Small enough to fetch whole and keep offline. */
export async function fetchNetwork(): Promise<Network> {
  const [routes, stops, routeStops, timetable, holidays] = await Promise.all([
    supabase.from('routes').select('id,name,description,active').eq('active', true).order('name'),
    supabase.from('stops').select('id,name,lat,lng,coords_verified,campus'),
    supabase.from('route_stops').select('route_id,stop_id,sequence,est_minutes_from_start').order('sequence'),
    supabase
      .from('timetable')
      .select('route_id,stop_id,day_type,departure_time,is_placeholder')
      .order('departure_time')
      .limit(5000),
    supabase.from('public_holidays').select('holiday_date'),
  ]);
  for (const r of [routes, stops, routeStops, timetable, holidays]) if (r.error) throw r.error;

  const net: Network = {
    routes: routes.data!,
    stops: stops.data!,
    routeStops: routeStops.data!,
    timetable: timetable.data!,
    holidays: holidays.data!.map((h) => h.holiday_date as string),
    fetchedAt: new Date().toISOString(),
  };
  await writeCache(NET_KEY, net);
  return net;
}

export async function cachedAlerts(): Promise<ServiceAlert[] | undefined> {
  return readCache<ServiceAlert[]>(ALERTS_KEY);
}

export async function fetchAlerts(): Promise<ServiceAlert[]> {
  const { data, error } = await supabase
    .from('active_service_alerts')
    .select('id,route_id,message,severity,starts_at,ends_at')
    .order('starts_at', { ascending: false });
  if (error) throw error;
  await writeCache(ALERTS_KEY, data);
  return data as ServiceAlert[];
}

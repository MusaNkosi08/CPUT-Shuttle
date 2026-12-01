import type { Network, Stop } from './types';

export function stopsForRoute(net: Network, routeId: string): (Stop & { sequence: number; est: number })[] {
  const byId = new Map(net.stops.map((s) => [s.id, s]));
  return net.routeStops
    .filter((rs) => rs.route_id === routeId)
    .sort((a, b) => a.sequence - b.sequence)
    .flatMap((rs) => {
      const s = byId.get(rs.stop_id);
      return s ? [{ ...s, sequence: rs.sequence, est: rs.est_minutes_from_start }] : [];
    });
}

export function firstStopId(net: Network, routeId: string): string | undefined {
  return stopsForRoute(net, routeId)[0]?.id;
}

export function routeServesStop(net: Network, routeId: string, stopId: string | null): boolean {
  return !!stopId && net.routeStops.some((rs) => rs.route_id === routeId && rs.stop_id === stopId);
}

export const stopName = (net: Network, id: string | null | undefined) =>
  net.stops.find((s) => s.id === id)?.name ?? 'Unknown stop';

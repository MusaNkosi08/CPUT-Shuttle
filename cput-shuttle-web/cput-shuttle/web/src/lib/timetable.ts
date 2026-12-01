import type { DayType, Departure, Network } from './types';

const TZ = 'Africa/Johannesburg';

/** Cape Town wall-clock date and time for an instant, independent of the phone's time zone. */
export function capeTownClock(now: number): { date: string; minutes: number; isoDow: number } {
  const parts = Object.fromEntries(
    new Intl.DateTimeFormat('en-ZA', {
      timeZone: TZ,
      year: 'numeric',
      month: '2-digit',
      day: '2-digit',
      hour: '2-digit',
      minute: '2-digit',
      hourCycle: 'h23',
      weekday: 'short',
    })
      .formatToParts(new Date(now))
      .map((p) => [p.type, p.value]),
  );
  const dowMap: Record<string, number> = { Mon: 1, Tue: 2, Wed: 3, Thu: 4, Fri: 5, Sat: 6, Sun: 7 };
  return {
    date: `${parts.year}-${parts.month}-${parts.day}`,
    minutes: Number(parts.hour) * 60 + Number(parts.minute),
    isoDow: dowMap[parts.weekday as string] ?? 1,
  };
}

export function dayTypeFor(date: string, isoDow: number, holidays: string[]): DayType {
  if (holidays.includes(date)) return 'holiday';
  if (isoDow === 6) return 'sat';
  if (isoDow === 7) return 'sun';
  return 'weekday';
}

export const toMinutes = (t: string) => {
  const [h, m] = t.split(':').map(Number);
  return h * 60 + m;
};

export const hhmm = (t: string) => t.slice(0, 5);

export interface UpcomingDeparture extends Departure {
  minutesUntil: number;
}

/** Remaining departures today, computed on the device from the cached timetable. */
export function upcomingDepartures(
  net: Pick<Network, 'timetable' | 'holidays'>,
  opts: { routeId: string; stopId?: string; now: number; limit?: number },
): UpcomingDeparture[] {
  const clock = capeTownClock(opts.now);
  const dt = dayTypeFor(clock.date, clock.isoDow, net.holidays);
  return net.timetable
    .filter(
      (d) =>
        d.route_id === opts.routeId &&
        d.day_type === dt &&
        (!opts.stopId || d.stop_id === opts.stopId) &&
        toMinutes(d.departure_time) >= clock.minutes,
    )
    .sort((a, b) => toMinutes(a.departure_time) - toMinutes(b.departure_time))
    .slice(0, opts.limit ?? 50)
    .map((d) => ({ ...d, minutesUntil: toMinutes(d.departure_time) - clock.minutes }));
}

export function todayDayType(net: Pick<Network, 'holidays'>, now: number): DayType {
  const c = capeTownClock(now);
  return dayTypeFor(c.date, c.isoDow, net.holidays);
}

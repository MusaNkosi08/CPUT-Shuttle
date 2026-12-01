import { createContext, useCallback, useContext, useEffect, useMemo, useState, type ReactNode } from 'react';
import { readCache, writeCache } from '../lib/cache';
import { dataSource } from '../lib/dataSource';
import { cachedAlerts, cachedNetwork, fetchAlerts, fetchNetwork } from '../lib/network';
import { ensureSession, supabase, supabaseConfigured } from '../lib/supabase';
import type { Network, RouteStatus, ServiceAlert } from '../lib/types';

const STATUS_KEY = 'status.v1';
const SETTINGS_KEY = 'cput-shuttle.settings';

export interface Settings {
  homeStopId: string | null;
  notify: boolean;
}

interface AppData {
  network: Network | null;
  statuses: RouteStatus[];
  statusFetchedAt: string | null;
  alerts: ServiceAlert[];
  /** true when the last refresh failed and we're showing saved data */
  offline: boolean;
  loading: boolean;
  configured: boolean;
  userId: string | null;
  now: number;
  settings: Settings;
  saveSettings(s: Settings): Promise<void>;
  refresh(): Promise<void>;
}

const Ctx = createContext<AppData | null>(null);

function loadSettings(): Settings {
  try {
    return { homeStopId: null, notify: false, ...JSON.parse(localStorage.getItem(SETTINGS_KEY) ?? '{}') };
  } catch {
    return { homeStopId: null, notify: false };
  }
}

export function AppDataProvider({ children }: { children: ReactNode }) {
  const [network, setNetwork] = useState<Network | null>(null);
  const [statuses, setStatuses] = useState<RouteStatus[]>([]);
  const [statusFetchedAt, setStatusFetchedAt] = useState<string | null>(null);
  const [alerts, setAlerts] = useState<ServiceAlert[]>([]);
  const [offline, setOffline] = useState(false);
  const [loading, setLoading] = useState(true);
  const [userId, setUserId] = useState<string | null>(null);
  const [now, setNow] = useState(() => Date.now());
  const [settings, setSettings] = useState<Settings>(loadSettings);

  // Freshness depends on the clock, not just on new data: tick every 5 s.
  useEffect(() => {
    const t = setInterval(() => setNow(Date.now()), 5000);
    return () => clearInterval(t);
  }, []);

  const refreshStatus = useCallback(async () => {
    const s = await dataSource.fetchLatestStatus();
    const at = new Date().toISOString();
    setStatuses(s);
    setStatusFetchedAt(at);
    await writeCache(STATUS_KEY, { statuses: s, at });
  }, []);

  const refresh = useCallback(async () => {
    if (!supabaseConfigured) {
      setLoading(false);
      return;
    }
    try {
      const [net, al] = await Promise.all([fetchNetwork(), fetchAlerts(), refreshStatus()]);
      setNetwork(net);
      setAlerts(al);
      setOffline(false);
    } catch {
      setOffline(true);
    } finally {
      setLoading(false);
    }
  }, [refreshStatus]);

  // 1) show cached data immediately, 2) sign in, 3) refresh from server.
  useEffect(() => {
    let cancelled = false;
    (async () => {
      const [net, al, st] = await Promise.all([
        cachedNetwork(),
        cachedAlerts(),
        readCache<{ statuses: RouteStatus[]; at: string }>(STATUS_KEY),
      ]);
      if (cancelled) return;
      if (net) setNetwork(net);
      if (al) setAlerts(al);
      if (st) {
        setStatuses(st.statuses);
        setStatusFetchedAt(st.at);
      }
      try {
        setUserId(await ensureSession());
      } catch {
        /* offline first launch: browsing still works, reporting waits */
      }
      await refresh();
    })();
    return () => {
      cancelled = true;
    };
  }, [refresh]);

  // Realtime pushes + a 30 s poll as backup (realtime drops on flaky Wi-Fi).
  useEffect(() => {
    if (!supabaseConfigured) return;
    const unsub = dataSource.subscribe(() => void refreshStatus().catch(() => setOffline(true)));
    const alertsChannel = supabase
      .channel('service_alerts')
      .on('postgres_changes', { event: '*', schema: 'public', table: 'service_alerts' }, () => {
        void fetchAlerts().then(setAlerts).catch(() => undefined);
      })
      .subscribe();
    const poll = setInterval(() => {
      void refreshStatus()
        .then(() => setOffline(false))
        .catch(() => setOffline(true));
    }, 30_000);
    const onOnline = () => void refresh();
    window.addEventListener('online', onOnline);
    return () => {
      unsub();
      void supabase.removeChannel(alertsChannel);
      clearInterval(poll);
      window.removeEventListener('online', onOnline);
    };
  }, [refresh, refreshStatus]);

  const saveSettings = useCallback(
    async (s: Settings) => {
      setSettings(s);
      localStorage.setItem(SETTINGS_KEY, JSON.stringify(s));
      if (!userId) return;
      // Server copy is what the push worker will use (deliverable 5).
      await supabase
        .from('user_settings')
        .upsert({ user_id: userId, home_stop_id: s.homeStopId, notify_enabled: s.notify });
    },
    [userId],
  );

  const value = useMemo<AppData>(
    () => ({
      network, statuses, statusFetchedAt, alerts, offline, loading,
      configured: supabaseConfigured, userId, now, settings, saveSettings, refresh,
    }),
    [network, statuses, statusFetchedAt, alerts, offline, loading, userId, now, settings, saveSettings, refresh],
  );
  return <Ctx.Provider value={value}>{children}</Ctx.Provider>;
}

export function useAppData(): AppData {
  const v = useContext(Ctx);
  if (!v) throw new Error('useAppData outside provider');
  return v;
}

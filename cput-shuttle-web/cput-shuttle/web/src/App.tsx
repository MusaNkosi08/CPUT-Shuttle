import { Logo } from './components/Logo';
import { AppDataProvider, useAppData } from './hooks/useAppData';
import { go, useHashRoute, type View } from './hooks/useHashRoute';
import { Alerts } from './screens/Alerts';
import { Home } from './screens/Home';
import { Report } from './screens/Report';
import { RouteDetail } from './screens/RouteDetail';
import { Settings } from './screens/Settings';

function Screen({ view }: { view: View }) {
  switch (view.name) {
    case 'route':
      return <RouteDetail key={view.routeId} routeId={view.routeId} />;
    case 'report':
      return <Report routeId={view.routeId} />;
    case 'alerts':
      return <Alerts />;
    case 'settings':
      return <Settings />;
    default:
      return <Home />;
  }
}

const tabs = [
  { name: 'home', path: '/', label: 'Routes', icon: 'M4 6h16M4 12h16M4 18h10' },
  { name: 'report', path: '/report', label: 'Report', icon: 'M12 5v14M5 12h14' },
  { name: 'alerts', path: '/alerts', label: 'Alerts', icon: 'M12 4a5 5 0 0 0-5 5v4l-2 3h14l-2-3V9a5 5 0 0 0-5-5Zm-2 15a2 2 0 0 0 4 0' },
  { name: 'settings', path: '/settings', label: 'Settings', icon: 'M12 9a3 3 0 1 0 0 6 3 3 0 0 0 0-6Zm8 3-2-1 .5-2-2-2-2 .5-1-2h-3l-1 2-2-.5-2 2 .5 2-2 1v3l2 1-.5 2 2 2 2-.5 1 2h3l1-2 2 .5 2-2-.5-2 2-1v-3Z' },
] as const;

function Shell() {
  const view = useHashRoute();
  const { offline, configured, alerts } = useAppData();
  const active = view.name === 'route' ? 'home' : view.name;

  return (
    <div className="app">
      <header className="topbar">
        {view.name === 'route' ? (
          <button className="back" onClick={() => history.length > 1 ? history.back() : go('/')} aria-label="Back">
            <svg viewBox="0 0 24 24" width="22" height="22"><path d="M15 5l-7 7 7 7" fill="none" stroke="currentColor" strokeWidth="2.5" strokeLinecap="round" strokeLinejoin="round" /></svg>
          </button>
        ) : (
          <Logo />
        )}
        <div className="brand">
          <span className="brand-title">CPUT Shuttle</span>
          <span className="brand-sub">Unofficial student app</span>
        </div>
      </header>

      {!configured && (
        <p className="banner banner-warn">
          Not connected to a database. Copy <code>.env.example</code> to <code>.env.local</code> and add your Supabase URL and key.
        </p>
      )}
      {offline && <p className="banner">Offline. Showing saved timetable and the last status we received.</p>}

      <main className="content">
        <Screen view={view} />
      </main>

      <nav className="tabbar">
        {tabs.map((t) => (
          <a key={t.name} href={`#${t.path}`} className={active === t.name ? 'active' : undefined}>
            <svg viewBox="0 0 24 24" width="22" height="22" aria-hidden>
              <path d={t.icon} fill="none" stroke="currentColor" strokeWidth="2" strokeLinecap="round" strokeLinejoin="round" />
            </svg>
            <span>{t.label}</span>
            {t.name === 'alerts' && alerts.length > 0 && <span className="dot" aria-label={`${alerts.length} alerts`} />}
          </a>
        ))}
      </nav>
    </div>
  );
}

export default function App() {
  return (
    <AppDataProvider>
      <Shell />
    </AppDataProvider>
  );
}

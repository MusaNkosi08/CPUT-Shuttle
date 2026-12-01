import { useAppData } from '../hooks/useAppData';
import { dataSource } from '../lib/dataSource';

export function Settings() {
  const { network, settings, saveSettings, statusFetchedAt, offline } = useAppData();
  const stops = [...(network?.stops ?? [])].sort((a, b) => a.name.localeCompare(b.name));

  async function toggleNotify(on: boolean) {
    if (on && 'Notification' in window && Notification.permission === 'default') {
      await Notification.requestPermission();
    }
    await saveSettings({ ...settings, notify: on });
  }

  return (
    <div className="stack">
      <h1>Settings</h1>

      <section className="card">
        <label className="field">
          <span>Home stop</span>
          <select
            value={settings.homeStopId ?? ''}
            onChange={(e) => void saveSettings({ ...settings, homeStopId: e.target.value || null })}
          >
            <option value="">Not set</option>
            {stops.map((s) => (
              <option key={s.id} value={s.id}>{s.name}</option>
            ))}
          </select>
        </label>
        <p className="muted small">Home shows departures and ETAs for this stop.</p>
      </section>

      <section className="card">
        <label className="check">
          <input type="checkbox" checked={settings.notify} onChange={(e) => void toggleNotify(e.target.checked)} />
          <span>Notify me when a shuttle is about 5 min from my home stop</span>
        </label>
        <p className="muted small">
          Saved now. Push delivery is being added in the next update, and only sends when there's a fresh report.
        </p>
      </section>

      <section className="card small">
        <h2>About this data</h2>
        <p>
          Live status: <strong>{dataSource.label}</strong>. Status is only shown when someone reported in the last
          10 minutes. Otherwise the app says so instead of guessing.
        </p>
        <p className="muted">
          Status last refreshed: {statusFetchedAt ? new Date(statusFetchedAt).toLocaleTimeString('en-ZA') : 'never'}
          {offline && ' (offline, showing saved data)'}
        </p>
        <h2>Privacy</h2>
        <p className="muted">
          No name, email or phone number. Reports carry a scrambled (hashed) ID made on this phone, never a hardware ID.
          Other students can't see who reported.
        </p>
        <p className="muted">Unofficial student project. Not affiliated with CPUT or HG Services.</p>
      </section>
    </div>
  );
}

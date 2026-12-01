import { useEffect, useState } from 'react';

export type View =
  | { name: 'home' }
  | { name: 'route'; routeId: string }
  | { name: 'report'; routeId?: string }
  | { name: 'alerts' }
  | { name: 'settings' };

function parse(hash: string): View {
  const parts = hash.replace(/^#\/?/, '').split('/').filter(Boolean);
  switch (parts[0]) {
    case 'route':
      return parts[1] ? { name: 'route', routeId: decodeURIComponent(parts[1]) } : { name: 'home' };
    case 'report':
      return { name: 'report', routeId: parts[1] ? decodeURIComponent(parts[1]) : undefined };
    case 'alerts':
      return { name: 'alerts' };
    case 'settings':
      return { name: 'settings' };
    default:
      return { name: 'home' };
  }
}

/** Hash routing keeps the Android back button working with no router dependency. */
export function useHashRoute(): View {
  const [view, setView] = useState(() => parse(location.hash));
  useEffect(() => {
    const on = () => {
      setView(parse(location.hash));
      window.scrollTo(0, 0);
    };
    window.addEventListener('hashchange', on);
    return () => window.removeEventListener('hashchange', on);
  }, []);
  return view;
}

export const go = (path: string) => {
  location.hash = path;
};

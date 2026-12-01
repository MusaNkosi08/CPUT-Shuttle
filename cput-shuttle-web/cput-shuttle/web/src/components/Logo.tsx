import { useState } from 'react';

/**
 * Header mark. Shows /brand/logo.svg if you add one (only with CPUT Marketing &
 * Communication approval, see public/brand/README.md). Otherwise a neutral bus icon.
 */
export function Logo() {
  const [hasBrand, setHasBrand] = useState(true);
  if (hasBrand) {
    return <img className="logo" src="/brand/logo.svg" alt="" onError={() => setHasBrand(false)} />;
  }
  return (
    <svg className="logo" viewBox="0 0 48 48" aria-hidden>
      <rect x="2" y="2" width="44" height="44" rx="12" fill="var(--blue-3)" />
      <rect x="11" y="11" width="26" height="22" rx="5" fill="#fff" />
      <rect x="14" y="14" width="20" height="9" rx="2" fill="var(--blue-2)" />
      <circle cx="17" cy="28" r="2" fill="var(--blue-1)" />
      <circle cx="31" cy="28" r="2" fill="var(--blue-1)" />
      <rect x="13" y="33" width="5" height="4" rx="1.5" fill="#fff" />
      <rect x="30" y="33" width="5" height="4" rx="1.5" fill="#fff" />
    </svg>
  );
}

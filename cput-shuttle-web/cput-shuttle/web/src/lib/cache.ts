import { get, set } from 'idb-keyval';

/** Small IndexedDB cache so the app works on spotty campus Wi-Fi. */
export async function readCache<T>(key: string): Promise<T | undefined> {
  try {
    return (await get(key)) as T | undefined;
  } catch {
    return undefined; // private mode / storage blocked: just run without a cache
  }
}

export async function writeCache<T>(key: string, value: T): Promise<void> {
  try {
    await set(key, value);
  } catch {
    /* ignore */
  }
}

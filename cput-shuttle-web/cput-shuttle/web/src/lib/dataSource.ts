import { CrowdsourceSource } from './sources/CrowdsourceSource';
import type { ShuttleDataSource } from './sources/ShuttleDataSource';
import { supabase } from './supabase';

/** The single switch point. When the official feed exists: new OfficialGpsSource(supabase). */
export const dataSource: ShuttleDataSource = new CrowdsourceSource(supabase);

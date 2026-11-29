// What the pairing form sends when the web address or relay was edited. Kept
// apart from the component so the rules can be tested.

export type Addresses = { web_url: string; relay: string };
export type Draft = { web_url?: string; relay?: string };
export type AddressChange = { web_url?: string | null; relay?: string | null };

/** The relay the daemon uses when none is saved and its environment names none. */
export const builtinRelay = 'https://use1-1.relay.n0.iroh.link/';

/**
 * The fields to change: only those edited away from `base`, the addresses
 * shown when editing began. An emptied field becomes null, which restores its
 * default. Fields the user did not touch are left out, so they keep whatever
 * the daemon has now.
 */
export function addressChange(base: Addresses, draft: Draft): AddressChange {
  const change: AddressChange = {};
  for (const key of ['web_url', 'relay'] as const) {
    const edit = draft[key]?.trim();
    if (edit !== undefined && edit !== base[key]) change[key] = edit || null;
  }
  return change;
}

/**
 * Whether saving `draft` would move paired apps to another relay. The daemon
 * stores a relay as an origin ending in a slash, and an emptied field goes
 * back to the default.
 */
export function relayWouldChange(current: string, draft?: string): boolean {
  if (draft === undefined) return false;
  const typed = draft.trim();
  if (!typed) return current !== builtinRelay;
  return (typed.endsWith('/') ? typed : typed + '/') !== current;
}

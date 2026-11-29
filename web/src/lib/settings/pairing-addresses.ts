// What the pairing form sends when the web address or relay was edited, and
// which app names it takes. Kept apart from the component so the rules can be
// tested.

type Addresses = { web_url: string; relay: string };
type Draft = { web_url?: string; relay?: string };
type AddressChange = { web_url?: string | null; relay?: string | null };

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

/** `relay` as a URL parser writes it, as the daemon stores it, when it parses. */
function spelled(relay: string): string {
  try {
    return new URL(relay).href;
  } catch {
    return relay;
  }
}

/**
 * Whether saving `draft` would move paired apps to another relay. An emptied
 * field goes back to `reset`, the relay the daemon uses with none saved.
 */
export function relayWouldChange(
  current: string,
  draft: string | undefined,
  reset: string,
): boolean {
  if (draft === undefined) return false;
  const typed = draft.trim();
  return spelled(typed || reset) !== spelled(current);
}

/** The most UTF-8 bytes the daemon takes in a paired app's name. */
const nameBytes = 80;

/** Whether `name`, trimmed as the daemon trims it, fits the daemon's limit. */
export function nameFits(name: string): boolean {
  return new TextEncoder().encode(name.trim()).length <= nameBytes;
}

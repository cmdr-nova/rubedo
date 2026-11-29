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

/** Where the daemon's relay came from, as the pairing listing names it. */
export type RelaySource = 'saved' | 'environment' | 'automatic' | 'unchosen';

/**
 * The relay the form shows: the relay in effect, or nothing before pairing
 * first turns on with none chosen, since the daemon picks one then.
 */
export function shownRelay(listing: {
  relay: string;
  relay_source: RelaySource;
  enabled: boolean;
}): string {
  return listing.relay_source === 'unchosen' && !listing.enabled
    ? ''
    : listing.relay;
}

/**
 * What saving `draft` does to the relay paired apps use. `current` is the
 * relay in effect and `shown` what the field showed. An emptied field goes
 * back to `reset`, the relay from the daemon's environment. With no `reset`,
 * the daemon measures the public relays again, so the relay may or may not
 * move: `measure`.
 */
export function relayChange(
  current: string,
  shown: string,
  draft: string | undefined,
  reset: string | undefined,
): 'none' | 'move' | 'measure' {
  if (draft === undefined) return 'none';
  const typed = draft.trim();
  if (typed === shown) return 'none';
  const destination = typed || reset;
  if (destination === undefined) return 'measure';
  return spelled(destination) === spelled(current) ? 'none' : 'move';
}

/** The most UTF-8 bytes the daemon takes in a paired app's name. */
const nameBytes = 80;

/** Whether `name`, trimmed as the daemon trims it, fits the daemon's limit. */
export function nameFits(name: string): boolean {
  return new TextEncoder().encode(name.trim()).length <= nameBytes;
}

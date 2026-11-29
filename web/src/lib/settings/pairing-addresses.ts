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

/**
 * What a change from a paired browser had sent when its answer was lost: the
 * web address it saved, and the relay its staged move named. A field it had
 * not sent yet is absent.
 */
export type Sent = { web_url?: string | null; relay?: string };

/**
 * The edits to keep once the paired connection is back and `now` is read
 * again. An edit that was never sent stays, whatever changed meanwhile. A sent
 * one goes once `now` shows it took effect, and stays when it did not.
 * `applied` says whether one took effect, so the edits that remain are now
 * relative to `now`.
 */
export function settledEdits(
  now: Addresses,
  draft: Draft,
  sent: Sent | undefined,
): { draft: Draft; applied: boolean } {
  const kept = { ...draft };
  let applied = false;
  if (
    sent?.web_url !== undefined &&
    sent.web_url !== null &&
    sent.web_url === now.web_url
  ) {
    delete kept.web_url;
    applied = true;
  }
  if (sent?.relay !== undefined && spelled(sent.relay) === spelled(now.relay)) {
    delete kept.relay;
    applied = true;
  }
  return { draft: kept, applied };
}

/** The most UTF-8 bytes the daemon takes in a paired app's name. */
const nameBytes = 80;

/**
 * What the daemon trims from each end of a name. Erlang's `string:trim`
 * removes whole grapheme clusters that are Pattern_White_Space or CR LF. It
 * keeps a no-break space, which `String.trim` removes, and removes the
 * bidirectional marks, which `String.trim` keeps.
 */
const trimmed = new Set([
  '\t',
  '\n',
  '\v',
  '\f',
  '\r',
  ' ',
  '\u0085',
  '\u200e',
  '\u200f',
  '\u2028',
  '\u2029',
  '\r\n',
]);
const graphemes = new Intl.Segmenter('en', { granularity: 'grapheme' });

/** `name` trimmed as the daemon trims it. */
export function trimName(name: string): string {
  const parts = Array.from(graphemes.segment(name), (part) => part.segment);
  let start = 0;
  let end = parts.length;
  while (start < end && trimmed.has(parts[start])) start++;
  while (end > start && trimmed.has(parts[end - 1])) end--;
  return parts.slice(start, end).join('');
}

/** Whether `name`, trimmed as the daemon trims it, fits the daemon's limit. */
export function nameFits(name: string): boolean {
  return new TextEncoder().encode(trimName(name)).length <= nameBytes;
}

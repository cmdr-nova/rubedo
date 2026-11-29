// A paired page and the daemon on the user's computer update separately: the
// static site serves its newest build, and the computer runs whatever was
// installed there. This decides what the page tells the user about that. It
// only warns. The workspace stays usable whatever the versions are.
//
// The two sides compare digests of docs/openapi.yaml (api-digest.gen.ts and
// `api_digest` on GET /server). A digest has no order, and nothing else the
// daemon reports says which side is older, so the notice names both actions
// instead of guessing.

/**
 * What the page shows: nothing, a notice that the API versions differ, or
 * the explanation that the sign-in protocols differ and the page cannot
 * connect.
 */
export type VersionNotice = 'none' | 'api' | 'protocol';

/**
 * The daemon's API digest as the page last read it: `undefined` before a read
 * on this connection finishes, `null` for a daemon that predates the field.
 * A daemon without the field serves a contract without it, which is never
 * the page's.
 */
export type DaemonDigest = string | null | undefined;

/**
 * What to show for link state `link`, a page built from API digest `page`, a
 * daemon that reported `daemon`, and the pair the user last dismissed.
 */
export function versionNotice(
  link: string,
  page: string,
  daemon: DaemonDigest,
  dismissed: string | null,
): VersionNotice {
  if (link === 'other-version') return 'protocol';
  if (link !== 'connected' || daemon === undefined || daemon === page)
    return 'none';
  return dismissed === pairKey(page, daemon) ? 'none' : 'api';
}

/** Names the pair of versions a dismissal covers. */
export function pairKey(page: string, daemon: string | null): string {
  return `${page} ${daemon ?? 'none'}`;
}

// Per browser. Only the last dismissed pair is kept: a different daemon or
// page build shows the notice again.
const dismissedKey = 'albedo.version-notice.dismissed';

/** The pair this browser last dismissed, or null. */
export function readDismissed(): string | null {
  try {
    return localStorage.getItem(dismissedKey);
  } catch {
    return null;
  }
}

/** Remembers that this browser dismissed `pair`. */
export function saveDismissed(pair: string) {
  try {
    localStorage.setItem(dismissedKey, pair);
  } catch {
    // The notice stays dismissed until the page reloads.
  }
}

export type InvitationTarget = {
  endpointID: string;
  name?: string;
  expiresAt?: number;
};

// The invitation a reload must open again. Startup takes it out of the
// address, so main.ts puts it back before a stale-build reload. Pairing.svelte
// replaces it when another invitation supersedes it and clears it once the
// invitation is cancelled, used, or refused for good.
let carried: string | null = null;

export function carryInvitation(code: string | null) {
  carried = code;
}

export function carriedInvitation(): string | null {
  return carried;
}

/** The longest invitation the pairing bindings read (`MAX_INVITATION`). */
export const invitationBytes = 4096;
/**
 * Room for a page address, `#pair=`, and the longest invitation. Longer text
 * cannot hold a usable invitation, so it is never trimmed or parsed whole.
 */
export const linkLength = 2048 + '#pair='.length + invitationBytes;

/**
 * An empty code stands for an invitation that cannot be one: an empty
 * `pair=`, or a link or code past the limits above. Opening it shows the
 * invalid-link screen.
 */
function usable(code: string): string {
  return code.length > invitationBytes ||
    new TextEncoder().encode(code).length > invitationBytes
    ? ''
    : code;
}

/** Whether the address names an invitation. */
export function invitationInAddress(): boolean {
  // A key past the limit cannot start a usable invitation.
  return new URLSearchParams(location.hash.slice(1, linkLength)).has('pair');
}

/**
 * Removes the invitation from the address and returns it. The address loses
 * an oversized invitation too, which comes back as an empty code.
 */
export function takeInvitation(): string | null {
  if (!invitationInAddress()) return null;
  const hash = location.hash;
  history.replaceState(history.state, '', location.pathname + location.search);
  if (hash.length > linkLength) return '';
  return usable(new URLSearchParams(hash.slice(1)).get('pair') ?? '');
}

/**
 * The part of a computer's ID people compare across two screens, grouped in
 * fours. `albedo pair` prints the same grouping.
 */
export function computerID(endpointID: string): string {
  return endpointID.slice(0, 12).replace(/(.{4})(?=.)/g, '$1 ');
}

/** The invitation in pasted text: a whole link, or the part after `#`. */
export function pastedInvitation(text: string): string | null {
  // Leave room for the spaces a copy can carry around the link.
  if (text.length > linkLength + 64) return '';
  const pasted = text.trim();
  const fragment = pasted.includes('#')
    ? pasted.slice(pasted.indexOf('#') + 1)
    : pasted;
  const code = new URLSearchParams(fragment).get('pair');
  return code ? usable(code) : null;
}

// These display labels identify a browser and OS without retaining its raw user agent.
export function browserGrantName(agent: string): string | undefined {
  const browsers: [RegExp, string][] = [
    [/Edg(?:A|iOS)?\//, 'Edge'],
    [/Firefox\/|FxiOS\//, 'Firefox'],
    [/Chrome\/|CriOS\//, 'Chrome'],
    [/Safari\//, 'Safari'],
  ];
  const platforms: [RegExp, string][] = [
    [/iPad/, 'iPad'],
    [/iPhone/, 'iPhone'],
    [/Android/, 'Android'],
    [/Windows/, 'Windows'],
    [/Macintosh/, 'Mac'],
    [/CrOS/, 'ChromeOS'],
    [/Linux/, 'Linux'],
  ];
  const family = browsers.find(([pattern]) => pattern.test(agent))?.[1];
  const platform = platforms.find(([pattern]) => pattern.test(agent))?.[1];
  return family && platform ? `${family} on ${platform}` : family;
}

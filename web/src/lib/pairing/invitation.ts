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

/** The fields of an invitation, as the daemon issues them. */
export type InvitationFields = {
  endpoint_id: string;
  code: string;
  relay: string;
  name?: string;
  /** Unix seconds; 0 or absent for none. */
  expires_at?: number;
};

/** The field that keeps an invitation from being written. */
export class InvitationError extends Error {
  readonly field: keyof InvitationFields;

  constructor(field: keyof InvitationFields) {
    super(`the invitation's ${field} cannot be written`);
    this.field = field;
  }
}

const invitationVersion = 2;

function base64url(bytes: Uint8Array): string {
  return btoa(String.fromCharCode(...bytes))
    .replaceAll('+', '-')
    .replaceAll('/', '_')
    .replace(/=+$/, '');
}

/**
 * The invitation in a `#pair=` link: base64url without padding of the version
 * byte, the 32 bytes of the endpoint ID, the 32 bytes of the code, the expiry
 * as 4 big-endian bytes (0 for none), the relay after its 2-byte big-endian
 * length, and the name after its 1-byte length (0 for none). An invitation
 * longer than `invitationBytes`, which the reader refuses, is not written.
 * `albedo pair`
 * writes the same bytes (cli/internal/cli/web_pair.go), and the pairing
 * binding reads them (native/iroh/src/pairing.rs).
 */
export function encodeInvitation(fields: InvitationFields): string {
  if (!/^[0-9a-f]{64}$/.test(fields.endpoint_id)) {
    throw new InvitationError('endpoint_id');
  }
  // Only the daemon's own spelling of 32 bytes: no padding, no other
  // alphabet, and no bits set past the last byte.
  if (!/^[A-Za-z0-9_-]{43}$/.test(fields.code)) {
    throw new InvitationError('code');
  }
  const code = Uint8Array.from(
    atob(fields.code.replaceAll('-', '+').replaceAll('_', '/')),
    (char) => char.charCodeAt(0),
  );
  if (code.length !== 32 || base64url(code) !== fields.code) {
    throw new InvitationError('code');
  }
  const text = new TextEncoder();
  const relay = text.encode(fields.relay);
  if (relay.length > 0xffff) throw new InvitationError('relay');
  const name = text.encode(fields.name ?? '');
  if (name.length > 32) throw new InvitationError('name');
  const expires = fields.expires_at ?? 0;
  if (!Number.isInteger(expires) || expires < 0 || expires > 0xffffffff) {
    throw new InvitationError('expires_at');
  }
  const bytes = new Uint8Array(
    1 + 32 + 32 + 4 + 2 + relay.length + 1 + name.length,
  );
  const view = new DataView(bytes.buffer);
  bytes[0] = invitationVersion;
  for (let i = 0; i < 32; i++) {
    bytes[1 + i] = parseInt(fields.endpoint_id.slice(2 * i, 2 * i + 2), 16);
  }
  bytes.set(code, 33);
  view.setUint32(65, expires);
  view.setUint16(69, relay.length);
  bytes.set(relay, 71);
  bytes[71 + relay.length] = name.length;
  bytes.set(name, 72 + relay.length);
  const invitation = base64url(bytes);
  // The relay is the only field long enough to pass the reader's limit.
  if (invitation.length > invitationBytes) throw new InvitationError('relay');
  return invitation;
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

// Leave room for the spaces a copy can carry around the link.
const pasteLength = linkLength + 64;

/**
 * Whether the paste control can submit the text. Text too long to hold a link
 * can, without being trimmed, and opening it shows the invalid-link screen.
 */
export function pasteReady(text: string): boolean {
  return text.length > pasteLength || text.trim() !== '';
}

/** The invitation in pasted text: a whole link, or the part after `#`. */
export function pastedInvitation(text: string): string | null {
  if (text.length > pasteLength) return '';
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

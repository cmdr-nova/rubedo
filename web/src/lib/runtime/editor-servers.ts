// What the session view says about the MCP servers an ACP session's editor
// supplied (GET /sessions/{id} acp.mcp_servers): never a URL, only origins.
// Also which running sign-ins belong to the list on screen.
import type { EditorServer } from '../api';
import { homePath } from '../ui/format';

/** Whether the server asks for a sign-in albedo can start. */
export const needsSignIn = (server: EditorServer) =>
  server.auth?.state === 'needs_sign_in';

/**
 * Whether albedo signs in to the server: HTTP, the editor gave no
 * Authorization header, and albedo signs in to it here.
 */
export const signInOffered = (server: EditorServer) =>
  server.kind === 'http' &&
  server.auth !== null &&
  server.auth.state !== 'unavailable';

/**
 * One line on where the server's sign-in stands and the workspace it belongs
 * to, ending with the issuer it signs in at once a sign-in found it.
 */
export function signInLine(server: EditorServer): string {
  if (server.kind === 'stdio') return 'runs over stdio · no sign-in';
  if (!server.auth) return 'the editor gives its credentials';
  const { state, reason, issuer, workspace } = server.auth;
  if (state === 'unavailable') return `no sign-in · ${reason ?? 'unavailable'}`;
  const where = homePath(workspace);
  const parts =
    state === 'needs_sign_in'
      ? [`needs sign-in for ${where}`, reason]
      : [
          state === 'signed_in'
            ? `signed in for ${where}`
            : `no sign-in asked for in ${where}`,
        ];
  if (issuer) parts.push(`at ${issuer}`);
  return parts.filter(Boolean).join(' · ');
}

/**
 * The daemon's reason a server cannot be used, word for word; null while it
 * is open or not yet tried, and for one waiting on the sign-in its sign-in
 * line already shows.
 */
export function availabilityLine(server: EditorServer): string | null {
  const { state, kind, reason } = server.availability;
  if (state !== 'unavailable' || (kind === 'sign_in' && server.auth))
    return null;
  return reason ?? 'unavailable';
}

/** Where the server is, or why it has no address to show. */
export const place = (server: EditorServer) =>
  server.kind === 'stdio'
    ? 'local process'
    : (server.origin ?? 'unknown origin');

/**
 * The running sign-ins of one session's list, by server name and origin: a
 * server the editor replaced under the same name starts without its
 * predecessor's flow. `flows` is the map the view reads, so it reacts.
 */
export class SignIns<T extends { stop(): void }> {
  #scope = '';

  readonly flows: Map<string, T>;

  constructor(flows: Map<string, T>) {
    this.flows = flows;
  }

  static #key = (server: EditorServer) =>
    `${server.name}\n${server.origin ?? ''}`;

  get(server: EditorServer): T | undefined {
    return this.flows.get(SignIns.#key(server));
  }

  /** Keeps `flow` as the server's, stopping the one it replaces. */
  begin(server: EditorServer, flow: T) {
    this.get(server)?.stop();
    this.flows.set(SignIns.#key(server), flow);
  }

  /** Forgets a sign-in that ended by itself. */
  finish(server: EditorServer) {
    this.flows.delete(SignIns.#key(server));
  }

  /** Stops the sign-in of a server that left the list, changed origin or stopped signing in. */
  refresh(servers: EditorServer[]) {
    const live = new Set(servers.filter(signInOffered).map(SignIns.#key));
    for (const [key, flow] of [...this.flows])
      if (!live.has(key)) {
        flow.stop();
        this.flows.delete(key);
      }
  }

  stopAll() {
    for (const flow of this.flows.values()) flow.stop();
    this.flows.clear();
  }

  /** Switches to a session's list, stopping the last one's sign-ins; whether it changed. */
  enter(sessionId: string, acp: boolean): boolean {
    const scope = acp ? sessionId : '';
    if (scope === this.#scope) return false;
    this.#scope = scope;
    this.stopAll();
    return true;
  }
}

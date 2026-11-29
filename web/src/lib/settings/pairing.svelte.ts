// What the pairing settings ask the daemon, and in what order. In a paired
// browser, turning pairing off or moving the relay stops the very connection
// the page talks through. The daemon delivers the answer first, then closes
// that connection, so the screen must not follow such a change with a request
// on the old connection.
import {
  ApiError,
  changePairedBrowser,
  changePairingAddresses,
  createPairingInvitation,
  disablePairing,
  pairingSettings,
  type PairedBrowser,
} from '../api';
import { addressChange } from './pairing-addresses';

export type Listing = Awaited<ReturnType<typeof pairingSettings>>;

export type Invitation = {
  link: string;
  expires: number;
  endpoint: string;
  relay: string;
};

/**
 * The paired connection the page talks through, when it has one. A relay
 * change moves the saved pairing to the new relay; the transport then
 * reconnects there with the same key.
 */
export type PairedLink = {
  /** Saves `relay` as where this browser finds the computer. */
  moveRelay(relay: string): Promise<void>;
  /**
   * Resolves on the next connection after the current one, and rejects when
   * none comes in time.
   */
  reconnected(): { done: Promise<void>; cancel(): void };
};

/**
 * `ready`: the screen shows the daemon's state. `reconnecting`: a relay move
 * from this browser is waiting for the connection through the new relay.
 * `paused`: this browser turned pairing off and lost its connection with it.
 * `unknown`: the connection closed before the answer to a change arrived.
 */
export type Phase = 'ready' | 'reconnecting' | 'paused' | 'unknown';

export class PairingStore {
  listing = $state<Listing>();
  busy = $state(false);
  error = $state('');
  invitation = $state<Invitation>();
  phase = $state<Phase>('ready');
  // Each read takes a number. Only the newest read may change the screen,
  // and starting a change makes every read in flight stale.
  #reads = 0;

  constructor(private readonly link?: PairedLink) {}

  #report(failure: unknown) {
    this.error = failure instanceof Error ? failure.message : String(failure);
  }

  /** A failure in a paired browser that never reached the daemon's answer. */
  #lost(failure: unknown) {
    return this.link !== undefined && !(failure instanceof ApiError);
  }

  async refresh(signal?: AbortSignal) {
    const read = ++this.#reads;
    const current = () => !signal?.aborted && read === this.#reads;
    try {
      const updated = await pairingSettings(signal);
      if (!current()) return;
      this.listing = updated;
      // The daemon drops an open invitation when pairing is turned off or
      // the relay moves, here or from the CLI.
      if (
        this.invitation &&
        (!updated.enabled || updated.relay !== this.invitation.relay)
      )
        this.invitation = undefined;
      // A failed background refresh must not linger over a fresh list.
      if (!this.busy) this.error = '';
    } catch (failure) {
      if (!current()) return;
      if (failure instanceof ApiError && [401, 403].includes(failure.status))
        this.listing = undefined;
      this.#report(failure);
    }
  }

  /** Runs `action`, then reads the listing unless `action` returns false. */
  async apply(action?: () => Promise<boolean | void>) {
    if (this.busy) return;
    this.busy = true;
    this.error = '';
    this.#reads++;
    let reread = true;
    try {
      reread = (await action?.()) !== false;
    } catch (failure) {
      if (this.#lost(failure)) {
        this.phase = 'unknown';
        reread = false;
      } else this.#report(failure);
    } finally {
      if (reread) await this.refresh();
      this.busy = false;
    }
  }

  /**
   * Saves edited addresses first, so the invitation carries them, then asks
   * for an invitation. `from` is the listing the edits were made from, so the
   * daemon refuses the change if the addresses changed elsewhere since.
   * `onStale` runs when it did.
   */
  create(
    name: string,
    edits: { web_url?: string; relay?: string },
    from: Listing | undefined,
    onSaved: () => void,
    onStale: () => void,
  ) {
    return this.apply(async () => {
      const saved = this.listing;
      if (!saved) return;
      const base = from ?? saved;
      const change = addressChange(base, edits);
      if (Object.keys(change).length) {
        let now;
        try {
          now = await changePairingAddresses(base.etag, change);
        } catch (failure) {
          if (failure instanceof ApiError && failure.status === 412) onStale();
          throw failure;
        }
        if (now.relay !== saved.relay) {
          // The daemon cancels an open invitation when the relay moves.
          this.invitation = undefined;
          if (this.link) await this.#follow(now.relay);
        }
      }
      onSaved();
      const value = await createPairingInvitation(name.trim());
      const { web_url: page, ...fields } = value;
      const encoded = btoa(JSON.stringify({ ...fields, v: 1 }))
        .replaceAll('+', '-')
        .replaceAll('/', '_')
        .replace(/=+$/, '');
      this.invitation = {
        link: page + '#pair=' + encoded,
        expires: value.expires_at,
        endpoint: value.endpoint_id,
        relay: value.relay,
      };
    });
  }

  /** Moves this browser to `relay` and waits for its connection there. */
  async #follow(relay: string) {
    const link = this.link!;
    const next = link.reconnected();
    this.phase = 'reconnecting';
    try {
      await link.moveRelay(relay);
      await next.done;
    } catch (failure) {
      next.cancel();
      // Not an answer from the daemon: the move itself was saved.
      this.phase = 'unknown';
      throw failure;
    }
    this.phase = 'ready';
  }

  rename(browser: PairedBrowser, name: string, onDone: () => void) {
    return this.apply(async () => {
      await changePairedBrowser(browser.id, name);
      onDone();
    });
  }

  remove(browser: PairedBrowser, onDone: () => void) {
    return this.apply(async () => {
      await changePairedBrowser(browser.id);
      onDone();
    });
  }

  /**
   * Turns pairing off. In a paired browser that also ends this connection,
   * so nothing is read afterwards: the screen says pairing is off instead.
   */
  disable(onDone: () => void) {
    return this.apply(async () => {
      await disablePairing();
      this.invitation = undefined;
      onDone();
      if (!this.link) return;
      this.phase = 'paused';
      if (this.listing) this.listing = { ...this.listing, enabled: false };
      return false;
    });
  }

  /** The paired connection came back, so the daemon can be asked again. */
  reconnect() {
    if (this.phase === 'paused' || this.phase === 'unknown') {
      this.phase = 'ready';
      this.error = '';
      void this.refresh();
    }
  }
}

// What the pairing settings ask the daemon, and in what order. In a paired
// browser, turning pairing off stops the very connection the page talks
// through. The daemon delivers the answer first, then closes that
// connection, so the screen must not follow such a change with a request on
// the old connection. A relay move from a paired browser is staged instead:
// the browser proves the new relay before anything is saved, and keeps the
// old connection until the computer confirms the move.
import {
  ApiError,
  changePairedBrowser,
  changePairingAddresses,
  createPairingInvitation,
  disablePairing,
  pairingSettings,
  preparePairingMove,
  type PairedBrowser,
  type PairingMove,
} from '../api';
import { encodeInvitation, InvitationError } from '../pairing/invitation';
import {
  addressChange,
  shownRelay,
  trimName,
  type Sent,
} from './pairing-addresses';

type Listing = Awaited<ReturnType<typeof pairingSettings>>;

type Invitation = {
  link: string;
  expires: number;
  endpoint: string;
  relay: string;
};

/** A connection through the relay being moved to. */
type Proof = { close(): void };

/**
 * What a relay move from this browser needs from its paired connection.
 * Implemented over `iroh-transport.ts` and `pairing-key.ts`.
 */
export type PairedLink = {
  /** Keeps the move beside the saved relay until its outcome is known. */
  stage(move: { relay: string; move: string }): Promise<void>;
  /** Forgets the staged move without trying it. The saved relay stays. */
  drop(move: { relay: string; move: string }): Promise<void>;
  /**
   * Connects through `relay` beside the connection in use. Rejects when no
   * connection comes by `until`, or when `signal` aborts.
   */
  prove(relay: string, until: number, signal: AbortSignal): Promise<Proof>;
  /**
   * Confirms the staged move through `proof`, saves the new relay once the
   * computer says it is in effect, and then makes `proof` the page's
   * connection. `unknown` keeps the staged move for the next reconnect.
   */
  settle(
    proof: Proof,
    move: { relay: string; move: string },
  ): Promise<'moved' | 'unchanged' | 'unknown'>;
};

/**
 * Where a relay move from this browser stands. While it is in flight, `step`
 * says what it waits for: the computer reaching the new relay, this browser
 * connecting through it, or the computer's confirmation. Afterwards it says
 * whether the relay moved; a move that did not happen names why, and the old
 * relay stays in use. `relay` is empty while the computer measures the public
 * relays for a reset, before it knows which is closest.
 */
type Move =
  | { step: 'preparing' | 'connecting' | 'confirming'; relay: string }
  | { step: 'moved'; relay: string }
  | {
      step: 'unchanged';
      relay: string;
      why: 'computer' | 'browser' | 'expired' | 'lost';
    };

/**
 * `ready`: the screen shows the daemon's state. `moving`: a relay move from
 * this browser is in flight. `paused`: this browser turned pairing off and
 * lost its connection with it. `unknown`: the connection closed before the
 * answer to a change arrived, so the outcome is not known; `move` is set when
 * that change was a relay move.
 */
type Phase = 'ready' | 'moving' | 'paused' | 'unknown';

export class PairingStore {
  listing = $state<Listing>();
  busy = $state(false);
  error = $state('');
  invitation = $state<Invitation>();
  phase = $state<Phase>('ready');
  move = $state<Move>();
  // Each read takes a number. Only the newest read may change the screen,
  // and starting a change makes every read in flight stale.
  #reads = 0;
  // What the change in flight has sent so far, kept for a reconnect when its
  // answer is lost.
  #sent: Sent | undefined;
  // Aborts when the screen closes. Waits end then, and nothing more is asked
  // of the daemon for the screen, but a move already confirmed still saves.
  #life = new AbortController();

  private readonly link?: PairedLink;

  constructor(link?: PairedLink) {
    this.link = link;
  }

  /** The screen closed. */
  dispose() {
    this.#life.abort();
  }

  get #closed() {
    return this.#life.signal.aborted;
  }

  #report(failure: unknown) {
    this.error = failure instanceof Error ? failure.message : String(failure);
  }

  /** A failure in a paired browser that never reached the daemon's answer. */
  #lost(failure: unknown) {
    return (
      this.link !== undefined &&
      !(failure instanceof ApiError) &&
      !(failure instanceof InvitationError)
    );
  }

  async refresh(signal?: AbortSignal) {
    if (this.#closed) return;
    const read = ++this.#reads;
    const current = () =>
      !signal?.aborted && !this.#closed && read === this.#reads;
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
    this.#sent = undefined;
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
   * `onSaved` runs once the addresses are saved, `onInvited` once the
   * invitation exists, and `onStale` when the addresses changed elsewhere.
   * Nothing runs for a change that failed, so the fields keep what was typed.
   */
  create(
    name: string,
    edits: { web_url?: string; relay?: string },
    from: Listing | undefined,
    callbacks: {
      onSaved: () => void;
      onInvited: () => void;
      onStale: () => void;
    },
  ) {
    return this.apply(async () => {
      const saved = this.listing;
      if (!saved) return;
      const sent: Sent = {};
      this.#sent = sent;
      const base = from ?? saved;
      const { relay, ...others } = addressChange(
        { web_url: base.web_url, relay: shownRelay(base) },
        edits,
      );
      const stale = (failure: unknown) => {
        if (failure instanceof ApiError && failure.status === 412)
          callbacks.onStale();
        return failure;
      };
      let etag = base.etag;
      // A paired browser moves the relay in stages, so the web address goes
      // first on its own.
      const together = this.link
        ? others
        : { ...others, ...(relay === undefined ? {} : { relay }) };
      if (Object.keys(together).length) {
        sent.web_url = together.web_url;
        const now = await changePairingAddresses(etag, together).catch(
          (failure: unknown) => Promise.reject(stale(failure)),
        );
        etag = now.etag;
        // The daemon cancels an open invitation when the relay moves.
        if (now.relay !== saved.relay) this.invitation = undefined;
      }
      if (this.link && relay !== undefined) {
        this.phase = 'moving';
        this.move = {
          step: 'preparing',
          relay: relay ?? saved.default_relay ?? '',
        };
        let prepared: PairingMove | { relay: string };
        try {
          prepared = await preparePairingMove(etag, relay);
        } catch (failure) {
          this.phase = 'ready';
          this.move = undefined;
          if (
            failure instanceof ApiError &&
            failure.code === 'iroh_relay_unreachable'
          ) {
            this.move = {
              step: 'unchanged',
              relay: relay ?? saved.default_relay ?? '',
              why: 'computer',
            };
            return;
          }
          if (this.#lost(failure)) {
            // Nothing is staged, and the computer drops a move nobody
            // confirms, so the relay stays as it was.
            this.move = {
              step: 'unchanged',
              relay: relay ?? saved.default_relay ?? '',
              why: 'lost',
            };
            return false;
          }
          throw stale(failure);
        }
        if ('move' in prepared) {
          sent.relay = prepared.relay;
          const outcome = await this.#follow(prepared);
          // After a lost answer, nothing more goes out until a reconnect.
          if (outcome !== 'moved') return outcome !== 'unknown';
        } else {
          this.phase = 'ready';
          this.move = undefined;
        }
      }
      callbacks.onSaved();
      if (this.#closed) return false;
      const value = await createPairingInvitation(trimName(name));
      // The daemon replaced the last invitation, so its link is dead even if
      // this one cannot be shown.
      this.invitation = undefined;
      this.invitation = {
        link: value.web_url + '#pair=' + encodeInvitation(value),
        expires: value.expires_at,
        endpoint: value.endpoint_id,
        relay: value.relay,
      };
      callbacks.onInvited();
    });
  }

  /** Proves the prepared move through its relay and confirms it there. */
  async #follow(
    prepared: PairingMove,
  ): Promise<'moved' | 'unchanged' | 'unknown'> {
    const link = this.link!;
    const move = { relay: prepared.relay, move: prepared.move };
    const life = this.#life.signal;
    await link.stage(move);
    this.move = { step: 'connecting', relay: move.relay };
    let proof: Proof;
    try {
      proof = await link.prove(
        move.relay,
        Date.now() + prepared.expires_in * 1000,
        life,
      );
    } catch {
      // The computer drops the move when nobody confirms it.
      await link.drop(move);
      this.phase = 'ready';
      this.move = life.aborted
        ? undefined
        : { step: 'unchanged', relay: move.relay, why: 'browser' };
      return 'unchanged';
    }
    if (life.aborted) {
      proof.close();
      await link.drop(move);
      return 'unchanged';
    }
    this.move = { step: 'confirming', relay: move.relay };
    // Not tied to the screen: a confirmed move is saved even if it closes.
    const outcome = await link.settle(proof, move);
    if (outcome === 'moved') {
      this.phase = 'ready';
      this.move = { step: 'moved', relay: move.relay };
      // The move cancelled the invitation, which named the old relay. The
      // fields show the new relay before the next read confirms it.
      this.invitation = undefined;
      if (this.listing) this.listing = { ...this.listing, relay: move.relay };
      return 'moved';
    }
    if (outcome === 'unchanged') {
      this.phase = 'ready';
      this.move = { step: 'unchanged', relay: move.relay, why: 'expired' };
      return 'unchanged';
    }
    // The move stays staged, and the next reconnect learns its outcome.
    this.phase = 'unknown';
    return 'unknown';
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
      this.move = undefined;
      onDone();
      if (!this.link) return;
      this.phase = 'paused';
      if (this.listing) this.listing = { ...this.listing, enabled: false };
      return false;
    });
  }

  /**
   * The paired connection came back, so the daemon can be asked again.
   * Resolves once the listing is read again, when there was one to read,
   * with what the change whose answer was lost had sent, if any.
   */
  async reconnect(): Promise<Sent | undefined> {
    if (this.phase !== 'paused' && this.phase !== 'unknown') return;
    const sent = this.phase === 'unknown' ? this.#sent : undefined;
    this.#sent = undefined;
    this.phase = 'ready';
    this.move = undefined;
    this.error = '';
    await this.refresh();
    return sent;
  }
}

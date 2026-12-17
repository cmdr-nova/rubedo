import {
  answerLogin,
  cancelLogin,
  readLogin,
  startLogin,
  type Account,
  type Login,
  type LoginProvider,
} from '../api';
import { safeHref } from '../ui/markdown';

const pollMs = 1000;

function describe(error: unknown): string {
  return error instanceof Error ? error.message : String(error);
}

/**
 * One daemon sign-in at a time for SignIn.svelte. Every start, retry, cancel
 * or teardown begins a new attempt; a reply that arrives for an older attempt
 * changes nothing on screen, and a login the daemon started for it is
 * cancelled so its listener closes.
 */
export class SignInFlow {
  id = $state('');
  url = $state<string | null>(null);
  instructions = $state('');
  progress = $state('starting the sign-in');
  problem = $state('');
  #attempt = 0;
  // The login the daemon still runs for the current attempt; null once it ends.
  #live: string | null = null;
  #provider: () => LoginProvider;
  #ondone: (accounts: Account[]) => void;
  #begin: (
    provider: LoginProvider,
    flow: 'browser' | 'manual',
  ) => Promise<Login>;

  /**
   * `begin` starts the daemon's login; by default PUT /auth/logins for the
   * provider's id, while an editor server's starts by the session and name.
   */
  constructor(
    provider: () => LoginProvider,
    ondone: (accounts: Account[]) => void,
    begin: (
      provider: LoginProvider,
      flow: 'browser' | 'manual',
    ) => Promise<Login> = (provider, flow) => startLogin(provider.id, flow),
  ) {
    this.#provider = provider;
    this.#ondone = ondone;
    this.#begin = begin;
  }

  /**
   * Whether a pasted code alone is taken: only by a manual sign-in, which
   * starts when the provider has no browser flow. A browser sign-in takes the
   * whole address its page ended on, which carries the sign-in's state.
   */
  get codeAlone(): boolean {
    return !this.#provider().flows.includes('browser');
  }

  /** Starts a sign-in, cancelling the one before it (Try again). */
  async start() {
    this.stop();
    const mine = this.#attempt;
    this.id = '';
    this.url = null;
    this.instructions = '';
    this.progress = 'starting the sign-in';
    this.problem = '';
    try {
      const provider = this.#provider();
      const login = await this.#begin(
        provider,
        this.codeAlone ? 'manual' : 'browser',
      );
      if (mine !== this.#attempt) {
        cancelLogin(login.id).catch(() => {});
        return;
      }
      this.#live = login.id;
      this.id = login.id;
      // A login can end as it starts, as a refused client registration does.
      if (this.#ended(login)) return;
      this.url = login.url ? safeHref(login.url) : null;
      this.instructions = login.instructions || '';
      this.progress =
        login.progress ||
        (this.instructions ? '' : 'complete the sign-in in your browser.');
      if (this.url) window.open(this.url, '_blank', 'noopener');
      await this.#follow(mine, login.id);
    } catch (error) {
      if (mine === this.#attempt) this.problem = describe(error);
    }
  }

  /**
   * Picks a login back up after a page reload, without starting a new one:
   * the daemon is already waiting on its loopback listener. A login that has
   * since ended (finished, failed, the daemon restarted) surfaces as a
   * problem, and Try again starts a fresh one.
   */
  async resume(id: string, url: string | null) {
    this.stop();
    const mine = ++this.#attempt;
    // The daemon still runs this login: answer() pastes into it and stop()
    // cancels it, exactly as for one this page started.
    this.#live = id;
    this.id = id;
    this.url = url ? safeHref(url) : null;
    this.problem = '';
    this.instructions = '';
    this.progress = 'waiting for the browser';
    try {
      await this.#follow(mine, id);
    } catch (error) {
      if (mine === this.#attempt) this.problem = describe(error);
    }
  }

  /** Ends the current attempt: Cancel, or the component leaving the page. */
  stop() {
    this.#attempt++;
    if (this.#live) cancelLogin(this.#live).catch(() => {});
    this.#live = null;
  }

  /** Hands the daemon a pasted code or callback address. */
  async answer(response: string) {
    const mine = this.#attempt;
    const login = this.#live;
    if (!login) return;
    this.progress = 'Checking the code…';
    try {
      await answerLogin(login, response);
    } catch (error) {
      if (mine === this.#attempt) this.problem = describe(error);
    }
  }

  /**
   * Settles a login that ended: done when it completed, else the problem
   * says why. False while it still runs.
   */
  #ended(login: Login): boolean {
    if (login.state === 'waiting' || login.state === 'exchanging') return false;
    this.#live = null;
    if (login.state === 'complete') this.#ondone(login.accounts);
    else
      this.problem = `Sign-in ${login.state}${login.failure ? `: ${login.failure.detail}` : ''}`;
    return true;
  }

  async #follow(mine: number, login: string) {
    for (;;) {
      await new Promise((done) => setTimeout(done, pollMs));
      if (mine !== this.#attempt) return;
      const state = await readLogin(login);
      if (mine !== this.#attempt) return;
      if (this.#ended(state)) return;
      if (state.instructions) this.instructions = state.instructions;
      if (state.progress) this.progress = state.progress;
      if (!this.url && state.url) this.url = safeHref(state.url);
    }
  }
}

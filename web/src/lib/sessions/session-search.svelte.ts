import { untrack } from 'svelte';
import { listSessions, type Session } from '../api';
import {
  appliedFilter,
  filterKey,
  sameFilter,
  type SessionFilter,
} from '../api/session-filter';
import { sessions } from './sessions.svelte';

const PAGE = 50;
const SETTLE_MS = 150;

/** What a query asks the daemon for: its filter tokens and its text. */
type Asked = { filter: SessionFilter; search: string };

/**
 * The sessions a query asks for. The shared list already holds the default
 * filter's sessions, so it serves a query that names nothing else; otherwise
 * the daemon is asked, a page at a time, with the filter and the text. Make
 * one in a component's setup, with the filter and text its query holds.
 */
export class SessionSearch {
  #found = $state.raw<Session[]>([]);
  #next = $state<string | null>(null);
  #settling = $state(false);
  #fetching = $state(false);
  #typed: () => SessionFilter;
  #text: () => string;
  #wanted = $derived.by(() => {
    const search = this.#text().trim();
    // A search drops the saved browse defaults; only typed tokens narrow it.
    const filter = appliedFilter(sessions.defaults, this.#typed(), search);
    return sameFilter(filter, sessions.defaults) && !search
      ? null
      : { filter, search };
  });
  #key = $derived(
    this.#wanted
      ? `${filterKey(this.#wanted.filter)}&search=${this.#wanted.search}`
      : '',
  );
  #inflight: AbortController | undefined;
  /** Whether the daemon holds matches beyond those shown. */
  more = $derived(this.#next !== null);
  loading = $derived(this.#settling || this.#fetching);
  items = $derived(this.#wanted ? this.#found : sessions.list);

  constructor(typed: () => SessionFilter, text: () => string = () => '') {
    this.#typed = typed;
    this.#text = text;
    let shown = '';
    $effect(() => {
      const key = this.#key;
      const asked = untrack(() => this.#wanted);
      void sessions.revision;
      // Keep the results on screen while a changed query settles; the next
      // page is no longer the same query's, so paging waits for its first.
      if (key !== shown) {
        shown = key;
        this.#next = null;
      }
      if (!asked) {
        this.#settling = false;
        this.#fetching = false;
        return;
      }
      this.#settling = true;
      const timer = setTimeout(() => {
        this.#settling = false;
        untrack(() => void this.#read(asked, null));
      }, SETTLE_MS);
      return () => {
        clearTimeout(timer);
        this.#inflight?.abort();
        this.#settling = false;
      };
    });
  }

  /** Shows the next page of matches. */
  async load() {
    if (this.#wanted && this.#next && !this.loading)
      await this.#read(this.#wanted, this.#next);
  }

  async #read(wanted: Asked, after: string | null) {
    const controller = (this.#inflight = new AbortController());
    this.#fetching = true;
    try {
      const page = await listSessions(controller.signal, {
        filter: wanted.filter,
        search: wanted.search || undefined,
        limit: after ? PAGE : Math.min(200, Math.max(PAGE, this.#found.length)),
        next: after,
      });
      if (controller.signal.aborted) return;
      this.#found = after ? [...this.#found, ...page.items] : page.items;
      this.#next = page.next;
    } catch {
      if (controller.signal.aborted) return;
      if (!after) {
        this.#found = [];
        this.#next = null;
      }
    } finally {
      if (this.#inflight === controller) this.#fetching = false;
    }
  }
}

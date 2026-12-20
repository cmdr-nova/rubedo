import { SvelteMap } from 'svelte/reactivity';
import {
  configureSession,
  readSessionConfiguration,
  type SessionConfigurationResource,
} from '../api';
import { sessions } from '../sessions/sessions.svelte';
import type { LiveOutput } from '../settings/ui-settings.svelte';

export type SessionLiveOutputState = {
  /** The configuration validator this choice was read or saved with. */
  etag: string;
  /** Null follows the ui settings. */
  choice: LiveOutput | null;
  saving: boolean;
  error: string;
};

/**
 * Each session's own live output choice, read from its configuration and
 * saved back with If-Match. A save needs no idle session: the daemon applies
 * it at the next streamed delta.
 */
class SessionLiveOutput {
  #states = new SvelteMap<string, SessionLiveOutputState>();
  #revisions = new Map<string, number>();
  #apply: (resource: SessionConfigurationResource) => void;

  constructor(apply: (resource: SessionConfigurationResource) => void) {
    this.#apply = apply;
  }

  get(sessionId: string): SessionLiveOutputState | undefined {
    return this.#states.get(sessionId);
  }

  #bump(sessionId: string) {
    const revision = (this.#revisions.get(sessionId) ?? 0) + 1;
    this.#revisions.set(sessionId, revision);
    return revision;
  }

  #patch(sessionId: string, change: Partial<SessionLiveOutputState>) {
    const state = this.#states.get(sessionId) ?? {
      etag: '',
      choice: null,
      saving: false,
      error: '',
    };
    this.#states.set(sessionId, { ...state, ...change });
  }

  /** Reads the session's choice; a save that starts meanwhile wins. */
  async read(sessionId: string, signal?: AbortSignal) {
    const revision = this.#bump(sessionId);
    try {
      const read = await readSessionConfiguration(sessionId, signal);
      if (revision !== this.#revisions.get(sessionId)) return;
      this.#patch(sessionId, {
        etag: read.etag,
        choice: read.value.live_output ?? null,
        error: '',
      });
    } catch (error) {
      if (signal?.aborted || revision !== this.#revisions.get(sessionId))
        return;
      this.#patch(sessionId, {
        error: String((error as Error).message ?? error),
      });
    }
  }

  /** Saves a choice against the validator it was shown with. */
  async choose(sessionId: string, choice: LiveOutput | null) {
    const state = this.#states.get(sessionId);
    if (!state?.etag || state.saving || state.choice === choice) return;
    this.#bump(sessionId);
    this.#patch(sessionId, { saving: true, error: '' });
    try {
      const saved = await configureSession(
        sessionId,
        { live_output: choice },
        state.etag,
      );
      this.#apply(saved);
      this.#patch(sessionId, {
        etag: saved.etag,
        choice: saved.value.live_output ?? null,
        saving: false,
      });
    } catch (error) {
      this.#patch(sessionId, { saving: false });
      await this.read(sessionId);
      this.#patch(sessionId, {
        error: String((error as Error).message ?? error),
      });
    }
  }
}

export const sessionLiveOutput = new SessionLiveOutput((resource) =>
  sessions.applyConfiguration(resource),
);

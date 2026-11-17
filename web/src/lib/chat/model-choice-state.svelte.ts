import { SvelteMap } from 'svelte/reactivity';
import { ApiError, configureSession, type Choice } from '../api';
import { sessions } from '../sessions.svelte';
import {
  choiceQueue,
  chooseModel,
  finishChoice,
  observeChoice,
  retryChoice,
  startChoice,
  type PendingChoice,
} from './model-choice-queue';

// One in-memory configuration lane per session, shared by the docked chip,
// undocked header and inline meter. Pending/error/inflight survive relocation;
// a quiescent lane goes away after its last mounted picker releases it.
const lanes = new SvelteMap<string, ModelChoiceLane>();

/** The model the session is showing: a queued choice when one is waiting, else the session's own. */
export function shownModelFor(session: {
  id: string;
  model: string | null;
}): string | null {
  const pending = lanes.get(session.id)?.queue.pending?.choice;
  return pending ? pending.model : session.model;
}

class ModelChoiceLane {
  queue = $state.raw(choiceQueue('', false));
  owners = new Set<ModelChoiceBinding>();
  private completions = new WeakMap<
    PendingChoice,
    { owner: ModelChoiceBinding; close: (() => void) | undefined }
  >();

  constructor(
    readonly sessionId: string,
    busy: boolean,
  ) {
    this.queue = choiceQueue(sessionId, busy);
  }

  observe(busy: boolean) {
    this.queue = observeChoice(this.queue, this.sessionId, busy);
    this.pump();
  }

  choose(
    owner: ModelChoiceBinding,
    choice: Choice,
    closeAfter: boolean,
    close?: () => void,
  ) {
    this.queue = chooseModel(this.queue, choice, closeAfter);
    this.completions.set(this.queue.pending!, { owner, close });
    this.pump();
  }

  retry() {
    this.queue = retryChoice(this.queue);
    this.pump();
  }

  private pump() {
    // Retain unsaved intent without starting a new write while no picker is mounted.
    if (!this.owners.size) return;
    const started = startChoice(this.queue);
    if (started === this.queue) return;
    this.queue = started;
    void this.applyChoice(started.inflight!);
  }

  private async applyChoice(request: PendingChoice) {
    let failure: { code: string | null; message: string } | null = null;
    try {
      const saved = await configureSession(request.sessionId, request.choice);
      sessions.applyConfiguration(saved);
    } catch (error) {
      failure = {
        code: error instanceof ApiError ? error.code : null,
        message: String((error as Error).message ?? error),
      };
    }
    const ownsChoice = this.queue.pending === request;
    this.queue = finishChoice(this.queue, request, failure);
    const completion = this.completions.get(request);
    if (
      ownsChoice &&
      request.closeAfter &&
      (!failure || failure.code === 'session_busy') &&
      completion &&
      this.owners.has(completion.owner)
    ) {
      completion.close?.();
    }
    this.pump();
    this.prune();
  }

  release(owner: ModelChoiceBinding) {
    this.owners.delete(owner);
    // Released UI callbacks must not retain or later close the old component.
    for (const request of [this.queue.pending, this.queue.inflight]) {
      if (request && this.completions.get(request)?.owner === owner)
        this.completions.delete(request);
    }
    this.prune();
  }

  prune() {
    if (
      !this.owners.size &&
      !this.queue.pending &&
      !this.queue.inflight &&
      !this.queue.problem &&
      lanes.get(this.sessionId) === this
    )
      lanes.delete(this.sessionId);
  }
}

export interface ModelChoiceBinding {
  readonly sessionId: string;
  readonly lane: ModelChoiceLane;
  observe(busy: boolean): void;
  choose(choice: Choice, closeAfter: boolean, close?: () => void): void;
  retry(): void;
  release(): void;
}

export function acquireModelChoice(
  sessionId: string,
  busy: boolean,
): ModelChoiceBinding {
  let lane = lanes.get(sessionId);
  if (!lane) {
    lane = new ModelChoiceLane(sessionId, busy);
    lanes.set(sessionId, lane);
  }
  const shared = lane;
  const owner: ModelChoiceBinding = {
    sessionId,
    lane: shared,
    observe: (nextBusy) => {
      if (shared.owners.has(owner)) shared.observe(nextBusy);
    },
    choose: (choice, closeAfter, close) => {
      if (shared.owners.has(owner))
        shared.choose(owner, choice, closeAfter, close);
    },
    retry: () => {
      if (shared.owners.has(owner)) shared.retry();
    },
    release: () => shared.release(owner),
  };
  shared.owners.add(owner);
  shared.observe(busy);
  return owner;
}

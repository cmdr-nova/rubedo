import { browse, preflightMove, readMove, startMove, uuidv7, type Move, type TransferPreflight } from '../api';
import { bareHost, splitHost } from '../folderQuery';

// The one question a /cd to another host's folder asks (cli/internal/tui
// cd_question.go and cd_move.go): yes moves the whole session to that
// host's daemon, no moves only its kernel there, as /cd always did.

export const QUESTION = "Copy memory and move the agent to this machine's daemon?";
export const NOTE = "No runs only the model's python kernel remotely while its agent loop stays on this machine.";

const POLL_MS = 500;

export type Phase = 'asking' | 'moving' | 'moved' | 'failed';

export class CdQuestion {
  /** The folder, host:/absolute once the daemon has named it. */
  target = $state('');
  preflight = $state<TransferPreflight | null>(null);
  /** Why the move failed, or why the preflight could not say. */
  failure = $state('');
  phase = $state<Phase>('asking');
  move = $state<Move | null>(null);
  /** The highlight; `touched` keeps it where a key put it before the preflight answered. */
  yes = $state(false);
  touched = false;
  /** Put away while the daemon goes on moving; the chat shows a status line instead. */
  hidden = $state(false);
  #transferId = '';
  #controller = new AbortController();

  constructor(
    readonly sessionId: string,
    target: string,
  ) {
    this.target = target;
    void this.#check();
  }

  get host(): string {
    return this.preflight?.target_daemon.host || bareHost(splitHost(this.target)[0] ?? '');
  }

  get checking(): boolean {
    return !this.preflight && !this.failure && this.phase === 'asking';
  }

  get canMove(): boolean {
    return !!this.preflight?.available;
  }

  /** Why yes cannot be chosen, once that is known. */
  get unavailable(): string {
    return this.preflight?.reason || this.failure || `no albedo daemon answered on ${this.host}`;
  }

  /** What yes moves: the sessions, the bytes, and where it lands. */
  get facts(): string {
    const p = this.preflight!;
    const count = Math.max(1, p.sessions.length);
    const parts = [`${count} ${count === 1 ? 'session' : 'sessions'}`];
    if (p.bytes != null) parts.push(size(p.bytes));
    const home = p.target_daemon.home ? ` (${p.target_daemon.home})` : '';
    return `${parts.join(', ')} with memory and work items move to ${this.host}'s daemon${home}; this machine keeps a read-only record.`;
  }

  get progress(): string {
    const m = this.move;
    let state: string = !m || m.state === 'checking' ? 'checking' : m.state;
    if (m?.state === 'copying' && m.progress.bytes_total > 0) state = `copying ${size(m.progress.bytes_done)} of ${size(m.progress.bytes_total)}`;
    return m?.reason ? `${state} · ${m.reason}` : state;
  }

  /** The share of the bytes copied, while the copy is under way. */
  get share(): number | null {
    const p = this.move?.progress;
    if (!p || !p.bytes_total) return null;
    return this.move!.state === 'activating' ? 1 : Math.min(1, p.bytes_done / p.bytes_total);
  }

  toggle() {
    this.touched = true;
    if (this.canMove) this.yes = !this.yes;
  }

  /** Starts the move, or follows it again after a failure: a failed move takes a new transfer id, a failed request asks again under the same one. */
  async begin() {
    if (!this.#transferId || this.move?.state === 'failed') {
      this.#transferId = uuidv7();
      this.move = null;
    }
    this.phase = 'moving';
    this.failure = '';
    try {
      this.#took(await startMove(this.sessionId, this.#transferId, this.target));
    } catch (error) {
      this.#failed(`could not move this session: ${message(error)}`);
    }
  }

  close() {
    this.#controller.abort();
  }

  async #check() {
    const signal = AbortSignal.any([this.#controller.signal, AbortSignal.timeout(30_000)]);
    try {
      const [host, path] = splitHost(this.target);
      if (!path.startsWith('/')) {
        const listed = await browse(this.target);
        this.target = splitHost(listed.directory)[0] ? listed.directory : `${host}:${listed.directory}`;
      }
      const preflight = await preflightMove(this.sessionId, this.target, signal);
      this.preflight = preflight;
      this.yes = preflight.available && (this.yes || !this.touched);
    } catch (error) {
      if (this.#controller.signal.aborted) return;
      this.failure = `could not check ${this.host}: ${message(error)}`;
      this.yes = false;
    }
  }

  #took(move: Move) {
    if (this.#controller.signal.aborted) return;
    this.move = move;
    if (move.state === 'failed') return this.#failed(move.error?.detail || move.error?.code || 'the move failed');
    if (move.state === 'active') {
      this.phase = 'moved';
      this.hidden = false;
      return;
    }
    setTimeout(() => this.#poll(), POLL_MS);
  }

  async #poll() {
    if (this.#controller.signal.aborted || this.phase !== 'moving') return;
    try {
      this.#took(await readMove(this.#transferId, this.#controller.signal));
    } catch (error) {
      if (!this.#controller.signal.aborted) this.#failed(`could not move this session: ${message(error)}`);
    }
  }

  #failed(text: string) {
    this.phase = 'failed';
    this.hidden = false;
    this.failure = text;
  }
}

function message(error: unknown): string {
  return String((error as Error)?.message ?? error);
}

/** A byte count as a person reads it, as the terminal writes it. */
export function size(n: number): string {
  if (n < 1024) return `${n} B`;
  let value = n / 1024;
  let suffix = 'KiB';
  for (const next of ['MiB', 'GiB', 'TiB']) {
    if (value < 1024) break;
    value /= 1024;
    suffix = next;
  }
  return `${value.toFixed(1)} ${suffix}`;
}

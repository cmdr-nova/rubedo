// The daemon the guide's parts talk to: fixture answers through the client's
// own transport seam (api/transport.ts), so nothing leaves the page.
import {
  installApiTransport,
  type ApiSocket,
} from '../../src/lib/api/transport';
import { sessions } from './data';
import { answer } from './routes';

// Every answer carries a validator, so controls that save against one enable.
const json = (status: number, body: unknown) =>
  new Response(body === undefined ? null : JSON.stringify(body), {
    status,
    headers: { 'content-type': 'application/json', etag: '"guide"' },
  });

/** What a session's follow starts from: its status and last request's size. */
function snapshot(id: string | undefined) {
  const session = sessions.find((s) => s.id === id);
  return { status: session?.status, usage: session?.usage };
}

/** Paths asked for that no fixture answers, for whoever is adding one. */
export const unanswered = new Set<string>();

// One socket for every follow: a session gets a reset with its fixture
// status, the list is ready at once, and nothing else ever arrives.
class Socket implements ApiSocket {
  readyState = 0;
  onopen: (() => void) | null = null;
  onmessage: ((event: MessageEvent) => void) | null = null;
  onerror: (() => void) | null = null;
  onclose: (() => void) | null = null;

  constructor() {
    queueMicrotask(() => {
      this.readyState = 1;
      this.onopen?.();
    });
  }

  #say(value: unknown) {
    queueMicrotask(() =>
      this.onmessage?.(
        new MessageEvent('message', { data: JSON.stringify(value) }),
      ),
    );
  }

  send(data: string | ArrayBuffer | ArrayBufferView) {
    const request = JSON.parse(String(data)) as {
      key?: string;
      type: string;
      session_id?: string;
    };
    if (request.type === 'ping') return this.#say({});
    if (!request.key) return;
    if (request.type === 'sessions')
      return this.#say({
        key: request.key,
        batch: { events: [{ type: 'ready', data: {} }] },
      });
    if (request.type === 'session')
      this.#say({
        key: request.key,
        batch: {
          generation: 'fixture',
          cursor: 0,
          snapshot: snapshot(request.session_id),
          events: [{ type: 'reset', data: {} }],
        },
      });
  }

  close() {
    this.readyState = 3;
  }
}

installApiTransport({
  async fetch(path, init) {
    const url = new URL(path, 'http://fixture');
    const method = (init.method ?? 'GET').toUpperCase();
    const found = answer(method, url);
    if (found !== undefined) return json(200, found);
    unanswered.add(`${method} ${url.pathname}`);
    return json(404, {
      error: { code: 'not_found', message: 'not in the guide' },
    });
  },
  socket: () => new Socket(),
});

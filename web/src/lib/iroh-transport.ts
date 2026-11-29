import type { IrohClient, IrohRequest, IrohSocket } from '#albedo-iroh-web';
import { readSigner } from './pairing-key';
import type { ApiSocket, ApiTransport } from './transport';

const retryFirst = 500;
const retryMost = 15_000;
const maximumQueuedBytes = 1024 * 1024;

let loading: Promise<typeof import('#albedo-iroh-web')> | undefined;

export function loadIroh() {
  return (loading ??= start().catch((error: unknown) => {
    loading = undefined;
    throw error;
  }));
}

// Starting the module stays outside the import expression. Vite reports a
// failed import as a stale build, which reloads the page, and a browser that
// cannot start WebAssembly would reload forever.
async function start() {
  const module = await import('#albedo-iroh-web');
  await module.default();
  return module;
}

export async function connectSigner(id: string) {
  const module = await loadIroh();
  const signer = await readSigner(id);
  return module.connect(signer.host, id, signer.sign);
}

export type LinkState =
  'connecting' | 'connected' | 'offline' | 'revoked' | 'invalid-pairing';

export function grantDenied(error: unknown): boolean {
  return error instanceof Error && error.name === 'IrohGrantDenied';
}

export function invalidCredential(error: unknown): boolean {
  return error instanceof Error && error.name === 'IrohCredentialInvalid';
}

export class IrohTransport implements ApiTransport {
  #client?: IrohClient;
  #pending?: Promise<void>;
  #timer?: ReturnType<typeof setTimeout>;
  #delay = retryFirst;
  #state: LinkState = 'connecting';
  #closed = false;

  constructor(
    private readonly signer: string,
    private readonly onState: (state: LinkState) => void,
  ) {
    window.addEventListener('online', this.retry);
  }

  #report(state: LinkState) {
    if (this.#state === state) return;
    this.#state = state;
    this.onState(state);
  }

  retry = () => {
    if (
      !this.#closed &&
      !this.#client &&
      !this.#pending &&
      this.#state !== 'revoked' &&
      this.#state !== 'invalid-pairing'
    )
      void this.#connect();
  };

  close() {
    this.#closed = true;
    window.removeEventListener('online', this.retry);
    clearTimeout(this.#timer);
    this.#client?.close();
    this.#client = undefined;
  }

  #connect() {
    clearTimeout(this.#timer);
    this.#report('connecting');
    this.#pending = connectSigner(this.signer)
      .then((client) => {
        if (!client) return;
        if (this.#closed) {
          client.close();
          return;
        }
        this.#client = client;
        this.#delay = retryFirst;
        this.#report('connected');
        void client.closed().then(() => this.#lost(client));
      })
      .catch((error: unknown) => {
        if (!this.#closed) {
          if (grantDenied(error)) this.#report('revoked');
          else if (invalidCredential(error)) this.#report('invalid-pairing');
          else this.#reconnect();
        }
      })
      .finally(() => (this.#pending = undefined));
    return this.#pending;
  }

  #reconnect() {
    this.#report('offline');
    this.#timer = setTimeout(this.retry, this.#delay);
    this.#delay = Math.min(retryMost, this.#delay * 2);
  }

  #lost(client: IrohClient) {
    if (this.#closed || this.#client !== client) return;
    this.#client = undefined;
    client.close();
    this.#reconnect();
  }

  #available(): IrohClient {
    // Reconnecting never reissues an API operation.
    if (!this.#client) throw new Error('Not connected to your computer.');
    return this.#client;
  }

  async fetch(path: string, init: RequestInit): Promise<Response> {
    // Request normalizes headers and preserves the content type of a Blob.
    const input = new Request(new URL('/api', location.origin), init);
    // Read the bytes without looking at `Request.body` first. Firefox does
    // not have that property, so a check on it would drop every body there.
    const body = new Uint8Array(await input.arrayBuffer());
    input.signal.throwIfAborted();
    const client = this.#available();
    const request = client.request(
      input.method,
      path,
      JSON.stringify([...input.headers]),
      body,
    );
    return fetchResponse(request, input);
  }

  socket(path: string): ApiSocket {
    return new PairedSocket(() => this.#available().socket(path));
  }
}

async function fetchResponse(
  request: IrohRequest,
  input: Request,
): Promise<Response> {
  const signal = input.signal;
  let stopReading: (() => void) | undefined;
  let finished = false;
  function finish() {
    if (finished) return;
    finished = true;
    signal.removeEventListener('abort', abort);
    request.cancel();
  }
  function abort() {
    stopReading?.();
    finish();
  }
  signal.addEventListener('abort', abort, { once: true });
  try {
    signal.throwIfAborted();
    const { status, headers } = JSON.parse(await request.response()) as {
      status: number;
      headers: [string, string][];
    };
    signal.throwIfAborted();
    if (input.method === 'HEAD' || [204, 205, 304].includes(status)) {
      finish();
      return new Response(null, { status, headers });
    }
    const body = new ReadableStream<Uint8Array>(
      {
        start(controller) {
          stopReading = () => controller.error(signal.reason);
        },
        async pull(controller) {
          try {
            const chunk = await request.read();
            if (finished) return;
            if (chunk) controller.enqueue(chunk);
            else {
              stopReading = undefined;
              finish();
              controller.close();
            }
          } catch (error) {
            stopReading = undefined;
            if (finished) return;
            finish();
            controller.error(error);
          }
        },
        cancel() {
          stopReading = undefined;
          finish();
        },
      },
      { highWaterMark: 0 },
    );
    return new Response(body, { status, headers });
  } catch (error) {
    finish();
    signal.throwIfAborted();
    throw error;
  }
}

class PairedSocket implements ApiSocket {
  readyState: number = WebSocket.CONNECTING;
  onopen: ApiSocket['onopen'] = null;
  onmessage: ApiSocket['onmessage'] = null;
  onerror: ApiSocket['onerror'] = null;
  onclose: ApiSocket['onclose'] = null;

  #socket?: IrohSocket;
  #send = Promise.resolve();
  #queuedBytes = 0;

  constructor(open: () => IrohSocket) {
    // Give callers the same opportunity to attach handlers as a WebSocket.
    queueMicrotask(() => void this.#run(open));
  }

  async #run(open: () => IrohSocket) {
    try {
      if (this.readyState !== WebSocket.CONNECTING) return;
      const socket = open();
      this.#socket = socket;
      await socket.ready();
      if (this.readyState !== WebSocket.CONNECTING) return;
      this.readyState = WebSocket.OPEN;
      this.onopen?.();
      while (this.readyState === WebSocket.OPEN) {
        const data = await socket.read();
        if (this.readyState !== WebSocket.OPEN) return;
        if (data === undefined) {
          this.close();
          return;
        }
        this.onmessage?.(
          new MessageEvent('message', {
            data: typeof data === 'string' ? data : data.buffer,
          }),
        );
      }
    } catch {
      this.#fail();
    }
  }

  send(data: string | ArrayBuffer | ArrayBufferView) {
    if (this.readyState !== WebSocket.OPEN || !this.#socket) return;
    const bytes = typeof data === 'string' ? data.length * 3 : data.byteLength;
    if (this.#queuedBytes + bytes > maximumQueuedBytes) {
      this.#fail();
      return;
    }
    this.#queuedBytes += bytes;
    const message =
      typeof data === 'string'
        ? data
        : data instanceof ArrayBuffer
          ? new Uint8Array(data.slice(0))
          : new Uint8Array(
              data.buffer,
              data.byteOffset,
              data.byteLength,
            ).slice();
    const socket = this.#socket;
    this.#send = this.#send
      .then(async () => {
        if (this.readyState === WebSocket.OPEN) await socket.send(message);
      })
      .catch(() => this.#fail())
      .finally(() => (this.#queuedBytes -= bytes))
      .then(() => {});
  }

  #fail() {
    if (this.readyState === WebSocket.CLOSED) return;
    this.onerror?.();
    this.close();
  }

  close() {
    if (this.readyState === WebSocket.CLOSED) return;
    this.readyState = WebSocket.CLOSED;
    this.#socket?.close();
    // Like a native socket, deliver the close event after the current callback.
    queueMicrotask(() => this.onclose?.());
  }
}

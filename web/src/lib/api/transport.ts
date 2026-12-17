// Keep the gateway's HTTP and WebSocket behavior behind the same entry points
// used by a paired page. Only pairing installs an alternate transport.
export interface ApiSocket {
  readyState: number;
  onopen: (() => void) | null;
  onmessage: ((event: MessageEvent) => void) | null;
  onerror: (() => void) | null;
  onclose: (() => void) | null;
  send(data: string | ArrayBuffer | ArrayBufferView): void;
  close(): void;
}

export interface ApiTransport {
  fetch(path: string, init: RequestInit): Promise<Response>;
  socket(path: string): ApiSocket;
}

let transport: ApiTransport | undefined;
const lifecycle = new EventTarget();

export function onApiReconnect(fn: () => void) {
  lifecycle.addEventListener('connected', fn);
  return () => lifecycle.removeEventListener('connected', fn);
}

export function notifyApiConnected() {
  lifecycle.dispatchEvent(new Event('connected'));
}

export function installApiTransport(value: ApiTransport) {
  transport = value;
}

/** Whether requests go through a paired connection instead of the gateway. */
export function pairedTransport(): boolean {
  return transport !== undefined;
}

export function apiFetch(
  url: string,
  init: RequestInit = {},
): Promise<Response> {
  if (!transport) return fetch(url, init);
  if (!url.startsWith('/api/')) throw new Error('Invalid Albedo API path');
  return transport.fetch(url.slice(4), init);
}

export function openApiSocket(path: string): ApiSocket {
  if (transport) return transport.socket(path);
  const scheme = location.protocol === 'https:' ? 'wss:' : 'ws:';
  const socket = new WebSocket(`${scheme}//${location.host}/api${path}`);
  socket.binaryType = 'arraybuffer';
  // The transport reports the same events for both socket implementations.
  return socket as ApiSocket;
}

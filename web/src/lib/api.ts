import createClient, { type Middleware } from 'openapi-fetch';
import type { components, paths } from './api.gen';
import type { BrowserHandle } from './browser-view';
import { sessionListQuery, type SessionFilter } from './session-filter';
import { apiFetch } from './transport';

const activeSessionFollows = new Map<string, number>();
const compactionWaiters = new Map<
  string,
  Set<{ url: string; wake: () => void }>
>();

export function setSessionFollowActive(
  sessionId: string,
  connected: boolean,
): void {
  const count = activeSessionFollows.get(sessionId) ?? 0;
  const next = connected ? count + 1 : Math.max(0, count - 1);
  if (next === 0) activeSessionFollows.delete(sessionId);
  else activeSessionFollows.set(sessionId, next);
}

export function reportCompactionSettled(sessionId: string, url?: string): void {
  const waiters = compactionWaiters.get(sessionId);
  if (!waiters) return;
  for (const waiter of waiters) {
    if (!url || waiter.url === url) waiter.wake();
  }
}

function hasSessionFollow(sessionId: string): boolean {
  return (activeSessionFollows.get(sessionId) ?? 0) > 0;
}

function onCompactionSettled(
  sessionId: string,
  url: string,
  wake: () => void,
): () => void {
  let waiters = compactionWaiters.get(sessionId);
  if (!waiters) {
    waiters = new Set();
    compactionWaiters.set(sessionId, waiters);
  }
  const entry = { url, wake };
  waiters.add(entry);
  return () => {
    waiters.delete(entry);
    if (waiters.size === 0) compactionWaiters.delete(sessionId);
  };
}

type SettingsRevisionObserver = (group: string, etag: string) => void;
const settingsRevisionObservers = new Set<SettingsRevisionObserver>();

export function observeSettingsRevisions(
  observer: SettingsRevisionObserver,
): () => void {
  settingsRevisionObservers.add(observer);
  return () => {
    settingsRevisionObservers.delete(observer);
  };
}

function reportSettingsRevision(group: string, etag: string): void {
  if (group === 'providers' && etag !== providersRevision) {
    providersRevision = etag;
    clearCatalogCache();
  }
  for (const observer of settingsRevisionObservers) observer(group, etag);
}

export type Phase = components['schemas']['SessionStatus']['phase'];
export type CompactionProgress = components['schemas']['CompactionProgress'];

export type PromptSource = components['schemas']['PromptSource'];
export type PromptSet = components['schemas']['PromptSet'];
export type PromptMetadata = components['schemas']['PromptMetadata'];
export type SessionConfiguration =
  components['schemas']['SessionConfiguration'];
export type SessionConfigurationResource =
  components['schemas']['SessionConfigurationResource'];
export type Session = components['schemas']['SessionSummary'];
export type PreferencePatch = components['schemas']['PreferencePatch'];
export type SelectionPatch = components['schemas']['SelectionPatch'];
export type CompactionResult = components['schemas']['CompactionResult'];
export type CatalogCandidate = components['schemas']['CatalogCandidate'];

interface Page<T> {
  items: T[];
  next: string | null;
}

export class ApiError extends Error {
  constructor(
    readonly status: number,
    readonly code: string,
    message: string,
  ) {
    super(message);
  }
}

/** Sends an `/api` request; `apiFetch` sends it over the page's connection. */
export type Fetch = (url: string, init: RequestInit) => Promise<Response>;

// Keep relative `/api/...` paths and raw string/Blob bodies intact across
// Node tests (which have no `location`), Firefox (which lacks `Request.body`),
// and the paired iroh transport (whose Fetch expects a string path + init).
class ApiRequest {
  readonly url: string;
  readonly method: string;
  readonly headers: Headers;
  readonly body: BodyInit | undefined;
  readonly signal: AbortSignal | undefined;
  readonly init: RequestInit;

  constructor(url: string, init: RequestInit = {}) {
    this.url = url;
    this.method = (init.method ?? 'GET').toUpperCase();
    this.headers = new Headers(init.headers);
    this.body = init.body ?? undefined;
    this.signal = init.signal ?? undefined;
    this.init = init;
  }
}

function normalizeHeaders(
  raw: Headers | undefined,
  fakeLength: boolean,
): Headers {
  if (raw && typeof raw.get === 'function') {
    if (!fakeLength || raw.get('content-length') !== null) return raw;
    return {
      get: (name: string) =>
        name.toLowerCase() === 'content-length' ? '1' : raw.get(name),
      has: (name: string) =>
        name.toLowerCase() === 'content-length' ||
        (typeof raw.has === 'function'
          ? raw.has(name)
          : raw.get(name) !== null),
    } as unknown as Headers;
  }
  const headers = new Headers(raw);
  if (fakeLength && !headers.has('content-length')) {
    headers.set('content-length', '1');
  }
  return headers;
}

function normalizeResponse(response: Response): Response {
  const hasText = typeof response.text === 'function';
  if (response.headers && hasText) return response;
  return Object.assign(Object.create(response), {
    // Let openapi-fetch call response.json() on json-only test mocks so
    // reference identity from mock json() is preserved.
    headers: normalizeHeaders(response.headers, !hasText),
    ...(hasText
      ? {}
      : {
          text: async () => {
            const json = await response.json();
            return json === undefined ? '' : JSON.stringify(json);
          },
        }),
  });
}

function wrapFetch(fn: Fetch): (input: Request) => Promise<Response> {
  return async (input) => {
    const req = input as unknown as ApiRequest;
    const init: RequestInit = {
      ...req.init,
      method: req.method,
      headers: Object.fromEntries(req.headers.entries()),
      ...(req.body !== undefined ? { body: req.body } : {}),
      ...(req.signal ? { signal: req.signal } : {}),
    };
    return normalizeResponse(await fn(req.url, init));
  };
}

const middleware: Middleware = {
  onRequest({ request }) {
    if (
      request.method === 'PATCH' &&
      request.headers.get('content-type') === 'application/json'
    ) {
      request.headers.set('content-type', 'application/merge-patch+json');
    }
  },
  onResponse({ request, response }) {
    const path = request.url.split('?')[0].slice('/api'.length);
    if (
      response.ok &&
      request.method !== 'GET' &&
      request.method !== 'HEAD' &&
      (path.startsWith('/settings') ||
        path.startsWith('/auth') ||
        path.endsWith('/reload'))
    ) {
      clearCatalogCache();
    }
  },
};

export const apiClient = createClient<paths, 'application/json'>({
  baseUrl: '/api',
  headers: { accept: 'application/json' },
  Request: ApiRequest as unknown as typeof Request,
  fetch: wrapFetch(apiFetch),
  bodySerializer: (body: unknown) =>
    body instanceof Blob ? (body as unknown as string) : JSON.stringify(body),
});
apiClient.use(middleware);

// The daemon answers problems as RFC 9457 bodies; `albedo web` uses {error}.
export function apiProblem(response: Response, body?: unknown): ApiError {
  const record =
    body && typeof body === 'object' ? (body as Record<string, unknown>) : {};
  const problem = (
    record.error && typeof record.error === 'object' ? record.error : record
  ) as Record<string, unknown>;
  return new ApiError(
    response.status,
    typeof problem.code === 'string' ? problem.code : 'http_error',
    typeof problem.detail === 'string'
      ? problem.detail
      : typeof problem.title === 'string'
        ? problem.title
        : typeof problem.message === 'string'
          ? problem.message
          : response.statusText,
  );
}

export function unwrap<T>(result: {
  data?: T;
  error?: unknown;
  response: Response;
}): T {
  if (result.error !== undefined || !result.response.ok)
    throw apiProblem(result.response, result.error);
  return result.data as T;
}

async function requestRaw<T>(
  method: string,
  path: string,
  init: {
    query?: Record<string, unknown>;
    headers?: Record<string, string>;
    body?: unknown;
    signal?: AbortSignal;
  } = {},
): Promise<{ data: T; response: Response }> {
  const result = await apiClient.request(
    method.toLowerCase() as 'get',
    // Any GET path with query parameters types the untyped call.
    path as '/usage/quota/history',
    {
      ...(init.query ? { params: { query: init.query } } : {}),
      ...(init.headers ? { headers: init.headers } : {}),
      ...(init.body !== undefined ? { body: init.body as never } : {}),
      ...(init.signal ? { signal: init.signal } : {}),
    },
  );
  return { data: unwrap(result) as T, response: result.response };
}

/** Sends an arbitrary `/api` operation path (such as a declared slash-command binding). */
export async function sendRaw(
  method: string,
  path: string,
  init: {
    query?: Record<string, unknown>;
    headers?: Record<string, string>;
    body?: unknown;
    signal?: AbortSignal;
  } = {},
): Promise<unknown> {
  const { data } = await requestRaw(method, path, init);
  return data ?? null;
}

export type PairedBrowser = components['schemas']['IrohBrowser'];
type PairingInvitation = components['schemas']['IrohInvitation'];

/**
 * The listing, with the validator `changePairingAddresses` sends back.
 * `fetch` sends it over another connection than the page's.
 */
export async function pairingSettings(signal?: AbortSignal, fetch?: Fetch) {
  const result = await apiClient.GET('/server/iroh/browsers', {
    headers: { 'X-Albedo-Pairing': '1' },
    signal,
    ...(fetch ? { fetch: wrapFetch(fetch) } : {}),
  });
  return {
    ...unwrap(result),
    etag: result.response.headers.get('etag') ?? '',
  };
}

export async function createPairingInvitation(
  name: string,
): Promise<PairingInvitation> {
  return unwrap(
    await apiClient.POST('/server/iroh/invitations', {
      headers: { 'X-Albedo-Pairing': '1' },
      body: name ? { name } : {},
    }),
  );
}

export async function changePairedBrowser(
  id: string,
  name?: string,
): Promise<void> {
  const headers = { 'X-Albedo-Pairing': '1' };
  if (name === undefined) {
    unwrap(
      await apiClient.DELETE('/server/iroh/browsers/{signer_id}', {
        params: { path: { signer_id: id } },
        headers,
      }),
    );
    return;
  }
  unwrap(
    await apiClient.PATCH('/server/iroh/browsers/{signer_id}', {
      params: { path: { signer_id: id } },
      headers,
      body: { name },
    }),
  );
}

/**
 * Saves the pairing addresses. Null restores an address's default. The daemon
 * refuses the change when the addresses no longer match `etag`.
 */
/** The addresses now in effect, with the validator for the next change. */
export async function changePairingAddresses(
  etag: string,
  change: components['schemas']['IrohAddressPatch'],
  fetch?: Fetch,
) {
  const result = await apiClient.PATCH('/server/iroh', {
    params: { header: { 'If-Match': etag } },
    headers: { 'X-Albedo-Pairing': '1' },
    body: change,
    ...(fetch ? { fetch: wrapFetch(fetch) } : {}),
  });
  return {
    ...unwrap(result),
    etag: result.response.headers.get('etag') ?? '',
  };
}

export type PairingMove = components['schemas']['IrohMove'];

/**
 * Asks to move the relay from a paired browser. The answer is a pending move
 * to confirm through the new relay, or the addresses when nothing moved.
 */
export async function preparePairingMove(
  etag: string,
  relay: string | null,
): Promise<PairingMove | components['schemas']['IrohAddresses']> {
  return unwrap(
    await apiClient.POST('/server/iroh/moves', {
      params: { header: { 'If-Match': etag } },
      headers: { 'X-Albedo-Pairing': '1' },
      body: { relay },
    }),
  );
}

/**
 * Confirms the staged relay move `move` and gives the answer's status. Only a
 * request sent with `fetch` over a connection through the new relay commits
 * it. The status decides the outcome, so the body is not read: a body that
 * never finishes must not hide a committed move.
 */
export async function confirmPairingMove(
  move: string,
  fetch: Fetch,
  signal?: AbortSignal,
): Promise<number> {
  const result = await apiClient.POST('/server/iroh/moves/{move}', {
    params: { path: { move } },
    headers: { 'X-Albedo-Pairing': '1' },
    fetch: wrapFetch(fetch),
    parseAs: 'stream',
    signal,
  });
  const body = unwrap(result);
  body?.cancel().catch(() => {});
  return result.response.status;
}

export async function disablePairing(): Promise<void> {
  unwrap(
    await apiClient.DELETE('/server/iroh', {
      headers: { 'X-Albedo-Pairing': '1' },
    }),
  );
}

// Older sessions may lack either time; activity falls back to creation.
export async function listSessions(
  signal?: AbortSignal,
  options: {
    filter?: SessionFilter;
    search?: string;
    limit?: number;
    next?: string | null;
  } = {},
): Promise<Page<Session>> {
  const page = unwrap(
    await apiClient.GET('/sessions', {
      params: {
        query: {
          ...sessionListQuery(options.filter ?? {}),
          limit: options.limit ?? 200,
          ...(options.search ? { search: options.search.slice(0, 256) } : {}),
          ...(options.next ? { next: options.next } : {}),
        },
      },
      signal,
    }),
  ) as Page<Session>;
  return {
    next: page.next,
    items: page.items.map((session) => ({
      ...session,
      activity_at: session.activity_at ?? session.created_at,
    })),
  };
}

export type ContentPart = HistoryEntry['content'][number];

export type HistoryEntry = components['schemas']['HistoryEntry'];
export type MailMetadata = components['schemas']['MailMetadata'];

export type HistoryPage = components['schemas']['HistoryPage'];

/** A page of a session's transcript, oldest first: the newest page, or the one before or after a position. */
export async function readHistory(
  sessionId: string,
  at: { before?: number; after?: number; limit?: number } = {},
  signal?: AbortSignal,
): Promise<HistoryPage> {
  return unwrap(
    await apiClient.GET('/sessions/{session_id}/history', {
      params: {
        path: { session_id: sessionId },
        query: {
          limit: at.limit ?? 100,
          ...(at.before !== undefined ? { before: at.before } : {}),
          ...(at.after !== undefined ? { after: at.after } : {}),
        },
      },
      signal,
    }),
  ) as HistoryPage;
}

export type RequestRecord = components['schemas']['ProviderRequestRecord'];

/**
 * A page of a session's provider requests, oldest first: every model call
 * with its timing and tokens. `after` is a request's sequence.
 */
export async function readRequests(
  sessionId: string,
  after = 0,
  limit = 200,
  signal?: AbortSignal,
  since?: number,
): Promise<{ items: RequestRecord[]; next: string | null }> {
  return unwrap(
    await apiClient.GET('/sessions/{session_id}/requests', {
      params: {
        path: { session_id: sessionId },
        query: {
          after,
          limit,
          ...(since !== undefined ? { since_ms: since } : {}),
        },
      },
      signal,
    }),
  );
}

/** One session as the daemon has it now, without its history. */
export async function getSession(
  sessionId: string,
  signal?: AbortSignal,
): Promise<components['schemas']['Session']> {
  return unwrap(
    await apiClient.GET('/sessions/{session_id}', {
      params: { path: { session_id: sessionId }, query: { tail: 0 } },
      signal,
    }),
  );
}

export type ContextSummary = components['schemas']['ContextSummary'];

/** The prepared request's section summary, compaction threshold and window, without preparing a request. */
export async function getContextSummary(
  sessionId: string,
  signal?: AbortSignal,
): Promise<ContextSummary> {
  return unwrap(
    await apiClient.GET('/sessions/{session_id}/context', {
      params: { path: { session_id: sessionId } },
      signal,
    }),
  );
}

/** Compacts the session's model context now (optionally switching to `strategy` first). */
type CompactionReceipt = components['schemas']['CompactionReceipt'];
interface PendingCompaction {
  id: string;
  strategy?: string;
  observing?: Promise<CompactionResult>;
}
const pendingCompactions = new Map<string, PendingCompaction>();
/** How often a compaction a followed session will announce is read anyway. */
const FOLLOWED_COMPACTION_POLL = 10_000;

export async function readCompaction(
  sessionId: string,
  actionId: string,
): Promise<CompactionReceipt> {
  return unwrap(
    await apiClient.GET('/sessions/{session_id}/compactions/{action_id}', {
      params: { path: { session_id: sessionId, action_id: actionId } },
    }),
  );
}

export async function compactSession(
  sessionId: string,
  strategy?: string,
): Promise<CompactionResult> {
  let action = pendingCompactions.get(sessionId);
  if (action && action.strategy !== strategy)
    throw new Error(
      `Resolve compaction ${action.id} before changing its intent.`,
    );
  const resumed = !!action;
  if (!action) {
    action = { id: uuidv7(), strategy };
    pendingCompactions.set(sessionId, action);
  }
  if (action.observing) return action.observing;
  try {
    action.observing = observeCompaction(sessionId, action, resumed);
    return await action.observing;
  } catch (error) {
    if (error instanceof ApiError && error.code === 'identity_expired')
      throw new ApiError(
        error.status,
        error.code,
        `Compaction ${action.id} expired with an unknown outcome. Inspect the session before reloading this page to start a new compaction.`,
      );
    throw error;
  } finally {
    action.observing = undefined;
  }
}

async function observeCompaction(
  sessionId: string,
  action: PendingCompaction,
  resumed: boolean,
): Promise<CompactionResult> {
  const strategy = action.strategy;
  async function submit(): Promise<CompactionReceipt> {
    try {
      return unwrap(
        await apiClient.PUT('/sessions/{session_id}/compactions/{action_id}', {
          params: { path: { session_id: sessionId, action_id: action.id } },
          body: strategy ? { strategy } : {},
        }),
      );
    } catch (error) {
      if (error instanceof ApiError && error.status < 500) {
        if (error.code !== 'identity_expired')
          pendingCompactions.delete(sessionId);
        throw error;
      }
      return readCompaction(sessionId, action.id);
    }
  }
  const url = `/sessions/${sessionId}/compactions/${action.id}`;
  let wake = () => {};
  let notified = false;
  const stopListening = onCompactionSettled(sessionId, url, () => {
    notified = true;
    wake();
  });
  try {
    let receipt: CompactionReceipt;
    if (resumed) {
      try {
        receipt = await readCompaction(sessionId, action.id);
      } catch (error) {
        if (!(
          error instanceof ApiError &&
          error.status === 404 &&
          error.code === 'compaction_unknown'
        ))
          throw error;
        receipt = await submit();
      }
    } else {
      receipt = await submit();
    }
    function validateReceipt(value: CompactionReceipt) {
      if (
        value.id !== action.id ||
        value.session_id !== sessionId ||
        !['running', 'completed', 'interrupted'].includes(value.state) ||
        (value.state === 'completed') !== !!value.result
      )
        throw new Error(
          'Invalid compaction receipt. Retry to resolve the same action.',
        );
    }
    validateReceipt(receipt);
    const deadline = Date.now() + 200_000;
    let delay = 200;
    while (receipt.state === 'running') {
      const remaining = deadline - Date.now();
      if (remaining <= 0)
        throw new Error(
          `Compaction ${action.id} is still unresolved. Retry to read the same action.`,
        );
      if (!notified) {
        // A followed session announces the settled action. A slow poll still
        // catches an interruption that sends no notice, such as when the
        // session's owner stops.
        const followed = hasSessionFollow(sessionId);
        await new Promise<void>((resolve) => {
          const timer = setTimeout(
            resolve,
            Math.min(followed ? FOLLOWED_COMPACTION_POLL : delay, remaining),
          );
          wake = () => {
            clearTimeout(timer);
            resolve();
          };
        });
        if (!followed) delay = Math.min(2000, delay * 2);
      }
      notified = false;
      receipt = await readCompaction(sessionId, action.id);
      validateReceipt(receipt);
    }
    if (pendingCompactions.get(sessionId) === action)
      pendingCompactions.delete(sessionId);
    if (receipt.state === 'interrupted' || !receipt.result)
      throw new Error(
        `Compaction ${action.id} was interrupted. Inspect context before starting another action.`,
      );
    return receipt.result;
  } finally {
    stopListening();
  }
}

/** Reloads a session's active extension composition so saved selection changes take effect. */
export async function reloadSession(
  sessionId: string,
  target: 'session' | 'models' | 'both' = 'session',
): Promise<components['schemas']['ReloadResult']> {
  return unwrap(
    await apiClient.POST('/sessions/{session_id}/reload', {
      params: { path: { session_id: sessionId } },
      body: { target },
    }),
  ) as components['schemas']['ReloadResult'];
}

export type GlobalExtension = components['schemas']['GlobalExtension'];

export type WebSearchProvider = components['schemas']['WebSearchProvider'];
export type WebSearchChange =
  components['schemas']['WebSearchProviderChangeRequest']['change'];

/** Web search providers in the order a search tries them (global, in
 * extensions.json). 404 means the web-search extension is off. */
export async function listWebSearchProviders(
  signal?: AbortSignal,
): Promise<WebSearchProvider[]> {
  const page = unwrap(
    await apiClient.GET('/extensions/web-search/providers', { signal }),
  );
  return page.items.map((item) => item.value);
}

/** Moves one provider a place up or down, or turns it on or off. A move past
 * either end leaves the order as it was. */
export async function changeWebSearchProvider(
  name: string,
  change: WebSearchChange,
): Promise<WebSearchProvider> {
  const result = unwrap(
    await apiClient.POST('/extensions/web-search/providers/{name}', {
      params: { path: { name } },
      body: { change },
    }),
  );
  return result.resource.value;
}

/** Installed extensions and resolved global defaults; no session is selected or changed. */
export async function listGlobalExtensions(
  signal?: AbortSignal,
): Promise<GlobalExtension[]> {
  return (await readExtensionSettings(signal)).value.inventory;
}

/** The extension defaults, the installed extensions they resolve to, and the
 * validator for saving the defaults, from one read. */
async function readExtensionSettings(signal?: AbortSignal): Promise<{
  value: components['schemas']['ExtensionSettingsRead'];
  etag: string;
}> {
  const result = await apiClient.GET('/settings/extensions', { signal });
  const value = unwrap(result);
  if (!Array.isArray(value.inventory))
    throw new Error('The daemon sent a malformed global extension inventory.');
  return { value, etag: result.response.headers.get('etag') ?? '' };
}

export async function listCompactionExtensions(
  sessionId: string,
  signal?: AbortSignal,
): Promise<CatalogCandidate[]> {
  return (await sessionCatalog(sessionId, signal)).filter((c) =>
    c.extension?.plugins.some((plugin) =>
      ['compaction', 'notes'].includes(plugin),
    ),
  );
}

export interface ExtensionChoices {
  candidates: CatalogCandidate[];
  sessionETag: string;
  globalETag: string;
}

/** Every extension candidate in a session's catalog. */
async function sessionCatalog(
  sessionId: string,
  signal?: AbortSignal,
): Promise<CatalogCandidate[]> {
  const candidates: CatalogCandidate[] = [];
  let next: string | null = null;
  do {
    const page: components['schemas']['Catalog'] = unwrap(
      await apiClient.GET('/sessions/{session_id}/catalog', {
        params: {
          path: { session_id: sessionId },
          query: {
            kind: 'extensions',
            limit: 200,
            ...(next ? { next } : {}),
          },
        },
        signal,
      }),
    );
    if (page.discovery_failure) throw new Error(page.discovery_failure.detail);
    candidates.push(...(page.discovery?.candidates ?? []));
    next = page.discovery?.next ?? null;
  } while (next);
  return candidates;
}

async function readETag(
  call: Promise<{
    data?: ReadableStream<Uint8Array> | null;
    error?: unknown;
    response: Response;
  }>,
): Promise<string | null> {
  const result = await call;
  const body = unwrap(result);
  // These callers only need the validator. Release the response stream even
  // when a transport waits for the reader before pulling any body bytes.
  void body?.cancel().catch(() => {});
  return result.response.headers.get('etag');
}

/** The installed extensions and the validators for the two choice columns.
 * Without a session only the global column exists (see `globalExtensionChoices`). */
export async function extensionChoices(
  sessionId?: string,
  signal?: AbortSignal,
): Promise<ExtensionChoices> {
  if (sessionId === undefined) return globalExtensionChoices(signal);
  const [configuration, settings] = await Promise.all([
    readETag(
      apiClient.GET('/sessions/{session_id}/configuration', {
        params: { path: { session_id: sessionId } },
        parseAs: 'stream',
        signal,
      }),
    ),
    readExtensionSettings(signal),
  ]);
  const candidates = await sessionCatalog(sessionId, signal);
  return {
    candidates,
    sessionETag: configuration ?? '',
    globalETag: settings.etag,
  };
}

/** Global choices with their validator, with no session selected or changed.
 * The rows come from the daemon's global inventory, shaped like catalog
 * candidates with no override. The inventory carries no shelf, summary or
 * tools, so those are borrowed from the first session's catalog when there is
 * one (read-only: the metadata describes the extension, not the session);
 * without a session every row sits on the builtins shelf. The validator comes
 * with the inventory it describes. */
async function globalExtensionChoices(
  signal?: AbortSignal,
): Promise<ExtensionChoices> {
  const settings = await readExtensionSettings(signal);
  const inventory = settings.value.inventory;
  const [session] = (await listSessions(signal)).items;
  const described = new Map<string, CatalogCandidate['extension']>();
  if (session)
    for (const candidate of await sessionCatalog(session.id, signal).catch(
      () => [],
    ))
      described.set(candidate.id, candidate.extension);
  const candidates: CatalogCandidate[] = inventory.map((item) => ({
    id: item.id,
    kind: 'extension',
    title: item.title ?? item.id,
    description: item.description,
    source: '',
    resolved_source: null,
    preference_key: item.id,
    valid: !item.quarantined,
    eligible: !item.quarantined,
    effective_enabled: item.enabled,
    global_preference: item.enabled,
    session_override: null,
    shadowed_by: null,
    dependencies: item.requires,
    quarantined: item.quarantined,
    diagnostic:
      item.diagnostic === null
        ? null
        : { code: 'candidate_unavailable', detail: item.diagnostic },
    extension: described.get(item.id) ?? null,
  }));
  return {
    candidates,
    sessionETag: '',
    globalETag: settings.etag,
  };
}

/** Saves against the choices on screen; stale choices are never retried. A
 * session is needed only for the session scope. */
export async function selectExtensions(
  sessionId: string | undefined,
  scope: 'global' | 'session',
  choices: Record<string, boolean | null>,
  etag: string,
): Promise<unknown> {
  if (scope === 'global') {
    const change = unwrap(
      await apiClient.PATCH('/settings/extensions', {
        params: { header: { 'If-Match': etag } },
        body: { defaults: choices },
      }),
    );
    reportSettingsRevision('extensions', change.resource.etag);
    return change;
  }
  return unwrap(
    await apiClient.PATCH('/sessions/{session_id}/configuration', {
      params: {
        path: { session_id: sessionId! },
        header: { 'If-Match': etag },
      },
      body: { selection: { extensions: choices } },
    }),
  );
}

/** The sessions a session started: its child agents, with their own status. */
export async function listChildren(
  sessionId: string,
  signal?: AbortSignal,
): Promise<Session[]> {
  const page = unwrap(
    await apiClient.GET('/sessions', {
      params: { query: { parent_id: sessionId, limit: 200 } },
      signal,
    }),
  );
  return page.items;
}

/** A whole family: the root session and every agent under it, however deep, with their own status. */
export async function listFamily(
  rootId: string,
  signal?: AbortSignal,
): Promise<Session[]> {
  const page = unwrap(
    await apiClient.GET('/sessions', {
      params: { query: { family_id: rootId, limit: 200 } },
      signal,
    }),
  );
  return page.items;
}

/**
 * Stored content fields of one or more entries (`id` or `id:field`), in one
 * walk: one request per byte budget rather than per entry. The route answers
 * a repeated selector twice, which would double its fields, so each is asked
 * for once.
 */
export async function readContentBatch(
  sessionId: string,
  specs: string[],
  signal?: AbortSignal,
): Promise<Map<string, Record<string, string>>> {
  const entries = [...new Set(specs)].join(',');
  const fields = new Map<string, Record<string, string>>();
  let next: string | null = null;
  do {
    const page: components['schemas']['EntryContentBatch'] = unwrap(
      await apiClient.GET('/sessions/{session_id}/history/content', {
        params: {
          path: { session_id: sessionId },
          query: {
            entries,
            ...(next ? { next } : {}),
          },
        },
        signal,
      }),
    );
    for (const part of page.parts) {
      const entry = fields.get(part.entry_id) ?? {};
      entry[part.field] = (entry[part.field] ?? '') + part.text;
      fields.set(part.entry_id, entry);
    }
    next = page.next;
  } while (next);
  return fields;
}

/**
 * Puts text on the clipboard. Over plain http from another device the page
 * is not a secure context and has no Clipboard API, so it falls back to the
 * older copy command.
 */
export async function copyText(text: string): Promise<void> {
  if (navigator.clipboard) return navigator.clipboard.writeText(text);
  const field = Object.assign(document.createElement('textarea'), {
    value: text,
  });
  field.style.cssText = 'position:fixed;opacity:0';
  document.body.append(field);
  field.select();
  const copied = document.execCommand('copy');
  field.remove();
  if (!copied) throw new Error('copying is not available here');
}

/** A UUIDv7: the daemon keys inputs by one, so a retried send is the same send. */
export function uuidv7(): string {
  const bytes = crypto.getRandomValues(new Uint8Array(16));
  let time = Date.now();
  for (let i = 5; i >= 0; i--) {
    bytes[i] = time % 256;
    time = Math.floor(time / 256);
  }
  bytes[6] = (bytes[6] & 0x0f) | 0x70;
  bytes[8] = (bytes[8] & 0x3f) | 0x80;
  const hex = [...bytes]
    .map((byte) => byte.toString(16).padStart(2, '0'))
    .join('');
  return `${hex.slice(0, 8)}-${hex.slice(8, 12)}-${hex.slice(12, 16)}-${hex.slice(16, 20)}-${hex.slice(20)}`;
}

/**
 * Stops the session's running turn and any inputs waiting behind it, and
 * returns the ids of the inputs it cancelled. The daemon resolves the current
 * run and inputs when it handles the request.
 */
export async function interruptSession(sessionId: string): Promise<string[]> {
  const stopped = unwrap(
    await apiClient.POST('/sessions/{session_id}/interrupt', {
      params: { path: { session_id: sessionId } },
      body: {},
    }),
  );
  return stopped.cancelled_input_ids;
}

/** One background job as the kernel's job book keeps it; times are wall-clock milliseconds. */
export type ShellCommand = components['schemas']['ShellCommand'];

/** Runs a human-authored shell command through the daemon, with a retry-stable id. */
export async function submitShellCommand(
  sessionId: string,
  id: string,
  command: string,
): Promise<ShellCommand> {
  return unwrap(
    await apiClient.PUT('/sessions/{session_id}/shell-commands/{command_id}', {
      params: { path: { session_id: sessionId, command_id: id } },
      body: { command },
    }),
  ).shell_command;
}

export async function getShellCommand(
  sessionId: string,
  id: string,
  signal?: AbortSignal,
): Promise<ShellCommand> {
  return unwrap(
    await apiClient.GET('/sessions/{session_id}/shell-commands/{command_id}', {
      params: { path: { session_id: sessionId, command_id: id } },
      signal,
    }),
  ).shell_command;
}

export async function stopShellCommand(
  sessionId: string,
  id: string,
): Promise<ShellCommand> {
  return unwrap(
    await apiClient.POST(
      '/sessions/{session_id}/shell-commands/{command_id}/stop',
      {
        params: { path: { session_id: sessionId, command_id: id } },
      },
    ),
  ).shell_command;
}

export async function readShellOutput(
  sessionId: string,
  id: string,
  offset: number,
  signal?: AbortSignal,
  limit = 65536,
): Promise<{ text: string; next_offset: number | null }> {
  return unwrap(
    await apiClient.GET(
      '/sessions/{session_id}/shell-commands/{command_id}/output',
      {
        params: {
          path: { session_id: sessionId, command_id: id },
          query: { offset, limit },
        },
        signal,
      },
    ),
  );
}

/** One side question exchange: a question asked beside the session's turn, with its answer when it lands. */
export type SideQuestion = components['schemas']['SideQuestion'];

/** Asks a side question with a retry-stable id; the same id and question answer the current exchange and start nothing. */
export async function askSideQuestion(
  sessionId: string,
  questionId: string,
  question: string,
): Promise<SideQuestion> {
  return unwrap(
    await apiClient.PUT('/sessions/{session_id}/side-questions/{question_id}', {
      params: { path: { session_id: sessionId, question_id: questionId } },
      body: { question },
    }),
  ).side_question;
}

export async function patchSideQuestion(
  sessionId: string,
  questionId: string,
  dismissed: boolean,
): Promise<SideQuestion> {
  return unwrap(
    await apiClient.PATCH(
      '/sessions/{session_id}/side-questions/{question_id}',
      {
        params: { path: { session_id: sessionId, question_id: questionId } },
        body: { dismissed },
      },
    ),
  ).side_question;
}

export async function cancelSideQuestion(
  sessionId: string,
  questionId: string,
): Promise<SideQuestion> {
  return unwrap(
    await apiClient.POST(
      '/sessions/{session_id}/side-questions/{question_id}/cancel',
      {
        params: { path: { session_id: sessionId, question_id: questionId } },
        body: {},
      },
    ),
  ).side_question;
}

/**
 * Creates the session a side question continues in, under a caller-chosen
 * id, so a repeated press retries the same creation. A lost response is
 * answered from the created session only when its recorded intent matches.
 */
export async function continueSideQuestion(
  sourceSessionId: string,
  questionId: string,
  newSessionId: string,
): Promise<components['schemas']['Session']> {
  try {
    return unwrap(
      await apiClient.PUT('/sessions/{session_id}', {
        params: {
          path: { session_id: newSessionId },
          header: { 'If-None-Match': '*' },
        },
        body: {
          kind: 'side_question',
          source_session_id: sourceSessionId,
          side_question_id: questionId,
          name: null,
        },
      }),
    );
  } catch (error) {
    const existing = await getSession(newSessionId).catch(() => null);
    const submitted = existing?.creation?.submitted;
    if (
      existing &&
      submitted?.kind === 'side_question' &&
      submitted.source_session_id === sourceSessionId &&
      submitted.side_question_id === questionId
    )
      return existing;
    throw error;
  }
}

let sideQuestionsSupport: Promise<boolean> | undefined;

/** Whether the daemon offers side questions (`side_questions` capability); read once per page. */
export function sideQuestionsSupported(): Promise<boolean> {
  return (sideQuestionsSupport ??= apiClient
    .GET('/server')
    .then(unwrap)
    .then(
      (server) => (server.capabilities.side_questions ?? 0) >= 2,
      () => {
        sideQuestionsSupport = undefined;
        return false;
      },
    ));
}

/** The API digest the daemon reports, or null when it predates the field. */
export async function readApiDigest(
  signal?: AbortSignal,
): Promise<string | null> {
  const server = unwrap(await apiClient.GET('/server', { signal }));
  return server.api_digest ?? null;
}

export type Job = components['schemas']['JobRecord'];

/** A page of a job's output: the bytes from `offset` to `next_offset`, cut on characters. */
export type JobPage = components['schemas']['JobOutputPage'];

/** The session's jobs, newest first, finished ones too while the kernel keeps their output. */
export async function listJobs(
  sessionId: string,
  signal?: AbortSignal,
): Promise<Job[]> {
  return unwrap(
    await apiClient.GET('/extensions/run/sessions/{session_id}/jobs/recent', {
      params: { path: { session_id: sessionId } },
      signal,
    }),
  ).items;
}

/** The browsers the session's kernel registered with the browser extension, without their endpoints. */
export async function listBrowsers(
  sessionId: string,
  signal?: AbortSignal,
): Promise<BrowserHandle[]> {
  return unwrap(
    await apiClient.GET('/extensions/browser/sessions/{session_id}', {
      params: { path: { session_id: sessionId } },
      signal,
    }),
  ).browsers;
}

/** Every session whose kernel holds a browser to watch, in one request. */
export async function listBrowserSessions(
  signal?: AbortSignal,
): Promise<string[]> {
  return unwrap(await apiClient.GET('/extensions/browser/sessions', { signal }))
    .sessions;
}

/** A page of a job's output: from `offset`, or the last page when there is none. */
export async function readJobOutput(
  sessionId: string,
  jobId: string,
  offset?: number,
  signal?: AbortSignal,
): Promise<JobPage> {
  return unwrap(
    await apiClient.GET(
      '/extensions/run/sessions/{session_id}/jobs/{job_id}/output',
      {
        params: {
          path: { session_id: sessionId, job_id: jobId },
          query: {
            limit: 65536,
            ...(offset !== undefined ? { offset } : {}),
          },
        },
        signal,
      },
    ),
  );
}

/** Stops the job's process group; the kernel answers once it is gone. */
export async function stopJob(sessionId: string, jobId: string): Promise<void> {
  unwrap(
    await apiClient.POST(
      '/extensions/run/sessions/{session_id}/jobs/{job_id}/stop',
      {
        params: { path: { session_id: sessionId, job_id: jobId } },
      },
    ),
  );
}

/** A folder sessions have worked in, most used first. */
export type RecentWorkspace = components['schemas']['RecentWorkspace'];

export type Directory = components['schemas']['WorkspaceDirectory'];

export async function recentWorkspaces(
  worktree: boolean | undefined,
  signal: AbortSignal,
): Promise<RecentWorkspace[]> {
  const page = unwrap(
    await apiClient.GET('/workspaces', {
      params: {
        query: {
          limit: 200,
          ...(worktree !== undefined ? { worktree } : {}),
        },
      },
      signal,
    }),
  ) as Page<RecentWorkspace>;
  return page.items;
}

export async function browse(location: string): Promise<Directory> {
  return unwrap(
    await apiClient.GET('/workspaces', {
      params: { query: { location, limit: 200 } },
    }),
  ) as Directory;
}

/** A folder's directories and files, for the diff client's tree: its pages read in turn, at most `cap` entries. */
export async function browseFiles(
  location: string,
  cap = 2000,
  signal?: AbortSignal,
): Promise<Directory> {
  const first = unwrap(
    await apiClient.GET('/workspaces', {
      params: { query: { location, include: 'files', limit: 200 } },
      signal,
    }),
  ) as Directory;
  const items = [...first.items];
  for (let next = first.next; next && items.length < cap;) {
    const page = unwrap(
      await apiClient.GET('/workspaces', {
        params: { query: { location, include: 'files', limit: 200, next } },
        signal,
      }),
    ) as Directory;
    items.push(...page.items);
    next = page.next;
  }
  return { ...first, items };
}

/** One text file on the machine of the session's workspace. */
export type FileText = components['schemas']['SessionFile'];

export async function readFile(
  sessionId: string,
  path: string,
  signal?: AbortSignal,
): Promise<FileText> {
  return unwrap(
    await apiClient.GET('/sessions/{session_id}/files', {
      params: { path: { session_id: sessionId }, query: { path } },
      signal,
    }),
  );
}

/** What the session's checkout changed, against HEAD (`uncommitted`) or where its branch left its upstream. */
export type CheckoutBase =
  components['schemas']['CheckoutChanges']['base']['spec'];
export type CheckoutFile = components['schemas']['ChangedFile'];
export type CheckoutChanges = components['schemas']['CheckoutChanges'];

/**
 * The checkout's changes, or null when they are the ones `etag` names: a
 * window following a working session asks every few seconds, and an
 * unchanged answer costs no body.
 */
export async function readChanges(
  sessionId: string,
  base: CheckoutBase,
  etag?: string,
  signal?: AbortSignal,
): Promise<{ etag: string; changes: CheckoutChanges } | null> {
  const { data, error, response } = await apiClient.GET(
    '/sessions/{session_id}/changes',
    {
      params: {
        path: { session_id: sessionId },
        query: { base },
        ...(etag ? { header: { 'If-None-Match': etag } } : {}),
      },
      signal,
    },
  );
  if (response.status === 304) return null;
  if (error !== undefined || !response.ok) throw apiProblem(response, error);
  return {
    etag: response.headers.get('etag') ?? '',
    changes: data!,
  };
}

/** The ssh hosts the daemon knows of: ones sessions worked on and its ssh config's, with their cached probe state. */
export async function knownHosts(): Promise<components['schemas']['Host'][]> {
  return unwrap(
    await apiClient.GET('/hosts', {
      params: { query: { limit: 200 } },
    }),
  ).items;
}

/** A provider profile: an account and endpoint, with the model and effort a new session starts on. */
export type Profile = Pick<
  components['schemas']['ProviderProfile'],
  'extension' | 'endpoint' | 'model' | 'effort'
> & { id: string };

const CATALOG_TTL_MS = 10_000;
let providersRevision = '';
type ProfilesResult = { fallback: string | null; profiles: Profile[] };
let cachedProfiles: { value: ProfilesResult; at: number } | null = null;
let inflightProfiles: Promise<ProfilesResult> | null = null;
const cachedModels = new Map<string, { value: Model[]; at: number }>();
const inflightModels = new Map<string, Promise<Model[]>>();

function clearCatalogCache() {
  cachedProfiles = null;
  cachedModels.clear();
}

function modelCacheKey(profile: string, sessionId?: string, initial = false) {
  return JSON.stringify([profile, sessionId ?? '', initial]);
}

/** Last read profile list when already fetched, for painting pickers without a spinner. */
export function peekProfiles(): ProfilesResult | null {
  return cachedProfiles?.value ?? null;
}

/** Last read model catalogue for `profile` when already fetched. */
export function peekModels(
  profile: string,
  sessionId?: string,
  initial = false,
): Model[] | null {
  return (
    cachedModels.get(modelCacheKey(profile, sessionId, initial))?.value ?? null
  );
}

export function profiles(): Promise<ProfilesResult> {
  if (cachedProfiles && Date.now() - cachedProfiles.at < CATALOG_TTL_MS)
    return Promise.resolve(cachedProfiles.value);
  if (inflightProfiles) return inflightProfiles;
  inflightProfiles = apiClient
    .GET('/settings/providers')
    .then(unwrap)
    .then((providers) => {
      const list = Object.entries(providers.profiles).map(([id, profile]) => ({
        ...profile,
        id,
      }));
      const result: ProfilesResult = {
        fallback: providers.default_profile,
        profiles: list.sort((a, b) => a.id.localeCompare(b.id)),
      };
      cachedProfiles = { value: result, at: Date.now() };
      return result;
    })
    .finally(() => {
      inflightProfiles = null;
    });
  return inflightProfiles;
}

export type Model = components['schemas']['Model'];

/** A profile's whole catalogue, every page of it. */
export function models(
  profile: string,
  sessionId?: string,
  initial = false,
): Promise<Model[]> {
  const key = modelCacheKey(profile, sessionId, initial);
  const cached = cachedModels.get(key);
  if (cached && Date.now() - cached.at < CATALOG_TTL_MS)
    return Promise.resolve(cached.value);
  const pending = inflightModels.get(key);
  if (pending) return pending;
  const load = (async () => {
    const items: Model[] = [];
    let next: string | null = null;
    do {
      const page = unwrap(
        await apiClient.GET('/models', {
          params: {
            query: {
              provider_profile: profile,
              ...(sessionId ? { session: sessionId } : {}),
              ...(initial ? { initial: 'true' as const } : {}),
              ...(next ? { next } : {}),
            },
          },
        }),
      ) as Page<Model>;
      items.push(...page.items);
      next = page.next;
    } while (next);
    cachedModels.set(key, { value: items, at: Date.now() });
    return items;
  })().finally(() => {
    inflightModels.delete(key);
  });
  inflightModels.set(key, load);
  return load;
}

/** The models an extension offers before any profile uses it, as the TUI's new-profile flow lists them. */
export async function providerModels(
  extension: string,
  endpoint?: string,
): Promise<Model[]> {
  const items: Model[] = [];
  let next: string | null = null;
  do {
    const page = unwrap(
      await apiClient.GET('/models', {
        params: {
          query: {
            provider: extension,
            ...(endpoint ? { endpoint } : {}),
            ...(next ? { next } : {}),
          },
        },
      }),
    ) as Page<Model>;
    items.push(...page.items);
    next = page.next;
  } while (next);
  return items;
}

export type Choice = Pick<
  components['schemas']['SessionConfiguration'],
  'provider_profile' | 'model' | 'effort'
> & { cyber_access?: null | 'daybreak_blue' };

export type Persona = components['schemas']['PersonaMetadata'];
export type PersonaCompaction =
  components['schemas']['PersonaCompactionPolicy'];
export type PersonaDetail = components['schemas']['PersonaDefinition'];
export type PersonaWrite = components['schemas']['PersonaWrite'];
export type PersonaReloadResult = components['schemas']['PersonaReloadResult'];

/** Bind a loaded catalog definition to an immutable, generic prompt value. */
export function promptsForPersona(persona: PersonaDetail): PromptSet {
  return {
    system: persona.instructions.trim() ? persona.instructions : null,
    compaction: persona.compaction ?? null,
    sources: [
      {
        name: persona.name,
        path: persona.source,
        workspace: persona.workspace,
        id: persona.id,
        revision: persona.revision,
      },
    ],
  };
}

/** Map opt-in catalog defaults without guessing a profile for legacy model IDs. */
export function defaultsForPersona(
  persona: Pick<PersonaDetail, 'model' | 'effort'>,
): Pick<SessionConfigPatch, 'provider_profile' | 'model' | 'effort'> {
  const defaults: Pick<
    SessionConfigPatch,
    'provider_profile' | 'model' | 'effort'
  > = {};
  if (persona.model) {
    const slash = persona.model.indexOf('/');
    if (slash > 0) {
      defaults.provider_profile = persona.model.slice(0, slash);
      defaults.model = persona.model.slice(slash + 1);
    } else {
      defaults.model = persona.model;
    }
  }
  if (persona.effort != null) defaults.effort = persona.effort;
  return defaults;
}

export async function personas(workspace: string): Promise<Persona[]> {
  const { data } = await requestRaw<{ items: Persona[] }>(
    'GET',
    '/extensions/personas/items',
    { query: { workspace } },
  );
  return data.items;
}
export async function personaWithEtag(
  workspace: string,
  id: string,
): Promise<{ value: PersonaDetail; etag: string }> {
  const { data, response } = await requestRaw<PersonaDetail>(
    'GET',
    `/extensions/personas/items/${encodeURIComponent(id)}`,
    { query: { workspace } },
  );
  const etag = response.headers.get('etag');
  if (!etag) throw new Error('Persona response did not include an ETag');
  return { value: data, etag };
}
export async function savePersona(
  workspace: string,
  id: string,
  payload: Omit<PersonaWrite, 'workspace'>,
  etag?: string,
): Promise<PersonaDetail> {
  const { data } = await requestRaw<PersonaDetail>(
    'PUT',
    `/extensions/personas/items/${encodeURIComponent(id)}`,
    {
      body: { ...payload, workspace },
      headers: etag ? { 'if-match': etag } : { 'if-none-match': '*' },
    },
  );
  return data;
}
export async function previewPersona(
  workspace: string,
  id: string,
  payload: Omit<PersonaWrite, 'workspace'>,
  etag?: string,
): Promise<{ instructions: string }> {
  const { data } = await requestRaw<{ instructions: string }>(
    'POST',
    `/extensions/personas/items/${encodeURIComponent(id)}/preview`,
    {
      body: { ...payload, workspace },
      headers: etag ? { 'if-match': etag } : undefined,
    },
  );
  return data;
}
export async function reloadPersonas(
  workspace: string,
): Promise<PersonaReloadResult> {
  const { data } = await requestRaw<PersonaReloadResult>(
    'POST',
    '/extensions/personas/reload',
    { body: { workspace } },
  );
  return data;
}

export async function importPersona(
  workspace: string,
  path: string,
  etag?: string,
): Promise<PersonaDetail> {
  const { data } = await requestRaw<PersonaDetail>(
    'POST',
    '/extensions/personas/import',
    {
      body: { workspace, path },
      headers: etag ? { 'if-match': etag } : { 'if-none-match': '*' },
    },
  );
  return data;
}
export async function exportPersona(
  workspace: string,
  id: string,
): Promise<components['schemas']['PersonaExport']> {
  const { data } = await requestRaw<components['schemas']['PersonaExport']>(
    'GET',
    `/extensions/personas/items/${encodeURIComponent(id)}/export`,
    { query: { workspace } },
  );
  return data;
}
export async function archivePersona(
  workspace: string,
  id: string,
  etag: string,
): Promise<void> {
  await requestRaw<void>(
    'DELETE',
    `/extensions/personas/items/${encodeURIComponent(id)}`,
    {
      query: { workspace },
      headers: { 'if-match': etag },
    },
  );
}

// Preserve unknown fields in the proof: a rejected request must not match a
// valid receipt merely because its unrecognized fields were discarded.
function normalizedPrompts(value: unknown): string | null {
  if (value == null) return 'null';
  if (typeof value !== 'object' || Array.isArray(value)) return null;
  const prompts = value as Record<string, unknown>;
  const sources = prompts.sources === undefined ? [] : prompts.sources;
  if (!Array.isArray(sources)) return null;
  if (
    sources.some(
      (source) =>
        source === null || typeof source !== 'object' || Array.isArray(source),
    )
  )
    return null;
  return JSON.stringify(
    {
      ...prompts,
      system: prompts.system ?? null,
      compaction: prompts.compaction ?? null,
      sources: sources.map((source) => ({
        ...source,
        workspace: source.workspace ?? null,
        id: source.id ?? null,
        revision: source.revision ?? null,
      })),
    },
    (_key, entry) =>
      entry !== null && typeof entry === 'object' && !Array.isArray(entry)
        ? Object.fromEntries(
            Object.entries(entry).sort(([a], [b]) => a.localeCompare(b)),
          )
        : entry,
  );
}

/** Starts a session in a folder; null choices take the defaults. */
export async function createSession(
  workspace: string,
  choice: Choice,
  sessionId = uuidv7(),
  prompts?: PromptSet,
  assistantName?: string | null,
): Promise<Session> {
  // If-None-Match makes the PUT a create: it never replaces a session.
  try {
    return unwrap(
      await apiClient.PUT('/sessions/{session_id}', {
        params: {
          path: { session_id: sessionId },
          header: { 'If-None-Match': '*' },
        },
        body: {
          kind: 'new',
          workspace,
          ...choice,
          ...(prompts !== undefined ? { prompts } : {}),
          ...(assistantName !== undefined
            ? { assistant_name: assistantName }
            : {}),
        },
      }),
    );
  } catch (error) {
    // A lost response may follow a committed creation. Never allocate another
    // identity or reuse an existing one without proving the submitted intent.
    const existing = await getSession(sessionId).catch(() => null);
    const submitted = existing?.creation?.submitted;
    const savedPrompts =
      submitted?.kind === 'new' ? normalizedPrompts(submitted.prompts) : null;
    const requestedPrompts = normalizedPrompts(prompts);
    if (
      existing &&
      submitted?.kind === 'new' &&
      !Object.hasOwn(submitted, 'persona') &&
      submitted.workspace === workspace &&
      submitted.name === null &&
      submitted.context_window == null &&
      submitted.provider_profile === choice.provider_profile &&
      submitted.model === choice.model &&
      submitted.effort === (choice.effort ?? null) &&
      (submitted.cyber_access ?? null) === (choice.cyber_access ?? null) &&
      savedPrompts !== null &&
      savedPrompts === requestedPrompts &&
      (submitted.assistant_name ?? null) === (assistantName ?? null)
    )
      return existing;
    throw error;
  }
}

/** Conditional configuration edits preserve an observed validator and surface stale writes. */
export type SessionConfigPatch = components['schemas']['SessionPatch'];

export async function configureSession(
  sessionId: string,
  change: SessionConfigPatch,
  etag: string,
) {
  if (!etag)
    throw new Error('Read the session before changing its configuration.');
  try {
    const result = unwrap(
      await apiClient.PATCH('/sessions/{session_id}/configuration', {
        params: {
          path: { session_id: sessionId },
          header: { 'If-Match': etag },
        },
        body: change as components['schemas']['SessionPatch'],
      }),
    );
    return result.resource;
  } catch (error) {
    if (error instanceof ApiError && error.status === 412)
      throw new ApiError(
        412,
        error.code,
        'Session configuration changed. Review the current values and choose again.',
      );
    throw error;
  }
}

/** Moves a session to another folder, as the terminal's /cd does: on the same daemon, its kernel on that folder's host. */
export async function moveWorkspace(
  sessionId: string,
  workspace: string,
): Promise<void> {
  const session = await getSession(sessionId);
  unwrap(
    await apiClient.PATCH('/sessions/{session_id}/configuration', {
      params: {
        path: { session_id: sessionId },
        header: { 'If-Match': session.configuration_etag },
      },
      headers: { 'Content-Type': 'application/merge-patch+json' },
      body: { workspace, family_revision: session.family_revision },
    }),
  );
}

export type TransferPreflight = components['schemas']['TransferPreflight'];
export type TransferRunsThere = components['schemas']['TransferRunsThere'];
export type Move = components['schemas']['Move'];
export type SessionMoved = components['schemas']['SessionMoved'];
export type MoveBinding = components['schemas']['MoveBinding'];

/** Whether the session could move to the daemon on target's host now; the daemon answers within about ten seconds. */
export async function preflightMove(
  sessionId: string,
  target: string,
  signal?: AbortSignal,
): Promise<TransferPreflight> {
  return unwrap(
    await apiClient.GET('/transfers/preflight', {
      params: { query: { session_id: sessionId, target } },
      signal,
    }),
  );
}

/** Starts moving the session to target's daemon, or answers the move already under `transferId`; `profiles` names the target profile for each session preflight offered alternatives for. */
export async function startMove(
  sessionId: string,
  transferId: string,
  target: string,
  profiles: Record<string, string> = {},
): Promise<Move> {
  const body = Object.keys(profiles).length
    ? { transfer_id: transferId, target, profiles }
    : { transfer_id: transferId, target };
  return unwrap(
    await apiClient.POST('/sessions/{session_id}/move', {
      params: { path: { session_id: sessionId } },
      body,
    }),
  );
}

export async function readMove(
  transferId: string,
  signal?: AbortSignal,
): Promise<Move> {
  return unwrap(
    await apiClient.GET('/transfers/{transfer_id}', {
      params: { path: { transfer_id: transferId } },
      signal,
    }),
  );
}

/** Disarms every binding the move's checklist lists and finishes the move; a partial failure answers the move still in checklist, each binding with its status. */
export async function finishMove(transferId: string): Promise<Move> {
  return unwrap(
    await apiClient.POST('/transfers/{transfer_id}/finish', {
      params: { path: { transfer_id: transferId } },
    }),
  );
}

/** An MCP server and its OAuth sign-in, as the mcp settings group reports them; tokens never reach the page. */
export type McpServer = components['schemas']['MCPDefinition'] & {
  name: string;
};
export type Login = components['schemas']['Login'];

// Provider accounts (the TUI's /login): sign-ins, saved API keys, renames and
// removals. Secrets go in and never come back; GET /auth is redacted.
export type Auth = components['schemas']['Auth'];
export type Account = components['schemas']['Account'];
export type LoginProvider = components['schemas']['LoginProvider'];
export type LoginTerms = components['schemas']['LoginTerms'];

export async function readAuth(signal?: AbortSignal): Promise<Auth> {
  return unwrap(await apiClient.GET('/auth', { signal }));
}

/** Starts a provider sign-in at a fresh id; browser and manual flows send no values. */
export async function startLogin(
  provider: string,
  flow: 'browser' | 'manual' | 'device' | 'form',
  values: Record<string, unknown> = {},
): Promise<Login> {
  return unwrap(
    await apiClient.PUT('/auth/logins/{login_id}', {
      params: { path: { login_id: uuidv7() } },
      body: {
        provider,
        flow,
        values: values as components['schemas']['LoginRequest']['values'],
      },
    }),
  );
}

export type EditorServer = components['schemas']['ACPMCPServerState'];

/**
 * Starts the sign-in of an ACP session's editor MCP server by its name, at a
 * fresh id, in the browser flow, the only one it offers; the login names the
 * server by its origin, never its URL.
 */
export async function startEditorServerSignIn(
  sessionId: string,
  server: string,
): Promise<Login> {
  return unwrap(
    await apiClient.PUT('/sessions/{session_id}/acp-mcp-sign-ins/{login_id}', {
      params: { path: { session_id: sessionId, login_id: uuidv7() } },
      body: { server },
    }),
  );
}

/**
 * Signs out the sign-in an ACP session's editor MCP server uses: its
 * workspace's, so sessions of that workspace sharing the URL lose it too.
 */
export async function signOutEditorServer(
  sessionId: string,
  server: string,
): Promise<void> {
  unwrap(
    await apiClient.DELETE(
      '/sessions/{session_id}/acp-mcp-servers/{name}/sign-in',
      { params: { path: { session_id: sessionId, name: server } } },
    ),
  );
}

/** Hands the daemon a pasted callback URL or code for a manual sign-in. */
export async function answerLogin(
  id: string,
  response: string,
): Promise<Login> {
  const etag = await readETag(
    apiClient.GET('/auth/logins/{login_id}', {
      params: { path: { login_id: id } },
      parseAs: 'stream',
    }),
  );
  return unwrap(
    await apiClient.PATCH('/auth/logins/{login_id}', {
      params: {
        path: { login_id: id },
        header: { 'If-Match': etag ?? '*' },
      },
      body: { response },
    }),
  );
}

export async function saveKeyAccount(
  provider: string,
  endpoint: string,
  apiKey: string,
  label: string,
): Promise<Account> {
  return unwrap(
    await apiClient.PUT('/auth/keys/{account_id}', {
      params: { path: { account_id: uuidv7() } },
      body: {
        provider,
        endpoint,
        api_key: apiKey,
        ...(label ? { label } : {}),
      },
    }),
  );
}

export async function renameAccount(
  id: string,
  label: string,
): Promise<Account> {
  return unwrap(
    await apiClient.PATCH('/auth/accounts/{account_id}', {
      params: { path: { account_id: id } },
      body: { label },
    }),
  );
}

export async function removeAccount(id: string): Promise<void> {
  unwrap(
    await apiClient.DELETE('/auth/accounts/{account_id}', {
      params: { path: { account_id: id } },
    }),
  );
}

// Webhooks (the TUI's /webhooks), served while the webhooks extension is on;
// a 404 from the list means it is off.
export type Hook = components['schemas']['Hook'];
export type HookConfiguration = components['schemas']['HookConfiguration'];
export type HookChange = components['schemas']['HookChange'];
export type HookCreate = components['schemas']['HookCreate'];
export type HookPatch = components['schemas']['HookPatch'];
export type Delivery = components['schemas']['Delivery'];

export async function listHooks(signal?: AbortSignal): Promise<Hook[]> {
  const hooks: Hook[] = [];
  let next: string | null = null;
  do {
    const page: components['schemas']['HookPage'] = unwrap(
      await apiClient.GET('/extensions/webhooks/hooks', {
        params: { query: { limit: 200, ...(next ? { next } : {}) } },
        signal,
      }),
    );
    hooks.push(...page.items);
    next = page.next ?? null;
  } while (next);
  return hooks;
}

export async function createHook(hook: HookCreate): Promise<HookChange> {
  return unwrap(
    await apiClient.POST('/extensions/webhooks/hooks', { body: hook }),
  );
}

export async function editHook(
  id: string,
  etag: string,
  patch: HookPatch,
): Promise<HookChange> {
  return unwrap(
    await apiClient.PATCH('/extensions/webhooks/hooks/{hook_id}', {
      params: {
        path: { hook_id: id },
        query: { view: 'configuration' },
        header: { 'If-Match': etag },
      },
      body: patch,
    }),
  );
}

export async function rotateHookSecret(
  id: string,
  etag: string,
  secret?: string,
): Promise<HookChange> {
  return unwrap(
    await apiClient.POST('/extensions/webhooks/hooks/{hook_id}/secret', {
      params: {
        path: { hook_id: id },
        header: { 'If-Match': etag },
      },
      body: secret ? { secret } : {},
    }),
  );
}

export async function deleteHook(id: string, etag: string): Promise<unknown> {
  return unwrap(
    await apiClient.DELETE('/extensions/webhooks/hooks/{hook_id}', {
      params: {
        path: { hook_id: id },
        query: { view: 'configuration' },
        header: { 'If-Match': etag },
      },
    }),
  );
}

export async function hookDeliveries(
  id: string,
  signal?: AbortSignal,
): Promise<Delivery[]> {
  return unwrap(
    await apiClient.GET('/extensions/webhooks/hooks/{hook_id}/deliveries', {
      params: { path: { hook_id: id }, query: { limit: 20 } },
      signal,
    }),
  ).items;
}

/** Whether a session's agent may manage hooks itself, with the validator a change needs. */
export async function hookPermission(
  session: string,
  signal?: AbortSignal,
): Promise<{ agent_manage: boolean; etag: string }> {
  const result = await apiClient.GET(
    '/extensions/webhooks/permissions/{session_id}',
    {
      params: { path: { session_id: session } },
      signal,
    },
  );
  const value = unwrap(result);
  return {
    agent_manage: value.agent_manage,
    etag: result.response.headers.get('etag') ?? '',
  };
}

export async function setHookPermission(
  session: string,
  etag: string,
  agentManage: boolean,
): Promise<void> {
  unwrap(
    await apiClient.PATCH('/extensions/webhooks/permissions/{session_id}', {
      params: {
        path: { session_id: session },
        header: { 'If-Match': etag },
      },
      body: { agent_manage: agentManage },
    }),
  );
}

// Discord bots (the TUI's /discord), one per session, served while the
// discord extension is on; a 404 from the list means it is off. Tokens go in
// and never come back.
export type DiscordBot = components['schemas']['DiscordBot'];
export type DiscordGuild = components['schemas']['DiscordGuild'];
export type DiscordChannel = components['schemas']['DiscordChannel'];
export type DiscordDelivery = components['schemas']['DiscordDelivery'];
export type DiscordDMs = components['schemas']['DiscordDMs'];

export async function listDiscordBots(
  signal?: AbortSignal,
): Promise<DiscordBot[]> {
  return unwrap(await apiClient.GET('/extensions/discord/bots', { signal }))
    .items;
}

export async function createDiscordBot(
  bot: components['schemas']['DiscordBotCreate'],
): Promise<DiscordBot> {
  return unwrap(
    await apiClient.POST('/extensions/discord/bots', { body: bot }),
  );
}

export async function editDiscordBot(
  id: string,
  etag: string,
  patch: components['schemas']['DiscordBotPatch'],
): Promise<DiscordBot> {
  return unwrap(
    await apiClient.PATCH('/extensions/discord/bots/{bot_id}', {
      params: { path: { bot_id: id }, header: { 'If-Match': etag } },
      body: patch,
    }),
  );
}

export async function deleteDiscordBot(
  id: string,
  etag: string,
): Promise<unknown> {
  return unwrap(
    await apiClient.DELETE('/extensions/discord/bots/{bot_id}', {
      params: { path: { bot_id: id }, header: { 'If-Match': etag } },
    }),
  );
}

export async function discordGuilds(
  id: string,
  signal?: AbortSignal,
): Promise<DiscordGuild[]> {
  return unwrap(
    await apiClient.GET('/extensions/discord/bots/{bot_id}/guilds', {
      params: { path: { bot_id: id } },
      signal,
    }),
  ).guilds;
}

export async function setDiscordChannel(
  id: string,
  guild: DiscordGuild,
  channel: DiscordChannel,
  delivery: DiscordDelivery,
  mentionsOnly: boolean,
): Promise<unknown> {
  return unwrap(
    await apiClient.PUT(
      '/extensions/discord/bots/{bot_id}/channels/{channel_id}',
      {
        params: { path: { bot_id: id, channel_id: channel.id } },
        body: {
          delivery,
          mentions_only: mentionsOnly,
          guild_id: guild.id,
          guild_name: guild.name,
          channel_name: channel.name,
        },
      },
    ),
  );
}

export async function discordDMs(
  id: string,
  signal?: AbortSignal,
): Promise<DiscordDMs> {
  return unwrap(
    await apiClient.GET('/extensions/discord/bots/{bot_id}/dms', {
      params: { path: { bot_id: id } },
      signal,
    }),
  );
}

export async function allowDiscordUser(
  id: string,
  user: string,
  name: string | null,
): Promise<unknown> {
  return unwrap(
    await apiClient.PUT('/extensions/discord/bots/{bot_id}/dms/{user_id}', {
      params: { path: { bot_id: id, user_id: user } },
      body: { name },
    }),
  );
}

export async function removeDiscordUser(
  id: string,
  user: string,
): Promise<unknown> {
  return unwrap(
    await apiClient.DELETE('/extensions/discord/bots/{bot_id}/dms/{user_id}', {
      params: { path: { bot_id: id, user_id: user } },
    }),
  );
}

export async function dismissDiscordRequest(
  id: string,
  user: string,
): Promise<unknown> {
  return unwrap(
    await apiClient.DELETE(
      '/extensions/discord/bots/{bot_id}/requests/{user_id}',
      {
        params: { path: { bot_id: id, user_id: user } },
      },
    ),
  );
}

export async function readLogin(
  id: string,
  signal?: AbortSignal,
): Promise<Login> {
  return unwrap(
    await apiClient.GET('/auth/logins/{login_id}', {
      params: { path: { login_id: id } },
      signal,
    }),
  );
}

export async function cancelLogin(id: string): Promise<void> {
  unwrap(
    await apiClient.DELETE('/auth/logins/{login_id}', {
      params: { path: { login_id: id } },
    }),
  );
}

export type ImageUpload = components['schemas']['ImageUpload'];
export type MessageImage = components['schemas']['MessageImage'];
export type Upload = components['schemas']['Upload'];
export type FileUpload = components['schemas']['FileUpload'];

/** a repeat with the same bytes answers the same upload. */
export async function uploadMedia(
  sessionId: string,
  uploadId: string,
  bytes: Blob,
  mimeType: ImageUpload['mime_type'],
): Promise<Upload> {
  return unwrap(
    await apiClient.PUT('/sessions/{session_id}/uploads/{upload_id}', {
      params: { path: { session_id: sessionId, upload_id: uploadId } },
      headers: { 'content-type': mimeType },
      body: bytes as unknown as string,
    }),
  );
}

/** Sends a slash command or skill as an input, with its arguments as a form. */
export async function sendCommand(
  sessionId: string,
  inputId: string,
  commandId: string,
  fields: Record<string, unknown>,
): Promise<unknown> {
  return unwrap(
    await apiClient.PUT('/sessions/{session_id}/inputs/{input_id}', {
      params: { path: { session_id: sessionId, input_id: inputId } },
      body: {
        kind: 'command',
        command_id: commandId,
        arguments: fields as components['schemas']['DynamicJSON'],
      },
    }),
  );
}

function messageBody(
  text: string,
  images: MessageImage[] = [],
  files: FileUpload[] = [],
) {
  return {
    kind: 'message' as const,
    text,
    ...(images.length ? { images } : {}),
    ...(files.length ? { files } : {}),
  };
}

export async function sendMessage(
  sessionId: string,
  inputId: string,
  text: string,
  images: MessageImage[] = [],
  files: FileUpload[] = [],
  observedAnswer?: string,
): Promise<unknown> {
  return unwrap(
    await apiClient.PUT('/sessions/{session_id}/inputs/{input_id}', {
      params: { path: { session_id: sessionId, input_id: inputId } },
      body: {
        ...messageBody(text, images, files),
        observed_answer: observedAnswer,
      } satisfies components['schemas']['MessageInputRequest'],
    }),
  );
}

export type InputHold = components['schemas']['InputHold'];
export type InputEdit = components['schemas']['InputEdit'];

/**
 * Holds a typed message still waiting in the queue, so the agent does not
 * read it while it is edited. Asking again renews the lease, which runs out
 * after `lease_ms` unless renewed. 409 `input_not_waiting`: already read.
 */
export async function holdInput(
  sessionId: string,
  inputId: string,
): Promise<InputHold> {
  return unwrap(
    await apiClient.POST('/sessions/{session_id}/inputs/{input_id}/hold', {
      params: { path: { session_id: sessionId, input_id: inputId } },
      body: {},
    }),
  );
}

/** Lets a held message be read as it was. Idempotent. */
export async function releaseInput(
  sessionId: string,
  inputId: string,
): Promise<void> {
  unwrap(
    await apiClient.DELETE('/sessions/{session_id}/inputs/{input_id}/hold', {
      params: { path: { session_id: sessionId, input_id: inputId } },
    }),
  );
}

/**
 * Replaces a waiting message in place: same id and queue position, hold
 * released. 409 `input_not_waiting` once it was read or cancelled.
 */
export async function editInput(
  sessionId: string,
  inputId: string,
  text: string,
  images: MessageImage[] = [],
  files: FileUpload[] = [],
): Promise<InputEdit> {
  return unwrap(
    await apiClient.POST('/sessions/{session_id}/inputs/{input_id}/edit', {
      params: { path: { session_id: sessionId, input_id: inputId } },
      body: messageBody(text, images, files),
    }),
  );
}

export async function sendContinue(
  sessionId: string,
  inputId: string,
): Promise<unknown> {
  return unwrap(
    await apiClient.PUT('/sessions/{session_id}/inputs/{input_id}', {
      params: { path: { session_id: sessionId, input_id: inputId } },
      body: { kind: 'continue' },
    }),
  );
}

export type SkillLoad = components['schemas']['SkillLoad'];
export type SkillLoadSummary = components['schemas']['SkillLoadSummary'];

/** The skills a session loaded, by its model or its person, first loaded first. */
export async function listSkillLoads(
  sessionId: string,
  signal?: AbortSignal,
): Promise<SkillLoadSummary[]> {
  return unwrap(
    await apiClient.GET('/extensions/skills/loads', {
      params: { query: { session_id: sessionId } },
      signal,
    }),
  ).items;
}

export type Artifact = components['schemas']['Artifact'];
export type ArtifactDetail = components['schemas']['ArtifactDetail'];
export type ArtifactVersion = components['schemas']['ArtifactVersion'];

/** Every artifact, newest change first; with `session`, only that session's. */
export async function listArtifacts(
  options: { session?: string; limit?: number; signal?: AbortSignal } = {},
): Promise<Artifact[]> {
  return unwrap(
    await apiClient.GET('/extensions/artifacts/items', {
      params: {
        query: {
          limit: options.limit ?? 200,
          ...(options.session ? { session: options.session } : {}),
        },
      },
      signal: options.signal,
    }),
  ).items;
}

/** One artifact with every version, newest first. */
export async function getArtifact(
  id: string,
  signal?: AbortSignal,
): Promise<ArtifactDetail> {
  return unwrap(
    await apiClient.GET('/extensions/artifacts/items/{artifact_id}', {
      params: { path: { artifact_id: id } },
      signal,
    }),
  );
}

/** Deletes an artifact and all its versions, from the gallery and for good. */
export async function deleteArtifact(id: string): Promise<void> {
  unwrap(
    await apiClient.DELETE('/extensions/artifacts/items/{artifact_id}', {
      params: { path: { artifact_id: id } },
    }),
  );
}

/**
 * Where one version's page is served: `albedo web`'s sandboxed frame route,
 * whose key is the capability (extensions/artifacts/README.md).
 */
export function frameUrl(
  artifact: Pick<Artifact, 'id' | 'key'>,
  version: number,
  entry: string,
): string {
  const path = entry.split('/').map(encodeURIComponent).join('/');
  return `/frame/${artifact.id}.${artifact.key}/${version}/${path}`;
}

/** The page's address that follows the newest version, reloading as it moves. */
export function latestFrameUrl(artifact: Pick<Artifact, 'id' | 'key'>): string {
  return `/frame/${artifact.id}.${artifact.key}/latest/`;
}

/** A global settings group as read: the validator `If-Match` needs, and the value. */
export type SettingsRead<T> = { etag: string; value: T };
export type SettingsSaved<T> = {
  etag: string;
  value: T;
  warnings: string[];
  /** Whether loaded sessions need a reload to apply the change. */
  compositionChanged: boolean;
  validation: 'passed' | 'skipped' | 'not_applicable';
};
export type ProviderSettings = components['schemas']['ProviderSettings'];
export type ProviderSettingsPatch =
  components['schemas']['ProviderSettingsPatch'];
export type DeclaredSettings = components['schemas']['DeclaredSettings'];
export type DeclaredSettingsSection =
  components['schemas']['DeclaredSettingsSection'];
export type DeclaredSetting = components['schemas']['DeclaredSetting'];
export type DeclaredSettingsPatch =
  components['schemas']['DeclaredSettingsPatch'];

/** One global settings group with its validator. */
export async function readSettingsGroup<T>(
  group: string,
  signal?: AbortSignal,
): Promise<SettingsRead<T>> {
  const { data, response } = await requestRaw<T>(
    'GET',
    `/settings/${encodeURIComponent(group)}`,
    { signal },
  );
  const etag = response.headers.get('etag') ?? '';
  reportSettingsRevision(group, etag);
  return { etag, value: data };
}

/**
 * Changes a group against the validator it was read with. A 412 is thrown as
 * an ApiError; the caller decides, and nothing is retried with a newer one.
 */
export async function patchSettingsGroup<T>(
  group: string,
  etag: string,
  patch: unknown,
): Promise<SettingsSaved<T>> {
  const { data: change } = await requestRaw<{
    resource: { etag: string; value: T };
    application?: {
      composition_changed?: boolean;
      validation?: 'passed' | 'skipped' | 'not_applicable';
      warnings?: { code: string; detail: string }[];
    };
  }>('PATCH', `/settings/${encodeURIComponent(group)}`, {
    headers: { 'if-match': etag },
    body: patch,
  });
  const warnings = (change.application?.warnings ?? []).map(
    (warning) => warning.detail || warning.code,
  );
  reportSettingsRevision(group, change.resource.etag);
  return {
    etag: change.resource.etag,
    value: change.resource.value,
    warnings,
    compositionChanged: change.application?.composition_changed ?? false,
    validation: change.application?.validation ?? 'not_applicable',
  };
}

export type UsageDay = components['schemas']['UsageDay'];

export type UsageLine = components['schemas']['UsageLine'];

export type UsageScope = components['schemas']['UsageScope'];

export type UsageSummary = components['schemas']['UsageSummary'];

/**
 * What the provider calls used over `days` days of the client's own clock:
 * `offset` is the minutes the page's clock is ahead of UTC, which decides where
 * its days begin, and a scope narrows `days` and `lines` to one provider and
 * account. `account: ''` asks for the rows of a provider that has no account
 * pool, which is a different read from leaving the account out (every account
 * of that provider), so it is only sent beside the provider that names it.
 */
export async function getUsage(
  days: number,
  offset: number,
  signal?: AbortSignal,
  scope: { provider?: string; account?: string } = {},
): Promise<UsageSummary> {
  return unwrap(
    await apiClient.GET('/usage', {
      params: {
        query: {
          days,
          utc_offset_minutes: Math.round(offset),
          ...(scope.provider
            ? {
                provider: scope.provider,
                ...(scope.account !== undefined
                  ? { account: scope.account }
                  : {}),
              }
            : {}),
        },
      },
      signal,
    }),
  );
}

/** One limit as the daemon last read it: the provider's own reading, not one this page took. */
export type Quota = components['schemas']['QuotaObservation'];

/**
 * The latest reading of each limit the daemon polls. They belong to the
 * accounts themselves and are not narrowed by any usage filter, and a daemon
 * polling none sends none.
 */
export async function getLimits(signal?: AbortSignal): Promise<Quota[]> {
  return unwrap(await apiClient.GET('/usage/quota', { signal })).items;
}

export type QueueItem = components['schemas']['QueueItem'];
export type QueueCollection = components['schemas']['QueueCollection'];

export async function readQueue(
  sessionId: string,
  signal?: AbortSignal,
): Promise<QueueCollection> {
  return unwrap(
    await apiClient.GET('/extensions/mail/sessions/{session_id}/queue', {
      params: { path: { session_id: sessionId } },
      signal,
    }),
  );
}

export async function dropQueued(
  sessionId: string,
  itemId: string,
): Promise<QueueCollection> {
  return unwrap(
    await apiClient.DELETE(
      '/extensions/mail/sessions/{session_id}/queue/{item_id}',
      {
        params: { path: { session_id: sessionId, item_id: itemId } },
        body: {},
      },
    ),
  );
}

export async function moveQueuedFirst(
  sessionId: string,
  itemId: string,
): Promise<QueueCollection> {
  return unwrap(
    await apiClient.POST(
      '/extensions/mail/sessions/{session_id}/queue/{item_id}/first',
      {
        params: { path: { session_id: sessionId, item_id: itemId } },
        body: {},
      },
    ),
  );
}

export async function arrangeQueue(
  sessionId: string,
  ids: string[],
): Promise<QueueCollection> {
  return unwrap(
    await apiClient.PUT('/extensions/mail/sessions/{session_id}/queue/order', {
      params: { path: { session_id: sessionId } },
      body: { ids },
    }),
  );
}

export async function clearQueue(sessionId: string): Promise<QueueCollection> {
  return unwrap(
    await apiClient.DELETE('/extensions/mail/sessions/{session_id}/queue', {
      params: { path: { session_id: sessionId } },
      body: {},
    }),
  );
}

export type QuestionOption = components['schemas']['QuestionOption'];
export type QuestionItem = components['schemas']['QuestionItem'];
export type QuestionAnswerEntry = components['schemas']['QuestionAnswerEntry'];
export type QuestionSet = components['schemas']['QuestionSet'];
export type QuestionSetList = components['schemas']['QuestionSetList'];

export async function listSessionQuestions(
  sessionId: string,
  status: 'open' | 'all' = 'open',
  signal?: AbortSignal,
): Promise<QuestionSetList> {
  return unwrap(
    await apiClient.GET('/extensions/questions/sessions/{session_id}', {
      params: { path: { session_id: sessionId }, query: { status } },
      signal,
    }),
  );
}

export async function answerQuestionSet(
  setId: string,
  answers: Record<string, unknown>,
  revision?: number,
): Promise<QuestionSet> {
  return unwrap(
    await apiClient.POST('/extensions/questions/sets/{set_id}/answer', {
      params: { path: { set_id: setId } },
      body: {
        answers,
        via: 'web',
        ...(revision !== undefined ? { revision } : {}),
      },
    }),
  );
}

export async function dismissQuestionSet(
  setId: string,
  reason = '',
  revision?: number,
): Promise<QuestionSet> {
  return unwrap(
    await apiClient.POST('/extensions/questions/sets/{set_id}/dismiss', {
      params: { path: { set_id: setId } },
      body: {
        via: 'web',
        ...(reason ? { reason } : {}),
        ...(revision !== undefined ? { revision } : {}),
      },
    }),
  );
}

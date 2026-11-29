import { carriedInvitation } from './invitation';

// Startup loads each screen's code on demand (main.ts, PairedApp.svelte), and
// a file that fails to load must end in a screen: never a blank page, never a
// reload loop.
//
// Code is fetched by hashed name. After `albedo web` or a static host starts
// serving a newer build, the old names are gone, and one reload picks up the
// new ones. A file still missing after that reload is not a stale build, so
// the tab reloads at most once until the code that failed loads.
//
// The guard in session storage names the stage that reloaded:
// - 'gate': the pairing gate (PairedApp.svelte), which a paired page loads
//   before anything else.
// - 'app': the workspace or a popout, the stage that ends startup, or any code
//   a started page loads later.
// A stage that loads clears a guard it could have set. The gate leaves an
// 'app' guard alone: clearing it there would let a workspace that keeps
// failing reload the page every time the gate comes back up.
type Stage = 'gate' | 'app';

const guardKey = 'albedo.reloaded';
// Imports this module is handling itself. The stale-build listener leaves
// their failures to `load`.
let loading = 0;
let reloading = false;

/** Reloads once for a stale build. False when the guard declines. */
function reloadOnce(stage: Stage): boolean {
  if (reloading) return true;
  try {
    if (sessionStorage.getItem(guardKey) !== null) return false;
    sessionStorage.setItem(guardKey, stage);
  } catch {
    // Without storage the guard cannot hold, and reloading could loop.
    return false;
  }
  reloading = true;
  reload();
  return true;
}

// A companion that refuses this page's protocol version runs another build,
// and one reload picks up the build the site serves now. This guard is its
// own: the stage guard clears when the gate loads, which would let a page
// that still does not match reload on every connect. It holds until a
// connection is admitted, so a page whose computer runs an older build keeps
// retrying instead, and connects once that computer is updated.
const protocolGuardKey = 'albedo.protocol-reloaded';

/** Reloads once for a companion of another build. False when declined. */
export function reloadForProtocol(): boolean {
  if (reloading) return true;
  try {
    if (sessionStorage.getItem(protocolGuardKey) !== null) return false;
    sessionStorage.setItem(protocolGuardKey, '1');
  } catch {
    // Without storage the guard cannot hold, and reloading could loop.
    return false;
  }
  reloading = true;
  reload();
  return true;
}

/** Records that a companion admitted this page's protocol. */
export function protocolMatched() {
  try {
    sessionStorage.removeItem(protocolGuardKey);
  } catch {
    // Without storage the guard already declines to reload.
  }
}

/** Reloads the page, keeping the invitation still open. */
function reload() {
  // Startup took the invitation out of the address bar. Put it back, or the
  // reloaded page would not know about it.
  const invitation = carriedInvitation();
  if (invitation !== null) location.hash = 'pair=' + invitation;
  location.reload();
}

function loaded(stage: Stage) {
  try {
    if (stage === 'app' || sessionStorage.getItem(guardKey) === 'gate')
      sessionStorage.removeItem(guardKey);
  } catch {
    // Without storage the guard already declines to reload.
  }
}

/**
 * Loads a stage's code. On failure it reloads once for a stale build, and the
 * returned promise then never settles, since the page is going away.
 * Otherwise it rejects, and the caller shows a startup error.
 */
export async function load<T>(
  stage: Stage,
  code: () => Promise<T>,
): Promise<T> {
  loading++;
  try {
    const module = await code();
    loaded(stage);
    return module;
  } catch (error) {
    if (reloadOnce(stage)) return new Promise<T>(() => {});
    throw error;
  } finally {
    loading--;
  }
}

/** Loads code the page can start without, ignoring a failure. */
export async function optional(code: () => Promise<unknown>) {
  loading++;
  try {
    await code();
  } catch {
    // The page starts without it.
  } finally {
    loading--;
  }
}

// Code a started page loads later reports a failure here. Vite dispatches the
// event before the import rejects, so imports `load` handles are skipped.
addEventListener('vite:preloadError', () => {
  if (loading === 0) reloadOnce('app');
});

/**
 * Shows the startup error in place of the page. It uses only the styles in
 * index.html, since the app's own styles may be what failed to load.
 */
export function showStartupError(target: HTMLElement) {
  const screen = document.createElement('main');
  screen.className = 'startup';
  screen.dataset.screen = 'startup-error';
  const face = document.createElement('p');
  face.className = 'startup-face';
  face.ariaHidden = 'true';
  face.textContent = '(｡•︿•｡)';
  const heading = document.createElement('h1');
  heading.textContent = 'albedo didn’t load';
  const line = document.createElement('p');
  line.textContent = 'check your connection, then try again.';
  const retry = document.createElement('button');
  retry.type = 'button';
  retry.textContent = 'try again';
  retry.addEventListener('click', reload);
  screen.append(face, heading, line, retry);
  target.replaceChildren(screen);
}

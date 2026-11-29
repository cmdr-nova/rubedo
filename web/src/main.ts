import { mount } from 'svelte';
import {
  carriedInvitation,
  carryInvitation,
  takeInvitation,
} from './lib/invitation';
import '@xyflow/svelte/dist/base.css';
import './app.css';
import { paired } from './lib/mode';

// Remove the one-time credential before loading the paired connection code.
if (paired) carryInvitation(takeInvitation());

// Code a page loads later is fetched by hashed name; after `albedo web` starts
// serving a newer build those files are gone, and reloading picks up the new ones.
// One reload per tab: a file that is still missing afterwards is not a stale
// build, and reloading again would loop.
const reloaded = 'albedo.reloaded';
addEventListener('vite:preloadError', () => {
  try {
    if (sessionStorage.getItem(reloaded)) return;
    sessionStorage.setItem(reloaded, '1');
  } catch {
    return;
  }
  // The invitation still open was taken out of the address bar. Put it back,
  // or the reloaded page would not know about it.
  const invitation = carriedInvitation();
  if (invitation !== null) location.hash = 'pair=' + invitation;
  location.reload();
});
// Missing a chat must never let a file drop navigate either app or popout away.
function keepFileDrop(event: DragEvent) {
  if (event.dataTransfer?.types.includes('Files')) event.preventDefault();
}
window.addEventListener('dragover', keepFileDrop);
window.addEventListener('drop', keepFileDrop);

if (new URLSearchParams(location.search).has('input-trace')) {
  const { traceSecondaryClick } = await import('./lib/menu-trace');
  traceSecondaryClick(
    new URL(import.meta.url).pathname.split('/').pop() ?? 'dev',
  );
}

// Reserve Ctrl + secondary click in the app and its popouts. Some platforms
// request the menu after release, when Ctrl may already be up.
let ctrlRight = false;
window.addEventListener(
  'pointerdown',
  (event) => {
    ctrlRight = event.button === 2 && event.ctrlKey;
  },
  true,
);
window.addEventListener(
  'keydown',
  (event) => {
    if (event.key === 'ContextMenu' || event.key === 'F10') ctrlRight = false;
  },
  true,
);
window.addEventListener('blur', () => {
  ctrlRight = false;
});
window.addEventListener(
  'contextmenu',
  (event) => {
    if (event.button === 2 && (event.ctrlKey || ctrlRight)) {
      event.preventDefault();
      event.stopImmediatePropagation();
    }
    ctrlRight = false;
  },
  true,
);

// The workspace loads only in each branch. Its boards read and save browser
// storage as soon as they load, and a paired browser loads them only after the
// pairing gate gives this tab the connection (PairedApp.svelte).
const target = document.getElementById('app')!;
if (paired) {
  const { default: PairedApp } = await import('./PairedApp.svelte');
  mount(PairedApp, { target });
} else {
  const [{ popup }, { default: App }, { default: Popout }] = await Promise.all([
    import('./lib/popouts.svelte'),
    import('./App.svelte'),
    import('./Popout.svelte'),
  ]);
  if (popup) mount(Popout, { target });
  else mount(App, { target });
}
// The page started, so a later missing file is a new deploy and may reload.
try {
  sessionStorage.removeItem(reloaded);
} catch {
  // Without storage the guard above already declines to reload.
}

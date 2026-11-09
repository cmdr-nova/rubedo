import { mount } from 'svelte';
import App from './App.svelte';
import Popout from './Popout.svelte';
import { popup } from './lib/popouts.svelte';
import '@xyflow/svelte/dist/base.css';
import './app.css';

// Code a page loads later is fetched by hashed name; after `albedo web` starts
// serving a newer build those files are gone, and reloading picks up the new ones.
addEventListener('vite:preloadError', () => location.reload());
// Missing a chat must never let a file drop navigate either app or popout away.
function keepFileDrop(event: DragEvent) {
  if (event.dataTransfer?.types.includes('Files')) event.preventDefault();
}
window.addEventListener('dragover', keepFileDrop);
window.addEventListener('drop', keepFileDrop);

const target = document.getElementById('app')!;
if (popup) mount(Popout, { target });
else mount(App, { target });

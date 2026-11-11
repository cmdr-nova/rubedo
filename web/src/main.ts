import { mount } from 'svelte';
import App from './App.svelte';
import Popout from './Popout.svelte';
import { popup } from './lib/popouts.svelte';
import '@xyflow/svelte/dist/base.css';
import './app.css';

// Code a page loads later is fetched by hashed name; after `albedo web` starts
// serving a newer build those files are gone, and reloading picks up the new ones.
addEventListener('vite:preloadError', () => location.reload());

const target = document.getElementById('app')!;
if (popup) mount(Popout, { target });
else mount(App, { target });

import { mount } from 'svelte';
import App from './App.svelte';
import Popout from './Popout.svelte';
import { popup } from './lib/popouts.svelte';
import '@xyflow/svelte/dist/base.css';
import './app.css';

const target = document.getElementById('app')!;
if (popup) mount(Popout, { target });
else mount(App, { target });

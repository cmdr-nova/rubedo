// What App.svelte starts for every window: the session list, and the
// inventory of services a chat reads beside its transcript.
import { watchServices } from '../../src/lib/runtime/services.svelte';
import { sessions } from '../../src/lib/sessions/sessions.svelte';

sessions.start();
watchServices();

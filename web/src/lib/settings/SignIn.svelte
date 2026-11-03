<script lang="ts">
  import { onMount } from 'svelte';
  import { answerLogin, cancelLogin, readLogin, startLogin, type Account, type LoginProvider } from '../api';
  import { safeHref } from '../markdown';
  import { providerLabel } from './providers';

  // One daemon sign-in, start to finish: open the provider's page, poll the
  // login every second, and take a pasted code or callback address when the
  // provider allows it (a browser on another machine). Cancelling, or leaving
  // the page, cancels the login so its listener closes.
  let { provider, ondone, oncancel }: { provider: LoginProvider; ondone: (accounts: Account[]) => void; oncancel: () => void } = $props();

  let id = $state('');
  let url = $state<string | null>(null);
  let progress = $state('starting the sign-in');
  let code = $state('');
  let problem = $state('');
  let finished = false;

  onMount(() => {
    start();
    return () => { if (!finished && id) cancelLogin(id).catch(() => {}); };
  });

  async function start() {
    problem = '';
    try {
      const flow = provider.flows.includes('browser') ? 'browser' : 'manual';
      const login = await startLogin(provider.id, flow);
      id = login.id;
      url = login.url ? safeHref(login.url) : null;
      progress = login.instructions || 'Finish signing in on the page that opened.';
      if (url) window.open(url, '_blank', 'noopener');
      follow(login.id);
    } catch (error) {
      problem = error instanceof Error ? error.message : String(error);
    }
  }

  async function follow(login: string) {
    while (id === login && !finished) {
      await new Promise((done) => setTimeout(done, 1000));
      if (id !== login || finished) return;
      let state;
      try { state = await readLogin(login); } catch (error) { problem = error instanceof Error ? error.message : String(error); return; }
      if (state.state === 'complete') { finished = true; ondone(state.accounts); return; }
      if (state.state !== 'waiting' && state.state !== 'exchanging') {
        finished = true;
        problem = `Sign-in ${state.state}${state.failure ? `: ${state.failure.detail}` : ''}`;
        return;
      }
      if (state.progress) progress = state.progress;
      if (!url && state.url) url = safeHref(state.url);
    }
  }

  async function paste() {
    if (!id || !code.trim()) return;
    const response = code.trim();
    code = '';
    progress = 'Checking the code…';
    try { await answerLogin(id, response); } catch (error) { problem = error instanceof Error ? error.message : String(error); }
  }

  function cancel() {
    finished = true;
    if (id) cancelLogin(id).catch(() => {});
    oncancel();
  }
</script>

<div class="signin" role="group" aria-label={`Signing in to ${providerLabel(provider.id)}`}>
  {#if problem}
    <p class="bad" role="alert">{problem}</p>
    <div class="actions"><button onclick={() => { finished = false; id = ''; start(); }}>Try again</button><button onclick={cancel}>Cancel</button></div>
  {:else}
    <p role="status">{progress}</p>
    <div class="actions">
      {#if url}<a class="button" href={url} target="_blank" rel="noopener noreferrer">Open the sign-in page</a>{/if}
      <button onclick={cancel}>Cancel</button>
    </div>
    {#if id && provider.flows.includes('manual')}
      <form class="inline" onsubmit={(event) => { event.preventDefault(); paste(); }}>
        <label class="grow"><span>Signing in on another machine? Paste the code or the address the page ended on</span><input bind:value={code} placeholder="code, or the full address" spellcheck="false" autocomplete="off" /></label>
        <button type="submit" disabled={!code.trim()}>Send</button>
      </form>
    {/if}
  {/if}
</div>

<style>
  .signin { display: flex; flex-direction: column; gap: 10px; padding: 12px 14px; border: 1px solid var(--accent); border-radius: 8px; background: var(--surface); }
  p { margin: 0; color: var(--muted); line-height: 1.5; } .bad { color: var(--danger); }
  .actions { display: flex; flex-wrap: wrap; gap: 6px; } .inline { display: flex; flex-wrap: wrap; align-items: flex-end; gap: 8px; } .grow { flex: 1 1 240px; }
  label { display: flex; flex-direction: column; gap: 4px; min-width: 0; } label > span { color: var(--muted); font-size: .9em; }
  button, .button, input { font: inherit; color: var(--text); background: var(--field); border: 1px solid var(--selected); border-radius: 6px; padding: 5px 10px; min-width: 0; }
  button, .button { cursor: pointer; text-decoration: none; display: inline-flex; align-items: center; } button:disabled { opacity: .45; cursor: default; }
  button:focus-visible, .button:focus-visible, input:focus-visible { outline: 2px solid var(--accent); outline-offset: 2px; }
  @media (max-width: 760px) { input { font-size: max(16px, calc(13px * var(--ui-scale, 1))); } }
</style>

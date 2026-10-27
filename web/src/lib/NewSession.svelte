<script lang="ts">
  import { browse, createSession, recentWorkspaces, type Directory, type RecentWorkspace } from './api';
  import { boards } from './boards.svelte';
  import { homePath, rank } from './format';
  import ModelChoice from './ModelChoice.svelte';
  import { sessions } from './sessions.svelte';

  // Starting a session: pick its folder (one used before, a typed path, or
  // browsed to), then the provider, model and effort, which default to the
  // provider's own. A dialog on the canvas, the whole screen on a phone.
  let { onclose }: { onclose: () => void } = $props();

  let recent = $state<RecentWorkspace[]>([]);
  let query = $state('');
  let folder = $state<string | null>(null);
  let listing = $state<Directory | null>(null);
  let profile = $state<string | null>(null);
  let model = $state<string | null>(null);
  let effort = $state<string | null>(null);
  let problem = $state('');
  let starting = $state(false);
  let dialog = $state<HTMLDialogElement>();

  const shown = $derived(rank(recent, query, (entry) => homePath(entry.location)).slice(0, 8));
  // A typed absolute or home path is a folder in itself.
  const typed = $derived(/^(~|\/|[\w.-]+@?[\w.-]*:)/.test(query.trim()) ? query.trim() : null);

  $effect(() => {
    dialog?.showModal();
    recentWorkspaces().then((found) => (recent = found)).catch(() => {});
  });

  async function open(location: string) {
    problem = '';
    try {
      listing = await browse(location);
    } catch (error) {
      problem = String((error as Error).message ?? error);
    }
  }

  async function start() {
    if (!folder) return;
    starting = true;
    problem = '';
    try {
      const session = await createSession(folder, { provider_profile: profile, model, effort });
      await sessions.refresh();
      onclose();
      boards.openSession(session);
    } catch (error) {
      problem = String((error as Error).message ?? error);
    } finally {
      starting = false;
    }
  }
</script>

<dialog bind:this={dialog} onclose={onclose} onclick={(event) => event.target === dialog && onclose()} aria-label="new session">
  <form method="dialog" class="sheet" onsubmit={(event) => (event.preventDefault(), start())}>
    <h2>new session</h2>

    <div class="columns">
      <section>
        <h3>folder</h3>
        <div class="folder-card">
          {#if listing}
            <div class="where">
              {#if listing.parent}<button type="button" class="quiet" onclick={() => open(listing!.parent!)} aria-label="up a folder">↑</button>{/if}
              <span title={listing.directory}>{homePath(listing.directory)}</span>
              <button type="button" class="use" onclick={() => ((folder = listing!.directory), (listing = null))}>use this folder</button>
            </div>
            <ul class="folder-list">
              {#each listing.items.filter((item) => !item.hidden) as item (item.location)}
                <li>
                  <button type="button" onclick={() => open(item.location)}>
                    <span class="path">{item.name}</span>
                    {#if item.vcs}<span class="vcs">{item.vcs}</span>{/if}
                  </button>
                </li>
              {/each}
            </ul>
            <div class="folder-foot">
              <button type="button" class="quiet" onclick={() => (listing = null)}>← recent folders</button>
            </div>
          {:else}
            <div class="search">
              <span class="prompt" aria-hidden="true">❯</span>
              <input
                bind:value={query}
                placeholder="a folder you've used, or a path…"
                spellcheck="false"
                autocomplete="off"
                aria-label="folder"
              />
            </div>
            <ul class="folder-list">
              {#if typed}
                <li>
                  <button type="button" class:selected={folder === typed} onclick={() => (folder = typed!)}>
                    <span class="path">{typed}</span>
                    <span class="hint">typed path</span>
                  </button>
                </li>
                <li>
                  <button type="button" onclick={() => open(typed!)}>
                    <span class="path">browse {typed}…</span>
                  </button>
                </li>
              {/if}
              {#each shown as entry (entry.location)}
                {@const picked = folder === entry.location}
                <li>
                  <button type="button" class:selected={picked} onclick={() => (folder = entry.location)}>
                    <span class="path">{homePath(entry.location)}</span>
                    <span class="hint">{entry.use_count} {entry.use_count === 1 ? 'session' : 'sessions'}</span>
                  </button>
                </li>
              {/each}
            </ul>
            <div class="folder-foot">
              {#if folder}
                <span class="picked-label" title={folder}>{homePath(folder)}</span>
              {:else}
                <span class="foot-label">folder</span>
              {/if}
              <button type="button" class="quiet" onclick={() => open(folder ?? '~')}>browse…</button>
            </div>
          {/if}
        </div>
      </section>

      <section>
        <h3>model</h3>
        <ModelChoice bind:profile bind:model bind:effort />
      </section>
    </div>

    {#if problem}<p class="problem">{problem}</p>{/if}
    <footer>
      <button type="button" class="quiet" onclick={onclose}>cancel</button>
      <button type="submit" class="go" disabled={!folder || !profile || starting}>{starting ? 'starting…' : 'start'}</button>
    </footer>
  </form>
</dialog>

<style>
  dialog {
    width: min(760px, calc(100vw - 24px));
    max-height: calc(100dvh - 48px);
    padding: 0;
    color: var(--text);
    background: var(--surface);
    border: 0;
    border-radius: 16px;
    box-shadow: var(--shadow-lg);
  }
  dialog::backdrop {
    background: var(--scrim);
  }
  .sheet {
    display: grid;
    gap: 16px;
    padding: 18px;
  }
  .columns {
    display: grid;
    grid-template-columns: minmax(0, 1fr) minmax(0, 1.1fr);
    gap: 16px;
    align-items: stretch;
  }
  .columns > section {
    min-width: 0;
    display: flex;
    flex-direction: column;
  }
  h2 {
    margin: 0;
    font-size: calc(15px * var(--ui-scale));
    font-weight: 620;
  }
  h3 {
    margin: 0 0 8px;
    color: var(--muted);
    font-size: calc(12px * var(--ui-scale));
    font-weight: 560;
  }
  .folder-card {
    display: flex;
    flex-direction: column;
    height: var(--selector-height, 320px);
    overflow: hidden;
    background: var(--surface);
    border-radius: 12px;
    box-shadow: inset 0 0 0 1px color-mix(in oklab, var(--text) 9%, transparent);
  }
  .search,
  .where {
    display: flex;
    align-items: center;
    gap: 7px;
    padding: 8px 11px;
    background: var(--title-bar);
    border-bottom: 1px solid color-mix(in oklab, var(--text) 7%, transparent);
  }
  .prompt {
    color: var(--accent);
    font-family: var(--mono);
    font-size: calc(12.5px * var(--ui-scale));
    font-weight: 700;
  }
  .search input {
    flex: 1;
    min-width: 0;
    padding: 0;
    color: var(--text);
    font: inherit;
    font-size: calc(13px * var(--ui-scale));
    background: none;
    border: 0;
    outline: 0;
  }
  .search input::placeholder {
    color: var(--faint);
  }
  .where span {
    flex: 1;
    min-width: 0;
    overflow: hidden;
    font-family: var(--mono);
    font-size: calc(12px * var(--ui-scale));
    white-space: nowrap;
    text-overflow: ellipsis;
  }
  .folder-list {
    flex: 1;
    min-height: 0;
    display: flex;
    flex-direction: column;
    gap: 1px;
    margin: 0;
    padding: 5px;
    list-style: none;
    overflow-y: auto;
    overscroll-behavior: contain;
  }
  li button {
    position: relative;
    display: flex;
    align-items: baseline;
    justify-content: space-between;
    gap: 10px;
    width: 100%;
    padding: 6px 10px;
    color: var(--text);
    font: inherit;
    font-size: calc(13px * var(--ui-scale));
    text-align: left;
    background: none;
    border: 0;
    border-radius: 8px;
    cursor: pointer;
  }
  li button:hover {
    background: var(--hover);
  }
  li button.selected {
    background: color-mix(in oklab, var(--accent) 15%, transparent);
  }
  li button.selected::before {
    content: '';
    position: absolute;
    top: 6px;
    bottom: 6px;
    left: 3px;
    width: 2.5px;
    background: var(--accent);
    border-radius: 2px;
  }
  .path {
    min-width: 0;
    overflow: hidden;
    font-family: var(--mono);
    font-size: calc(12px * var(--ui-scale));
    white-space: nowrap;
    text-overflow: ellipsis;
  }
  li button.selected .path {
    font-weight: 600;
  }
  .hint,
  .vcs {
    flex: none;
    color: var(--faint);
    font-size: calc(11.5px * var(--ui-scale));
  }
  .folder-foot {
    display: flex;
    align-items: center;
    justify-content: space-between;
    gap: 8px;
    padding: 7px 11px;
    background: var(--title-bar);
    border-top: 1px solid color-mix(in oklab, var(--text) 7%, transparent);
  }
  .foot-label {
    color: var(--muted);
    font-size: calc(11px * var(--ui-scale));
    font-weight: 560;
  }
  .picked-label {
    min-width: 0;
    overflow: hidden;
    color: var(--accent);
    font-family: var(--mono);
    font-size: calc(11.5px * var(--ui-scale));
    font-weight: 600;
    white-space: nowrap;
    text-overflow: ellipsis;
  }
  .quiet {
    padding: 3px 8px;
    color: var(--muted);
    font: inherit;
    font-size: calc(12px * var(--ui-scale));
    background: none;
    border: 0;
    border-radius: 7px;
    cursor: pointer;
  }
  .quiet:hover {
    color: var(--text);
    background: var(--hover);
  }
  .use {
    padding: 3px 9px;
    color: var(--surface);
    font: inherit;
    font-size: calc(11.5px * var(--ui-scale));
    font-weight: 600;
    white-space: nowrap;
    background: var(--accent);
    border: 0;
    border-radius: 7px;
    cursor: pointer;
  }
  .problem {
    margin: 0;
    color: var(--danger);
    font-size: calc(12.5px * var(--ui-scale));
  }
  footer {
    display: flex;
    justify-content: flex-end;
    gap: 8px;
  }
  .go {
    height: 34px;
    padding: 0 18px;
    color: var(--surface);
    font: inherit;
    font-size: calc(13.5px * var(--ui-scale));
    font-weight: 560;
    background: var(--accent);
    border: 0;
    border-radius: 10px;
    cursor: pointer;
  }
  .go:disabled {
    opacity: 0.4;
    cursor: default;
  }
  @media (max-width: 760px) {
    dialog {
      --selector-height: 240px;
      width: 100vw;
      max-width: 100vw;
      height: 100dvh;
      max-height: 100dvh;
      margin: 0;
      border-radius: 0;
    }
    .columns {
      grid-template-columns: 1fr;
    }
  }
</style>

<script lang="ts">
  import { serviceEnabled } from '../runtime/services.svelte';
  import ProviderIcon from './ProviderIcon.svelte';
  import { ADDING, mcp } from './mcp.svelte';
  import McpServerCard from './McpServerCard.svelte';
  import McpServerForm from './McpServerForm.svelte';

  // MCP tool servers embedded directly in the general accounts/providers pane.
  // Shares the live reactive `mcp` store with the dedicated MCP pane so edits,
  // sign-ins and connection checks stay in sync without duplicating state.
  let {
    active = true,
    startAdding = false,
    onopen,
    onaddclose,
  }: {
    active?: boolean;
    startAdding?: boolean;
    onopen?: (section: string) => void;
    onaddclose?: () => void;
  } = $props();

  const extensionOn = $derived(serviceEnabled('mcp'));
  let adding = $state(false);
  let editingName = $state('');
  let visited = $state(false);

  $effect(() => {
    if (startAdding && !adding) {
      mcp.dismiss();
      editingName = '';
      adding = true;
    }
  });
  $effect(() => {
    mcp.setVisible(active);
  });
  $effect(() => {
    if (active && !visited) {
      visited = true;
      void mcp.refresh();
    }
  });

  const servers = $derived(mcp.servers ?? []);
  const pinnedCount = $derived(mcp.attention.length);
  const ordered = $derived([
    ...servers.filter((s) => mcp.attention.includes(s)),
    ...servers.filter((s) => !mcp.attention.includes(s)),
  ]);
  const pageProblem = $derived(
    mcp.problem &&
      (mcp.problem.owner === '' ||
        (mcp.problem.owner !== ADDING && !mcp.server(mcp.problem.owner)))
      ? mcp.problem.text
      : '',
  );

  function leaveForm(): boolean {
    if (!mcp.formDirty) return true;
    if (!confirm('Discard the changes in the open MCP server form?'))
      return false;
    mcp.formDirty = false;
    return true;
  }

  function startEdit(name: string) {
    if (editingName === name || !leaveForm()) return;
    mcp.dismiss();
    adding = false;
    editingName = name;
  }

  function startAdd() {
    if (!leaveForm()) return;
    mcp.dismiss();
    editingName = '';
    adding = true;
  }

  function closeForms() {
    adding = false;
    editingName = '';
    onaddclose?.();
  }
</script>

<section class="service" aria-label="MCP servers">
  <header class="head">
    <ProviderIcon name="mcp" label="MCP servers" size={18} />
    <div class="title">
      <h3>MCP servers</h3>
      <p class="blurb">Tool servers available to every session</p>
    </div>
    {#if servers.length}
      <span class="meta">
        {servers.length} server{servers.length === 1 ? '' : 's'}
        {#if pinnedCount}<span class="warn-chip">
            · {pinnedCount} need{pinnedCount === 1 ? 's' : ''} sign-in
          </span>{/if}
      </span>
    {/if}
  </header>

  {#if mcp.servers === null && !mcp.failure}
    <div class="loading" aria-live="polite">
      <span class="skeleton"></span>
      <span class="sr">Reading MCP servers…</span>
    </div>
  {/if}

  {#if mcp.failure}
    <div class="banner bad" role="alert">
      <span>{mcp.failure}</span>
      <button onclick={() => void mcp.refresh()}>try again</button>
    </div>
  {/if}

  {#if mcp.servers !== null}
    {#if extensionOn === false}
      <div class="banner">
        <span>
          <strong>the MCP extension is off.</strong> Servers stay saved; turn it back
          on in Extensions for sessions to connect.
        </span>
        {#if onopen}<button onclick={() => onopen('extensions')}>
            open extensions
          </button>{/if}
      </div>
    {/if}
    {#if pageProblem}
      <div class="banner bad" role="alert"><span>{pageProblem}</span></div>
    {/if}
    {#if mcp.notice}
      <div class="banner note" role="status">
        <span>{mcp.notice}</span>
        <button
          class="ghost"
          aria-label="Dismiss"
          onclick={() => mcp.dismiss()}
        >
          ✕
        </button>
      </div>
    {/if}

    {#if ordered.length}
      <ul class="rows" aria-label="Configured MCP servers">
        {#each ordered as server, index (server.name)}
          <McpServerCard
            {server}
            flat
            pinned={index < pinnedCount}
            editing={editingName === server.name}
            onedit={() => startEdit(server.name)}
            oneditclose={closeForms}
          />
        {/each}
      </ul>
    {:else if !adding}
      <p class="empty">
        Connect an HTTP MCP URL or a local stdio command to give sessions extra
        tools.
      </p>
    {/if}

    {#if adding}
      <div class="adding">
        <McpServerForm mode="add" onclose={closeForms} />
      </div>
    {:else}
      <button class="add" onclick={startAdd}>+ add an MCP server</button>
    {/if}
  {/if}
</section>

<style>
  .service {
    display: flex;
    flex-direction: column;
    gap: 10px;
    padding: 14px;
    border: 1px solid var(--selected);
    border-radius: 10px;
    background: var(--surface);
    min-width: 0;
  }
  .head {
    display: flex;
    flex-wrap: wrap;
    align-items: center;
    gap: 10px 12px;
  }
  .title {
    flex: 1 1 160px;
    min-width: 0;
  }
  h3 {
    margin: 0;
    font-size: calc(var(--type-lg) * var(--ui-scale));
    font-weight: var(--weight-strong);
  }
  p {
    margin: 0;
  }
  .blurb {
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--ui-scale));
    margin-top: 2px;
  }
  .meta {
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--ui-scale));
    font-variant-numeric: tabular-nums;
  }
  .warn-chip {
    color: var(--danger);
    font-weight: var(--weight-strong);
  }
  .rows {
    list-style: none;
    margin: 0;
    padding: 0;
    display: flex;
    flex-direction: column;
  }
  .empty {
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--ui-scale));
    line-height: 1.5;
  }
  .adding {
    padding-top: 2px;
  }
  .banner {
    display: flex;
    align-items: center;
    justify-content: space-between;
    flex-wrap: wrap;
    gap: 8px 12px;
    padding: 9px 12px;
    border: 1px solid var(--selected);
    border-radius: 8px;
    line-height: 1.45;
    font-size: calc(var(--type-sm) * var(--ui-scale));
  }
  .banner.bad {
    border-color: var(--danger);
  }
  .banner.note {
    border-color: color-mix(in oklab, var(--accent) 45%, var(--selected));
  }
  button {
    font: inherit;
    color: var(--text);
    background: var(--field);
    border: 1px solid var(--selected);
    border-radius: 6px;
    padding: 5px 10px;
    cursor: pointer;
    display: inline-flex;
    align-items: center;
    transition:
      background-color 100ms ease,
      color 100ms ease,
      border-color 100ms ease;
  }
  button:focus-visible {
    outline: 2px solid var(--accent);
    outline-offset: 2px;
  }
  .add {
    align-self: flex-start;
    border-style: dashed;
    background: none;
    color: var(--muted);
  }
  .add:hover {
    color: var(--text);
    border-color: var(--accent);
  }
  .ghost {
    border: 0;
    background: none;
    color: var(--muted);
    padding: 2px 6px;
  }
  .ghost:hover {
    color: var(--text);
  }
  .loading {
    padding: 4px 0;
  }
  .skeleton {
    display: block;
    height: 36px;
    border-radius: 6px;
    background: var(--field);
    opacity: 0.6;
  }
  .sr {
    position: absolute;
    width: 1px;
    height: 1px;
    overflow: hidden;
    clip-path: inset(50%);
    white-space: nowrap;
  }
  @container settings (max-width: 520px) {
    .service {
      padding: 12px;
    }
  }
  @media (prefers-reduced-motion: reduce) {
    button {
      transition: none;
    }
  }
</style>

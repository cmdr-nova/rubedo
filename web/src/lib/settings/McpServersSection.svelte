<script lang="ts">
  import { serviceEnabled } from '../runtime/services.svelte';
  import ProviderIcon from './ProviderIcon.svelte';
  import { ADDING, mcp } from './mcp.svelte';
  import McpServerCard from './McpServerCard.svelte';
  import Icon from '../ui/foundation/Icon.svelte';
  import Button from '../ui/parts/Button.svelte';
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
      <Icon name="circle-alert" />
      <span>{mcp.failure}</span>
      <Button size="sm" onclick={() => void mcp.refresh()}>try again</Button>
    </div>
  {/if}

  {#if mcp.servers !== null}
    {#if extensionOn === false}
      <div class="banner">
        <Icon name="info" />
        <span>
          <strong>the MCP extension is off.</strong> Servers stay saved; turn it back
          on in Extensions for sessions to connect.
        </span>
        {#if onopen}<Button size="sm" onclick={() => onopen('extensions')}>
            open extensions
          </Button>{/if}
      </div>
    {/if}
    {#if pageProblem}
      <div class="banner bad" role="alert">
        <Icon name="circle-alert" /><span>{pageProblem}</span>
      </div>
    {/if}
    {#if mcp.notice}
      <div class="banner note" role="status">
        <Icon name="info" />
        <span>{mcp.notice}</span>
        <Button
          variant="ghost"
          size="sm"
          icon="x"
          label="Dismiss"
          onclick={() => mcp.dismiss()}
        />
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
      <div class="add">
        <Button variant="ghost" size="sm" icon="plus" onclick={startAdd}>
          add an MCP server
        </Button>
      </div>
    {/if}
  {/if}
</section>

<style>
  /* the same card as a service on the providers page */
  .service {
    display: flex;
    flex-direction: column;
    gap: var(--space-4);
    min-width: 0;
    padding: var(--space-6);
    background: var(--raised);
    border-radius: var(--r-lg);
    box-shadow: var(--rise);
  }
  .head {
    display: flex;
    flex-wrap: wrap;
    align-items: center;
    gap: var(--space-4) var(--space-5);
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
    margin-top: 2px;
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--ui-scale));
  }
  .meta {
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--ui-scale));
    font-variant-numeric: tabular-nums;
  }
  .warn-chip {
    color: var(--danger);
    font-weight: var(--weight-medium);
  }
  .rows {
    display: flex;
    flex-direction: column;
    margin: 0;
    padding: 0;
    list-style: none;
  }
  .rows > :global(li + li) {
    border-top: 1px solid var(--line);
  }
  .empty {
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--ui-scale));
    line-height: 1.5;
  }
  .adding {
    padding-top: var(--space-2);
  }
  /* an alert: icon, words, its action at the end */
  .banner {
    display: flex;
    flex-wrap: wrap;
    align-items: flex-start;
    gap: var(--space-4) var(--space-5);
    padding: 10px 12px;
    font-size: calc(var(--type-sm) * var(--ui-scale));
    line-height: 1.5;
    background: var(--field);
    border-radius: var(--r-lg);
  }
  .banner > span {
    flex: 1 1 220px;
  }
  .banner > :global(.icon) {
    margin-top: 2px;
    color: var(--muted);
  }
  .banner > :global(.btn) {
    align-self: center;
  }
  .banner > :global(.btn[data-variant='ghost']:last-child) {
    margin-inline-end: calc(-1 * var(--inset));
  }
  .banner.bad {
    background: var(--danger-soft);
  }
  .banner.bad > :global(.icon) {
    color: var(--danger);
  }
  .banner.note {
    background: var(--accent-soft);
  }
  .banner.note > :global(.icon) {
    color: var(--accent);
  }
  /* as on the providers page: the plus's strokes start 3px inside its 14px
     box, and the buttons' line box sits (24px - 1lh) / 2 above their bottom */
  .add {
    display: flex;
    margin-block-end: calc((1lh - var(--h-sm)) / 2);
    font-size: calc(var(--type-sm) * var(--ui-scale));
  }
  .add > :global(.btn) {
    margin-inline-start: calc(-1 * var(--inset) - 3px);
  }
  .loading {
    padding: var(--space-2) 0;
  }
  .skeleton {
    display: block;
    height: 40px;
    background: linear-gradient(
        90deg,
        var(--field) 30%,
        color-mix(in oklab, var(--field), var(--surface) 60%) 50%,
        var(--field) 70%
      )
      0 0 / 300% 100%;
    border-radius: var(--r-sm);
    animation: shimmer 1.6s linear infinite;
  }
  @keyframes shimmer {
    from {
      background-position: 100% 0;
    }
    to {
      background-position: 0 0;
    }
  }
  .sr {
    position: absolute;
    width: 1px;
    height: 1px;
    overflow: hidden;
    clip-path: inset(50%);
    white-space: nowrap;
  }
  @media (prefers-reduced-motion: reduce) {
    .skeleton {
      animation: none;
    }
  }
</style>

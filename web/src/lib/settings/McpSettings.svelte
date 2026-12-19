<script lang="ts">
  import { serviceEnabled } from '../runtime/services.svelte';
  const extensionOn = $derived(serviceEnabled('mcp'));
  import SettingsEmpty from './SettingsEmpty.svelte';
  import SettingsPane from './SettingsPane.svelte';
  import { ADDING, mcp } from './mcp.svelte';
  import McpServerCard from './McpServerCard.svelte';
  import McpServerForm from './McpServerForm.svelte';
  import Icon from '../ui/foundation/Icon.svelte';
  import Button from '../ui/parts/Button.svelte';

  // The unified MCP page: every configured server, the ones that need the
  // user's sign-in pinned at the top, and the add form. The store keeps
  // working while Settings is closed (App.svelte holds the watch).
  let {
    active = true,
    onopen,
  }: { active?: boolean; onopen?: (section: 'extensions') => void } = $props();

  let adding = $state(false);
  let editingName = $state('');
  let visited = $state(false);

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
  // One keyed list, pinned first: a server that starts or stops needing a
  // sign-in moves within it, so its card (and an open edit form, with what
  // was typed into it) is moved, not torn down and rebuilt.
  const pinnedCount = $derived(mcp.attention.length);
  const summaryLine = $derived.by(() => {
    const total = servers.length;
    const off = servers.filter((s) => !s.enabled).length;
    const parts = [`${total} server${total === 1 ? '' : 's'}`];
    if (pinnedCount)
      parts.push(
        `${pinnedCount} need${pinnedCount === 1 ? 's' : ''} your sign-in`,
      );
    if (off) parts.push(`${off} off`);
    return parts.join(' · ');
  });
  const ordered = $derived([
    ...servers.filter((s) => mcp.attention.includes(s)),
    ...servers.filter((s) => !mcp.attention.includes(s)),
  ]);
  // A failure whose card or form is not on screen is said at the top.
  const pageProblem = $derived(
    mcp.problem &&
      (mcp.problem.owner === '' ||
        (mcp.problem.owner !== ADDING && !mcp.server(mcp.problem.owner)))
      ? mcp.problem.text
      : '',
  );

  // Only one form at a time; leaving one with typing in it asks first.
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
  }
</script>

<SettingsPane>
  {#if mcp.servers === null && !mcp.failure}
    <div class="loading" aria-live="polite">
      <span class="skeleton"></span><span class="skeleton"></span>
      <span class="visually-hidden">Reading MCP servers…</span>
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
    {#if extensionOn === false && (servers.length || adding)}
      <div class="banner">
        <Icon name="info" />
        <span>
          <strong>the MCP extension is off.</strong> your servers are still saved.
          turn on the extension to let sessions connect to them.
        </span>
        <Button size="sm" onclick={() => onopen?.('extensions')}>
          open extensions
        </Button>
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

    {#if servers.length || adding}
      <div class="toolbar">
        <span class="count">{servers.length ? summaryLine : 'new server'}</span>
        {#if !adding}
          <Button variant="primary" size="sm" icon="plus" onclick={startAdd}>
            add server
          </Button>
        {/if}
      </div>
    {/if}

    {#if adding}
      <div class="adding">
        <McpServerForm mode="add" onclose={closeForms} />
      </div>
    {/if}

    {#if servers.length === 0 && !adding}
      <SettingsEmpty
        title={extensionOn === false ? 'MCP is off' : 'no MCP servers yet'}
        description={extensionOn === false
          ? 'You can add servers now. Turn on the MCP extension to use them in a session.'
          : 'Add an HTTP address or a command that starts a server.'}
        action="add server"
        onclick={startAdd}
        secondary={extensionOn === false && onopen
          ? { label: 'open extensions', onclick: () => onopen('extensions') }
          : undefined}
      />
    {/if}

    {#if ordered.length}
      <ul class="rows" aria-label="MCP servers">
        {#each ordered as server, index (server.name)}
          {#if pinnedCount && index === 0}
            <li class="group" role="presentation">needs your sign-in</li>
          {:else if pinnedCount && index === pinnedCount}
            <li class="group" role="presentation">everything else</li>
          {/if}
          <McpServerCard
            {server}
            pinned={index < pinnedCount}
            editing={editingName === server.name}
            onedit={() => startEdit(server.name)}
            oneditclose={closeForms}
          />
        {/each}
      </ul>
    {/if}
  {/if}
</SettingsPane>

<style>
  .toolbar {
    display: flex;
    align-items: center;
    justify-content: space-between;
    gap: var(--space-5);
  }
  .count {
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--ui-scale));
  }
  .rows {
    display: flex;
    flex-direction: column;
    gap: var(--space-5);
    margin: 0;
    padding: 0;
    list-style: none;
  }
  .group {
    margin: var(--space-5) 0 0;
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--ui-scale));
    font-weight: var(--weight-medium);
  }
  .group:first-child {
    margin-top: 0;
    color: var(--danger);
  }
  /* an alert: icon, words, its action at the end */
  .banner {
    display: flex;
    flex-wrap: wrap;
    align-items: flex-start;
    gap: var(--space-4) var(--space-5);
    padding: 10px 12px;
    line-height: 1.5;
    background: var(--field);
    border-radius: var(--r-lg);
  }
  .banner > span {
    flex: 1 1 260px;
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
  .loading {
    display: flex;
    flex-direction: column;
    gap: var(--space-4);
  }
  .skeleton {
    display: block;
    height: 58px;
    background: linear-gradient(
        90deg,
        var(--field) 30%,
        color-mix(in oklab, var(--field), var(--surface) 60%) 50%,
        var(--field) 70%
      )
      0 0 / 300% 100%;
    border-radius: var(--r-lg);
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
  .visually-hidden {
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

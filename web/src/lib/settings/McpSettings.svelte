<script lang="ts">
  import { mcp } from './mcp.svelte';
  import McpServerCard from './McpServerCard.svelte';
  import McpServerForm from './McpServerForm.svelte';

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
        (mcp.problem.owner !== 'new' && !mcp.server(mcp.problem.owner)))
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

<div class="pane">
  <p class="intro">
    MCP servers give sessions their tools. Every session on this daemon shares
    them, and picks up changes when it reloads.
  </p>

  {#if mcp.servers === null && !mcp.failure}
    <div class="loading" aria-live="polite">
      <span class="skeleton"></span><span class="skeleton"></span>
      <span class="visually-hidden">Reading MCP servers…</span>
    </div>
  {/if}
  {#if mcp.failure}
    <div class="banner bad" role="alert">
      <span>{mcp.failure}</span>
      <button onclick={() => void mcp.refresh()}>try again</button>
    </div>
  {/if}

  {#if mcp.servers !== null}
    {#if mcp.extensionOn === false}
      <div class="banner">
        <span
          ><strong>The MCP extension is off.</strong> Servers stay saved, but no session
          connects to them until it is on.</span
        >
        <button onclick={() => onopen?.('extensions')}>open extensions</button>
      </div>
    {/if}
    {#if pageProblem}
      <div class="banner bad" role="alert"><span>{pageProblem}</span></div>
    {/if}
    {#if mcp.notice}
      <div class="banner note" role="status">
        <span>{mcp.notice}</span>
        <button class="ghost" aria-label="Dismiss" onclick={() => mcp.dismiss()}
          >✕</button
        >
      </div>
    {/if}

    {#if servers.length || adding}
      <div class="toolbar">
        <span class="count">{servers.length ? summaryLine : 'New server'}</span>
        {#if !adding}
          <button class="primary" onclick={startAdd}>
            <span aria-hidden="true">+</span> add server
          </button>
        {/if}
      </div>
    {/if}

    {#if adding}
      <div class="adding">
        <McpServerForm mode="add" onclose={closeForms} />
      </div>
    {/if}

    {#if servers.length === 0 && !adding}
      <div class="empty">
        <span class="empty-glyph" aria-hidden="true">
          <svg viewBox="0 0 24 24" width="22" height="22"
            ><path
              d="M9 3v4M15 3v4M7 7h10v4a5 5 0 0 1-10 0V7zM12 16v5"
              fill="none"
              stroke="currentColor"
              stroke-width="1.6"
              stroke-linecap="round"
              stroke-linejoin="round"
            /></svg
          >
        </span>
        <strong>No MCP servers yet</strong>
        <p>
          Add one by its address (http) or by the command that starts it
          (stdio).
        </p>
        <button class="primary" onclick={startAdd}>add your first server</button
        >
      </div>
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
</div>

<style>
  .pane {
    display: flex;
    flex-direction: column;
    gap: 14px;
    color: var(--text);
    font-size: calc(var(--type-md) * var(--ui-scale, 1));
  }
  p {
    margin: 0;
  }
  .intro {
    color: var(--muted);
    line-height: 1.5;
    max-width: 62ch;
  }
  .toolbar {
    display: flex;
    align-items: center;
    justify-content: space-between;
    gap: 12px;
    padding-top: 2px;
  }
  .count {
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--ui-scale));
  }
  .rows {
    list-style: none;
    margin: 0;
    padding: 0;
    display: flex;
    flex-direction: column;
    gap: 8px;
  }
  .group {
    margin: 10px 0 0 2px;
    color: var(--faint);
    font-size: calc(var(--type-2xs) * var(--ui-scale));
    font-weight: var(--weight-strong);
    letter-spacing: 0.06em;
    text-transform: uppercase;
  }
  .group:first-child {
    margin-top: 0;
    color: var(--danger);
  }
  .banner {
    display: flex;
    align-items: center;
    flex-wrap: wrap;
    gap: 10px 14px;
    padding: 10px 12px 10px 14px;
    border: 1px solid var(--selected);
    border-radius: 8px;
    line-height: 1.45;
  }
  .banner > span {
    flex: 1 1 260px;
  }
  .banner.bad {
    border-color: var(--danger);
    background: color-mix(in oklab, var(--danger) 6%, transparent);
  }
  .banner.note {
    border-color: transparent;
    background: var(--open-tint);
  }
  .empty {
    display: flex;
    flex-direction: column;
    align-items: center;
    text-align: center;
    gap: 8px;
    padding: 32px 20px;
    border: 1px dashed var(--selected);
    border-radius: 10px;
    color: var(--muted);
    line-height: 1.5;
  }
  .empty strong {
    color: var(--text);
    font-size: calc(var(--type-lg) * var(--ui-scale));
  }
  .empty .primary {
    margin-top: 6px;
  }
  .empty-glyph {
    display: grid;
    place-items: center;
    width: 44px;
    height: 44px;
    border-radius: 12px;
    background: var(--open-tint);
    color: var(--accent);
  }
  .loading {
    display: flex;
    flex-direction: column;
    gap: 8px;
  }
  .skeleton {
    position: relative;
    overflow: hidden;
    height: 58px;
    border-radius: 10px;
    background: var(--well);
  }
  .skeleton::after {
    position: absolute;
    inset: 0;
    background: linear-gradient(90deg, transparent, var(--field), transparent);
    content: '';
    animation: shimmer 1.4s ease-in-out infinite;
  }
  @keyframes shimmer {
    from {
      transform: translateX(-100%);
    }
    to {
      transform: translateX(100%);
    }
  }
  button {
    font: inherit;
    color: var(--text);
    background: var(--field);
    border: 1px solid var(--selected);
    border-radius: 6px;
    padding: 5px 11px;
    cursor: pointer;
    white-space: nowrap;
  }
  button:focus-visible {
    outline: 2px solid var(--accent);
    outline-offset: 2px;
  }
  .primary {
    background: var(--accent);
    border-color: var(--accent);
    color: var(--surface);
  }
  .ghost {
    background: none;
    border-color: transparent;
    color: var(--muted);
    padding: 2px 8px;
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
    .skeleton::after {
      animation: none;
    }
  }

  /* hover: every button answers the pointer. --selected is a translucent overlay
     that all but vanishes over --field in dark themes, so tint toward the text. */
  button {
    transition:
      background-color 100ms ease,
      border-color 100ms ease,
      color 100ms ease;
  }
  button:hover:not(:disabled) {
    background: color-mix(in oklab, var(--field), var(--text) 12%);
    border-color: color-mix(in oklab, var(--text) 28%, transparent);
  }
  .primary:hover:not(:disabled) {
    background: color-mix(in oklab, var(--accent), var(--text) 16%);
    border-color: color-mix(in oklab, var(--accent), var(--text) 16%);
  }
  .ghost:hover:not(:disabled) {
    background: color-mix(in oklab, var(--text) 10%, transparent);
    border-color: transparent;
  }
  button:active:not(:disabled) {
    filter: brightness(0.96);
  }
  @media (prefers-reduced-motion: reduce) {
    button {
      transition: none;
    }
  }
</style>

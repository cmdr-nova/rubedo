<script lang="ts">
  import { serviceEnabled } from './runtime/services.svelte';
  const enabled = $derived(serviceEnabled('browser'));
  import { listBrowsers } from './api';
  import {
    newest,
    startedAt,
    targetLabel,
    type BrowserHandle,
    type Target,
  } from './runtime/browser-view';
  import { browserPresence, probeTabs } from './runtime/browsers.svelte';
  import { ago } from './ui/format';
  import MenuButton from './MenuButton.svelte';

  // The agent's browsers and their tabs, listed before a browser window opens,
  // as the jobs button lists jobs: a pick opens the window on that browser and
  // tab. Shown only while the session holds a browser.
  let {
    sessionId,
    onopen,
    up = false,
  }: {
    sessionId: string;
    onopen: (pick: { browserId: string; targetId: string | null }) => void;
    up?: boolean;
  } = $props();

  type Listed = {
    browser: BrowserHandle;
    targets: Target[];
    active: string | null;
  };
  let open = $state(false);
  let rows = $state<Listed[] | null>(null);
  let problem = $state('');

  $effect(() => (enabled ? browserPresence.watch() : undefined));

  // Asked each time the list opens: tabs come and go while it is shut.
  $effect(() => {
    if (!enabled || !open) return;
    const abort = new AbortController();
    problem = '';
    rows = null;
    void (async () => {
      try {
        const browsers = await listBrowsers(sessionId, abort.signal);
        const first = newest(browsers);
        browsers.sort(
          (a, b) =>
            Number(b.id === first) - Number(a.id === first) ||
            startedAt(b.registered_at) - startedAt(a.registered_at),
        );
        const found = await Promise.all(
          browsers.map(async (browser) => ({
            browser,
            ...(await probeTabs(sessionId, browser.id, abort.signal)),
          })),
        );
        if (!abort.signal.aborted) rows = found;
      } catch (error) {
        if (!abort.signal.aborted)
          problem = String((error as Error).message ?? error);
      }
    })();
    return () => abort.abort();
  });

  function pick(browserId: string, targetId: string | null) {
    open = false;
    onopen({ browserId, targetId });
  }

  /** What a browser's row says: who started it, and how long ago. */
  function label(browser: BrowserHandle): string {
    return browser.owned ? 'agent browser' : 'attached browser';
  }

  function when(browser: BrowserHandle): string {
    const at = startedAt(browser.registered_at);
    return at ? ago(new Date(at).toISOString()) : '';
  }

  function host(target: Target): string {
    try {
      return new URL(target.url).host;
    } catch {
      return '';
    }
  }
</script>

{#if enabled && browserPresence.has(sessionId)}
  <MenuButton label="the agent's browser" {up} bind:open>
    {#snippet icon()}
      <svg viewBox="0 0 16 16" width="15" height="15" aria-hidden="true">
        <circle
          cx="8"
          cy="8"
          r="6"
          fill="none"
          stroke="currentColor"
          stroke-width="1.4"
        /><circle
          cx="8"
          cy="8"
          r="2.4"
          fill="none"
          stroke="currentColor"
          stroke-width="1.4"
        /><path
          d="M8 5.6h5.4M10.08 9.2 7.4 13.9M5.92 9.2 3.2 4.55"
          fill="none"
          stroke="currentColor"
          stroke-width="1.4"
          stroke-linecap="round"
        />
      </svg>
    {/snippet}
    {#if problem}
      <li class="note">{problem}</li>
    {:else if !rows}
      <li class="note">looking for tabs…</li>
    {:else if !rows.length}
      <li class="note">no browser</li>
    {:else}
      {#each rows as { browser, targets, active } (browser.id)}
        {#if rows.length > 1 || !targets.length}
          <li>
            <button onclick={() => pick(browser.id, null)}>
              <span class="name">{label(browser)}</span>
              <span class="detail">
                {targets.length} tab{targets.length === 1 ? '' : 's'}
              </span>
              <span class="when">{when(browser)}</span>
            </button>
          </li>
        {/if}
        {#if targets.length}
          <li class="tree-branch" class:flat={rows.length === 1}>
            <ul class="children">
              {#each targets as target (target.id)}
                <li>
                  <button
                    class:current={target.id === active}
                    onclick={() => pick(browser.id, target.id)}
                  >
                    <span class="name" title={target.url}>
                      {targetLabel(target)}
                    </span>
                    <span class="detail">{host(target)}</span>
                    <span class="when">
                      {target.id === active ? 'showing' : ''}
                    </span>
                  </button>
                </li>
              {/each}
            </ul>
          </li>
        {/if}
      {/each}
    {/if}
  </MenuButton>
{/if}

<style>
  .name {
    overflow: hidden;
    font-size: calc(var(--type-sm) * var(--ui-scale));
    white-space: nowrap;
    text-overflow: ellipsis;
  }
  .detail {
    overflow: hidden;
    max-width: 18ch;
    color: var(--muted);
    font-family: var(--mono);
    font-size: calc(var(--type-xs) * var(--ui-scale));
    white-space: nowrap;
    text-overflow: ellipsis;
  }
  .current .name {
    color: var(--accent);
  }
  .note {
    padding: 6px 10px;
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--ui-scale));
  }
  .tree-branch {
    --rail-line: color-mix(in oklab, var(--text) 20%, transparent);
  }
  .children {
    margin: 0;
    padding: 0 0 0 18px;
    list-style: none;
  }
  .flat > .children {
    padding: 0;
  }
  .children > li,
  .children > li > button {
    position: relative;
  }
  .tree-branch:not(.flat) > .children > li:not(:last-child)::before,
  .tree-branch:not(.flat) > .children > li:last-child > button::before,
  .tree-branch:not(.flat) > .children > li > button::after {
    position: absolute;
    left: -9px;
    background: var(--rail-line);
    content: '';
    pointer-events: none;
  }
  .tree-branch:not(.flat) > .children > li:not(:last-child)::before {
    top: 0;
    bottom: 0;
    width: 1px;
  }
  .tree-branch:not(.flat) > .children > li:last-child > button::before {
    top: 0;
    bottom: 50%;
    width: 1px;
  }
  .tree-branch:not(.flat) > .children > li > button::after {
    top: 50%;
    width: 7px;
    height: 1px;
  }
</style>

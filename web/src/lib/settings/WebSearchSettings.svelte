<script lang="ts">
  import SettingsEmpty from './SettingsEmpty.svelte';
  import SettingsPane from './SettingsPane.svelte';
  import { hosted } from '../mode';
  import { tick } from 'svelte';
  import { cubicOut } from 'svelte/easing';
  import {
    ApiError,
    changeWebSearchProvider,
    listWebSearchProviders,
    type WebSearchChange,
    type WebSearchProvider,
  } from '../api';

  // The /web-search page: providers in the order a search tries them. The top
  // one that is on searches; the rest are fallbacks, called only when every one
  // above fails or finds nothing. The order is global (extensions.json).
  // Changes show at once and go to the daemon one at a time, in order; the
  // list is read again once they are all through, or when one fails.
  let {
    active = true,
    onopen,
  }: {
    active?: boolean;
    onopen?: (section: 'extensions' | 'configuration') => void;
  } = $props();

  let providers = $state.raw<WebSearchProvider[]>([]);
  let loaded = $state(false);
  let off = $state(false);
  let problem = $state('');
  let queued = 0;
  let queue: Promise<unknown> = Promise.resolve();
  let controller: AbortController | undefined;
  let list = $state<HTMLElement>();
  // Rows glide to their new places; people who ask for less motion get none.
  // Like svelte's flip, but the measured move is divided by the canvas zoom:
  // the window may be scaled, and the translate applies before that scale.
  const still =
    typeof matchMedia === 'function' &&
    matchMedia('(prefers-reduced-motion: reduce)').matches;
  function glide(
    node: HTMLElement,
    { from, to }: { from: DOMRect; to: DOMRect },
  ) {
    const scale = node.offsetWidth ? to.width / node.offsetWidth : 1;
    const dx = (from.left - to.left) / scale;
    const dy = (from.top - to.top) / scale;
    if (still || (!dx && !dy)) return { duration: 0 };
    return {
      duration: 220,
      easing: cubicOut,
      css: (_t: number, u: number) =>
        `transform: translate(${u * dx}px, ${u * dy}px)`,
    };
  }

  const firstOn = $derived(
    providers.find((provider) => provider.enabled)?.name,
  );
  const ranks = $derived.by(() => {
    const out = new Map<string, number>();
    for (const provider of providers)
      if (provider.enabled) out.set(provider.name, out.size + 1);
    return out;
  });

  // Read again whenever the section is shown: the TUI's /web-search page
  // changes the same order.
  $effect(() => {
    if (active) load();
  });
  $effect(() => () => controller?.abort());

  async function load() {
    if (queued) return;
    controller?.abort();
    const read = new AbortController();
    controller = read;
    try {
      const next = await listWebSearchProviders(read.signal);
      if (read.signal.aborted || queued) return;
      providers = next;
      off = false;
    } catch (error) {
      if (read.signal.aborted) return;
      if (error instanceof ApiError && error.status === 404) {
        off = true;
        providers = [];
      } else problem = error instanceof Error ? error.message : String(error);
    } finally {
      if (!read.signal.aborted) loaded = true;
    }
  }

  function local(name: string, change: WebSearchChange): WebSearchProvider[] {
    const at = providers.findIndex((provider) => provider.name === name);
    if (at < 0) return providers;
    if (change === 'toggle')
      return providers.map((provider, index) =>
        index === at ? { ...provider, enabled: !provider.enabled } : provider,
      );
    const to = change === 'up' ? at - 1 : at + 1;
    if (to < 0 || to >= providers.length) return providers;
    const next = [...providers];
    [next[at], next[to]] = [next[to], next[at]];
    return next;
  }

  async function change(name: string, kind: WebSearchChange, focus?: string) {
    const next = local(name, kind);
    if (next === providers) return;
    problem = '';
    providers = next;
    if (focus) {
      // A keyed move can take focus with the row; put it back on the control.
      await tick();
      list
        ?.querySelector<HTMLElement>(
          `[data-name="${CSS.escape(name)}"] [data-control="${focus}"]`,
        )
        ?.focus();
    }
    queued++;
    queue = queue.then(async () => {
      try {
        await changeWebSearchProvider(name, kind);
      } catch (error) {
        problem = error instanceof Error ? error.message : String(error);
      } finally {
        queued--;
        if (!queued) await load();
      }
    });
  }

  function keydown(event: KeyboardEvent, name: string) {
    if (!event.altKey || event.ctrlKey || event.metaKey) return;
    if (event.key !== 'ArrowUp' && event.key !== 'ArrowDown') return;
    event.preventDefault();
    const control =
      (event.target as HTMLElement).closest<HTMLElement>('[data-control]')
        ?.dataset.control ?? 'toggle';
    change(name, event.key === 'ArrowUp' ? 'up' : 'down', control);
  }
</script>

<SettingsPane>
  {#if problem}<div class="banner bad" role="alert">{problem}</div>{/if}
  {#if !loaded}<p class="muted">Loading providers…</p>
  {:else if off}
    <SettingsEmpty
      title="web search is off"
      description="Turn on the web-search extension to choose its providers."
      action="open extensions"
      onclick={onopen && (() => onopen('extensions'))}
    />
  {:else if !providers.length}
    <SettingsEmpty
      title="no search providers available"
      description="Enable a search provider’s extension (Claude, ChatGPT, Gemini, Perplexity or Exa)."
      action="open extensions"
      onclick={onopen && (() => onopen('extensions'))}
    />
  {:else}
    {#if !firstOn}<div class="banner bad" role="status">
        Every provider is off, so web searches fail until one is turned on.
      </div>{/if}
    <ol
      class="providers"
      aria-label="Web search providers, in the order they are tried"
      bind:this={list}
    >
      {#each providers as provider, index (provider.name)}
        <!-- svelte-ignore a11y_no_noninteractive_element_interactions (Alt+arrows move the row whose control has focus) -->
        <li
          data-name={provider.name}
          class:off={!provider.enabled}
          animate:glide
          onkeydown={(event) => keydown(event, provider.name)}
        >
          <span class="rank" aria-hidden="true"
            >{provider.enabled ? ranks.get(provider.name) : '–'}</span
          >
          <div class="who">
            <strong title={provider.name}>{provider.label}</strong>
          </div>
          <div class="moves">
            <button
              data-control="up"
              aria-label={`Move ${provider.label} up`}
              title="Move up (Alt+↑)"
              disabled={hosted || index === 0}
              onclick={() => change(provider.name, 'up', 'up')}>↑</button
            >
            <button
              data-control="down"
              aria-label={`Move ${provider.label} down`}
              title="Move down (Alt+↓)"
              disabled={hosted || index === providers.length - 1}
              onclick={() => change(provider.name, 'down', 'down')}>↓</button
            >
          </div>
          <button
            data-control="toggle"
            class="toggle"
            class:enabled={provider.enabled}
            aria-pressed={provider.enabled}
            aria-label={`${provider.enabled ? 'Turn off' : 'Turn on'} ${provider.label}`}
            disabled={hosted}
            onclick={() => change(provider.name, 'toggle')}
            >{provider.enabled ? 'on' : 'off'}</button
          >
        </li>
      {/each}
    </ol>
    {#if hosted}<p class="hint">
        The search order applies to every session. Change it in Albedo on the
        computer it runs on.
      </p>{/if}
    <p class="hint">
      Use Alt+↑ or Alt+↓ to reorder. Choose search models in {#if onopen}<button
          class="link"
          onclick={() => onopen('configuration')}>extension settings</button
        >{:else}extension settings{/if}.
    </p>
  {/if}
</SettingsPane>

<style>
  p {
    margin: 0;
  }
  .muted {
    color: var(--muted);
    line-height: 1.5;
  }
  button {
    font: inherit;
    color: var(--text);
    background: var(--field);
    border: 1px solid var(--selected);
    border-radius: 6px;
    padding: 6px 10px;
    cursor: pointer;
  }
  button:disabled {
    opacity: 0.35;
    cursor: default;
  }
  button:focus-visible {
    outline: 2px solid var(--accent);
    outline-offset: 2px;
  }
  .banner {
    padding: 12px;
    border: 1px solid var(--selected);
    border-radius: 8px;
  }
  .bad {
    border-color: var(--danger);
  }
  .providers {
    list-style: none;
    margin: 0;
    padding: 0;
    display: flex;
    flex-direction: column;
    border: 1px solid var(--selected);
    border-radius: 10px;
  }
  li {
    display: flex;
    align-items: center;
    gap: 12px;
    padding: 12px 14px;
    min-width: 0;
  }
  li + li {
    border-top: 1px solid var(--selected);
  }
  .rank {
    flex: none;
    display: grid;
    place-items: center;
    width: 26px;
    height: 26px;
    color: var(--muted);
    font-weight: var(--weight-strong);
    font-variant-numeric: tabular-nums;
  }
  .who {
    flex: 1;
    display: flex;
    flex-direction: column;
    gap: 3px;
    min-width: 0;
  }
  li.off strong {
    color: var(--muted);
  }
  .moves {
    display: flex;
    gap: 4px;
  }
  .moves button {
    width: 30px;
    padding: 5px 0;
    line-height: 1;
  }
  .toggle {
    min-width: 42px;
  }
  .toggle.enabled {
    color: var(--accent);
    background: var(--open-tint);
    border-color: transparent;
  }
  .hint {
    color: var(--faint);
    font-size: calc(var(--type-sm) * var(--ui-scale));
    line-height: 1.5;
  }
  .link {
    padding: 0;
    border: 0;
    background: none;
    color: var(--accent);
    text-decoration: underline;
    text-underline-offset: 2px;
  }
  @container settings (max-width: 520px) {
    li {
      gap: 8px;
      padding: 10px;
    }
  }
</style>

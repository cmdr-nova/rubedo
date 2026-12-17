<script lang="ts">
  import LimitRows from './LimitRows.svelte';
  import { dismissal, keepFocus } from './ui/popover';
  import {
    USAGE_COPY,
    countText,
    failedText,
    groupLimits,
    offsetName,
    percentOf,
    sinceText,
    troubled,
    usageNote,
  } from './usage/usage';
  import { pokeUsage, watchUsage, type Reading } from './usage/usageWatch';

  // The top bar's usage pane (robot-docs/web.md): a click elsewhere or Escape
  // closes it, and the focus goes back to the button that opened it. Today's
  // totals lead, because that is what the pane is opened to check, and the
  // limits follow in the same order and the same words as the window and the
  // phone's sheet.
  let { onwindow, onclose }: { onwindow: () => void; onclose: () => void } =
    $props();
  let pane = $state<HTMLDivElement>();
  let reading = $state<Reading>();
  $effect(() => watchUsage((next) => (reading = next), { days: 1 }));
  // The focus goes into the pane so the keyboard can reach it, and comes back
  // to the button when the pane closes.
  $effect(() => {
    const back = keepFocus();
    pane?.focus();
    return back;
  });
  $effect(() =>
    dismissal(
      (target) =>
        !!pane?.contains(target) || !!target.closest('[data-usage-toggle]'),
      onclose,
    ),
  );
  const today = $derived(reading?.usage.data?.days.at(-1));
  const groups = $derived(groupLimits(reading?.limits.data ?? []));
  const cached = $derived(
    today ? percentOf(today.cached_input_tokens, today.input_tokens) : null,
  );
  const usageStale = $derived(
    reading?.usage.state === 'stale' && reading.usage.refreshedAt !== null,
  );
  const limitsStale = $derived(
    reading?.limits.state === 'stale' && reading.limits.refreshedAt !== null,
  );

  /** How old a stale reading is: "as of 4 min ago", never a symbol for the first minute. */
  function asOf(resource: { refreshedAt: number | null } | undefined): string {
    if (!reading || !resource || resource.refreshedAt === null) return '';
    return `as of ${sinceText(reading.now - resource.refreshedAt)} · `;
  }

  /** The whole picture in a window of its own, which tiles and docks like any other. */
  function details() {
    onclose();
    onwindow();
  }
</script>

<div
  class="pane side-pane"
  bind:this={pane}
  tabindex="-1"
  role="dialog"
  aria-labelledby="usage-menu-title"
>
  <header>
    <h2 id="usage-menu-title">usage &amp; limits</h2>
    <button class="close" aria-label="close usage" onclick={onclose}>×</button>
  </header>
  <div class="content">
    <section aria-label="today in albedo">
      <h3>today in albedo</h3>
      <p class="scope">
        {usageNote(reading ? offsetName(reading.offset) : offsetName(0))}
      </p>
      {#if !reading || reading.usage.state === 'loading'}
        <p class="status" role="status">{USAGE_COPY.readingUsage}</p>
      {:else if reading.usage.state === 'error'}
        <p class="status bad" role="status">
          {USAGE_COPY.usageFailed}
          <button onclick={pokeUsage}>{USAGE_COPY.retry}</button>
        </p>
      {:else if !today}
        <p class="status">no calls today</p>
      {:else}
        <div class="tiles">
          <div
            class="tile"
            title="{today.calls.toLocaleString()} provider calls"
          >
            <b>{countText(today.calls)}</b>
            <span>provider calls</span>
            {#if today.errors}<span
                class="sub"
                class:bad={troubled(today.errors, today.calls)}
              >
                {failedText(today.errors)} failed
              </span>{/if}
          </div>
          <div
            class="tile"
            title="{today.input_tokens.toLocaleString()} input tokens, {today.cached_input_tokens.toLocaleString()} of them served from cache"
          >
            <b>{countText(today.input_tokens)}</b>
            <span>input tokens</span>
            {#if cached !== null}<span class="sub">{cached}% cached</span>{/if}
          </div>
          <!-- The sub-lines here are the two a glance needs; reasoning stays in the hover and in the window. -->
          <div
            class="tile"
            title="{today.output_tokens.toLocaleString()} output tokens, {today.reasoning_tokens.toLocaleString()} of them reasoning"
          >
            <b>{countText(today.output_tokens)}</b>
            <span>output tokens</span>
          </div>
        </div>
        {#if today.calls === 0}<p class="scope">no calls today</p>{/if}
        {#if usageStale}
          <p class="stale">
            {asOf(reading.usage)}{USAGE_COPY.usageStale}
            <button onclick={pokeUsage}>{USAGE_COPY.retry}</button>
          </p>
        {/if}
      {/if}
    </section>
    <section aria-label="limits">
      <h3>limits</h3>
      <p class="scope">{USAGE_COPY.limitsNote}</p>
      {#if !reading || reading.limits.state === 'loading'}
        <p class="status" role="status">{USAGE_COPY.readingLimits}</p>
      {:else if reading.limits.state === 'error'}
        <p class="status bad" role="status">
          {USAGE_COPY.limitsFailed}
          <button onclick={pokeUsage}>{USAGE_COPY.retry}</button>
        </p>
      {:else}
        {#if limitsStale}
          <p class="stale">
            {asOf(reading.limits)}{USAGE_COPY.limitsStale}
            <button onclick={pokeUsage}>{USAGE_COPY.retry}</button>
          </p>
        {/if}
        {#if groups.length}
          <LimitRows
            {groups}
            now={reading.now}
            stale={reading.limits.state === 'stale'}
          />
        {:else}
          <p class="status">{USAGE_COPY.noLimits}</p>
        {/if}
      {/if}
    </section>
  </div>
  <footer>
    <button class="details" onclick={details}>
      {USAGE_COPY.details}
    </button><button class="refresh" onclick={pokeUsage}>
      {USAGE_COPY.refresh}
    </button>
  </footer>
</div>

<style>
  /* Where it hangs and how it is shadowed is `.side-pane` (app.css); a header that
     stays, the reading that scrolls, and the two actions under it. */
  .pane {
    display: grid;
    grid-template-rows: auto minmax(0, 1fr) auto;
    /* Three tiles side by side need their width to grow with the text. */
    width: min(calc(360px * var(--ui-scale)), calc(100vw - 20px));
    color: var(--text);
    overflow: hidden;
  }
  .pane:focus-visible {
    outline: 2px solid var(--focus-ring);
    outline-offset: 2px;
  }
  header {
    display: flex;
    align-items: center;
    justify-content: space-between;
    padding: 12px 14px 4px 18px;
    gap: 8px;
  }
  h2 {
    margin: 0;
    font-size: calc(var(--type-xl) * var(--ui-scale));
    font-weight: var(--weight-strong);
  }
  h3 {
    margin: 0 0 6px;
    font-size: calc(var(--type-md) * var(--ui-scale));
    font-weight: var(--weight-strong);
  }
  /* A pane under the top bar is chrome, not a window, so the limits it draws take the pane's own
     text size (LimitRows follows the surface it sits in) and the user's size preference applies. */
  .content {
    --canvas-scale: var(--ui-scale);
    display: grid;
    gap: 22px;
    min-height: 0;
    padding: 10px 18px 18px;
    overflow-y: auto;
    overscroll-behavior: contain;
    scrollbar-width: thin;
  }
  .scope {
    margin: 0 0 10px;
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--ui-scale));
    line-height: 1.4;
  }
  .status {
    margin: 12px 0;
    color: var(--muted);
    font-size: calc(var(--type-md) * var(--ui-scale));
    line-height: 1.5;
  }
  .bad {
    color: var(--danger);
  }
  /* Spaced as the window spaces it: room under it before the rows it is about. */
  .stale {
    display: flex;
    flex-wrap: wrap;
    gap: 4px 8px;
    align-items: baseline;
    margin: 0 0 10px;
    color: var(--danger);
    font-size: calc(var(--type-sm) * var(--ui-scale));
    line-height: 1.5;
  }
  .tiles {
    display: grid;
    grid-template-columns: repeat(3, minmax(0, 1fr));
    gap: 8px;
    margin: 12px 0 8px;
  }
  .tile {
    display: grid;
    align-content: start;
    gap: 2px;
    min-width: 0;
    padding: 8px 10px;
    background: var(--well);
    border-radius: 9px;
  }
  .tile b {
    font-size: calc(var(--type-2xl) * var(--ui-scale));
    font-weight: var(--weight-strong);
    font-variant-numeric: tabular-nums;
  }
  .tile span {
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--ui-scale));
    line-height: 1.35;
  }
  .tile .sub {
    color: var(--faint);
  }
  .tile .sub.bad {
    color: var(--danger);
  }
  footer {
    display: flex;
    align-items: center;
    justify-content: space-between;
    gap: 8px;
    padding: 8px;
    background: var(--title-bar);
  }
  button {
    padding: 7px 10px;
    border: 0;
    border-radius: 7px;
    font: inherit;
    font-size: calc(var(--type-sm) * var(--ui-scale));
    color: var(--text);
    background: none;
    cursor: pointer;
  }
  button:hover,
  button:focus-visible {
    background: var(--hover);
  }
  .refresh {
    color: var(--muted);
  }
  .close {
    font-size: calc(var(--type-2xl) * var(--ui-scale));
    line-height: 1;
  }
  .status button,
  .stale button {
    padding: 2px 4px;
    text-decoration: underline;
  }
</style>

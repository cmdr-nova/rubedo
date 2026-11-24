<script lang="ts">
  import type { Session } from './api';
  import { boards } from './boards.svelte';
  import { ago, place, rank, sessionPlace } from './format';
  import { busy } from './live.svelte';
  import { layout } from './layout.svelte';
  import LiveFace from './LiveFace.svelte';
  import FilterChips from './FilterChips.svelte';
  import FilterMenu from './FilterMenu.svelte';
  import { FilterInput } from './filter-input.svelte';
  import FilterSuggest from './FilterSuggest.svelte';
  import { SessionSearch } from './session-search.svelte';
  import { notifications } from './notifications.svelte';
  import { sessions } from './sessions.svelte';
  import { doing, triage } from './triage';

  // The phone's way to pick a session, and its way to check on them. First
  // what waits on you, with a question's own words and a yes or no to send
  // back from here; then what is at work, each with what it is doing now;
  // then the few you come back to as tiles (pinned, then the ones opened
  // most, then today's), and everything else as a list under them. The
  // search is at the bottom, where the thumb is. While searching it is all
  // list.
  let { onnew, onselect }: { onnew?: () => void; onselect?: () => void } =
    $props();
  let query = $state('');
  let input = $state<HTMLInputElement>();

  function select(session: Session) {
    boards.openSession(session);
    onselect?.();
  }

  // The daemon answers a search a page at a time; the end of the list asks
  // for the next one.
  function reaching(node: HTMLElement) {
    const watcher = new IntersectionObserver((entries) => {
      if (entries.some((entry) => entry.isIntersecting)) void result.load();
    });
    watcher.observe(node);
    return { destroy: () => watcher.disconnect() };
  }

  /** Opens the chat and sends `text` there, where it is seen to go. */
  function answer(session: Session, text: string) {
    if (layout.phone) layout.answer(session.id, text);
    else boards.openSession(session);
    onselect?.();
  }

  const TILES = 6;
  const OFTEN = 3;
  const filter = new FilterInput({
    query: () => query,
    setQuery: (value) => (query = value),
    input: () => input,
    defaults: () => sessions.defaults,
  });
  const result = new SessionSearch(
    () => filter.activeTyped,
    () => filter.parsed.text,
  );
  const shown = $derived(
    result.items.filter(
      (session) => filter.effective.archived || !session.preferences.archived,
    ),
  );

  const sorted = $derived(triage(shown, notifications.unread));
  const triaged = $derived(sorted.needs.length + sorted.working.length > 0);
  const found = $derived(
    query || filter.hasTyped
      ? rank(shown, filter.parsed.text, (session) => [
          session.name,
          place(session.workspace),
          session.id,
        ])
      : [],
  );
  const tiles = $derived.by(() => {
    const midnight = new Date().setHours(0, 0, 0, 0);
    const shown = sorted.rest;
    const pinned = shown.filter((session) => session.preferences.pinned);
    const often = shown
      .filter((session) => (session.preferences.opens ?? 0) >= OFTEN)
      .sort((a, b) => (b.preferences.opens ?? 0) - (a.preferences.opens ?? 0));
    const today = shown.filter(
      (session) => (Date.parse(session.activity_at ?? '') || 0) >= midnight,
    );
    return [...new Set([...pinned, ...often, ...today])].slice(0, TILES);
  });
  const rest = $derived(
    sorted.rest.filter((session) => !tiles.includes(session)),
  );
</script>

<div class="sessions">
  <div class="scroll">
    {#if query || filter.hasTyped}
      {#each found as session (session.id)}{@render row(session)}{/each}
      {#if result.more}
        {#key result.items.length}<div use:reaching class="more"></div>{/key}
      {/if}
      {#if !found.length && !result.loading}<p class="none">
          nothing matches <span aria-hidden="true">(・_・ )</span>
        </p>{/if}
    {:else}
      {#if sessions.loaded && shown.length && !triaged}
        <p class="calm" role="status">
          <span class="spark" aria-hidden="true">✦</span> all quiet: nothing needs
          you, nothing running
        </p>
      {/if}
      {#if sorted.needs.length}
        <section class="group" aria-labelledby="needs-you">
          <h2 id="needs-you">
            needs you <span class="count">{sorted.needs.length}</span>
          </h2>
          {#each sorted.needs as { session, need } (session.id)}
            <article
              class="ask"
              class:blocked={need.kind === 'blocked'}
              class:current={session.id === layout.session}
            >
              <button class="open" onclick={() => select(session)}>
                <span class="head">
                  <span class="name">{session.name || 'untitled session'}</span>
                  <span class="when">{ago(session.activity_at)}</span>
                </span>
                {#if need.kind === 'blocked'}
                  <span class="flag">blocked</span>
                {:else if need.kind === 'reply'}
                  <span class="flag">new reply</span>
                {/if}
                {#if need.text}<span class="said">{need.text}</span>{/if}
              </button>
              {#if need.kind === 'question'}
                <div class="answers">
                  <button
                    class="yes"
                    aria-label="answer yes to {session.name ||
                      'untitled session'}"
                    onclick={() => answer(session, 'yes')}>yes</button
                  >
                  <button
                    aria-label="answer no to {session.name ||
                      'untitled session'}"
                    onclick={() => answer(session, 'no')}>no</button
                  >
                  <button class="other" onclick={() => select(session)}
                    >reply…</button
                  >
                </div>
              {/if}
            </article>
          {/each}
        </section>
      {/if}
      {#if sorted.working.length}
        <section class="group" aria-labelledby="working">
          <h2 id="working">
            working <span class="count">{sorted.working.length}</span>
          </h2>
          {#each sorted.working as session (session.id)}
            {@const now = doing(session)}
            <button
              class="row busy"
              class:current={session.id === layout.session}
              onclick={() => select(session)}
            >
              <span class="stack">
                <span class="name">{session.name || 'untitled session'}</span>
                {#if now}<span class="doing">{now}</span>{/if}
              </span>
              <LiveFace {session} />
            </button>
          {/each}
        </section>
      {/if}
      {#if triaged && (tiles.length || rest.length)}
        <h2 class="all">everything else</h2>
      {/if}
      {#if tiles.length}
        <div class="tiles">
          {#each tiles as session (session.id)}
            <button
              class="tile"
              class:current={session.id === layout.session}
              onclick={() => select(session)}
            >
              <span class="name">{session.name || 'untitled session'}</span>
              <span class="foot">
                <span class="where">{sessionPlace(session)}</span>
                {#if busy(session)}<LiveFace {session} />{:else}<span
                    class="when">{ago(session.activity_at)}</span
                  >{/if}
              </span>
            </button>
          {/each}
        </div>
      {/if}
      {#if tiles.length && rest.length}<hr class="dots" />{/if}
      {#each rest as session (session.id)}{@render row(session)}{/each}
      {#if sessions.loaded && !shown.length}<p class="none">
          no sessions yet <span aria-hidden="true">(・ω・)ﾉ</span>
        </p>{/if}
    {/if}
  </div>

  {#if filter.suggestions || filter.chips.length}
    <div class="filter-bar">
      {#if filter.suggestions}
        <FilterSuggest
          items={filter.suggestions.items}
          active={filter.activeIndex}
          up
          onhover={(index) => filter.setActive(index)}
          onpick={(token) => void filter.pick(token)}
        />
      {/if}
      <FilterChips
        chips={filter.chips}
        ontoggle={(chip) => void filter.flip(chip)}
      />
    </div>
  {/if}

  <div class="bottom">
    <div class="search">
      <svg viewBox="0 0 16 16" width="15" height="15" aria-hidden="true"
        ><circle
          cx="7"
          cy="7"
          r="4.5"
          fill="none"
          stroke="currentColor"
          stroke-width="1.4"
        /><path
          d="M10.5 10.5L14 14"
          stroke="currentColor"
          stroke-width="1.4"
          stroke-linecap="round"
        /></svg
      >
      <input
        bind:this={input}
        bind:value={query}
        placeholder="search sessions"
        aria-label="search sessions"
        spellcheck="false"
        autocomplete="off"
        enterkeyhint="go"
        oninput={filter.syncCursor}
        onclick={filter.syncCursor}
        onkeyup={filter.syncCursor}
        onkeydown={(event) => {
          if (
            filter.handleKey(event, { arrows: true, enter: true, escape: true })
          )
            return;
          if (event.key === 'Enter' && found[0]) select(found[0]);
        }}
      />
      <FilterMenu {filter} up />
    </div>
    {#if onnew}
      <button class="new" aria-label="new session" onclick={onnew}>
        <svg viewBox="0 0 16 16" width="16" height="16" aria-hidden="true"
          ><path
            d="M8 3.5v9M3.5 8h9"
            stroke="currentColor"
            stroke-width="1.6"
            stroke-linecap="round"
          /></svg
        >
      </button>
    {/if}
  </div>
</div>

{#snippet row(session: Session)}
  <button
    class="row"
    class:current={session.id === layout.session}
    onclick={() => select(session)}
  >
    <span class="name">{session.name || 'untitled session'}</span>
    {#if session.moved}<span class="when" title={sessionPlace(session)}
        >↗ {session.moved.host}</span
      >{:else if session.move_pending}<span
        class="when"
        title={sessionPlace(session)}
        >moving to {session.move_pending.host} · checklist pending</span
      >{:else if busy(session)}<LiveFace {session} />{:else}<span class="when"
        >{ago(session.activity_at)}</span
      >{/if}
  </button>
{/snippet}

<style>
  .sessions {
    display: flex;
    flex: 1;
    min-height: 0;
    flex-direction: column;
  }
  .scroll {
    flex: 1;
    min-height: 0;
    padding: 4px 12px 12px;
    overflow-y: auto;
    overscroll-behavior: contain;
  }
  .tiles {
    display: grid;
    grid-template-columns: 1fr 1fr;
    gap: 8px;
    margin-bottom: 14px;
  }
  .tile {
    display: flex;
    flex-direction: column;
    justify-content: space-between;
    gap: 10px;
    min-width: 0;
    min-height: 76px;
    padding: 12px;
    color: var(--text);
    font: inherit;
    text-align: left;
    background: var(--well);
    border: 0;
    border-radius: 14px;
    cursor: pointer;
  }
  /* Pressing lays a step over the tile or row's own tone, so it never reads as a stripe. */
  .tile:active,
  .row:active {
    background-image: linear-gradient(var(--selected), var(--selected));
  }
  .tile .name {
    display: -webkit-box;
    overflow: hidden;
    font-size: calc(var(--type-lg) * var(--ui-scale));
    line-height: 1.3;
    -webkit-line-clamp: 2;
    line-clamp: 2;
    -webkit-box-orient: vertical;
  }
  .foot {
    display: flex;
    align-items: baseline;
    justify-content: space-between;
    gap: 8px;
    color: var(--faint);
    font-size: calc(var(--type-sm) * var(--ui-scale));
  }
  .where {
    min-width: 0;
    overflow: hidden;
    white-space: nowrap;
    text-overflow: ellipsis;
  }
  .when {
    flex: none;
    color: var(--faint);
    font-size: calc(var(--type-sm) * var(--ui-scale));
  }
  .row {
    display: flex;
    align-items: baseline;
    gap: 12px;
    width: 100%;
    padding: 11px 10px;
    color: var(--text);
    font: inherit;
    font-size: calc(var(--type-xl) * var(--ui-scale));
    text-align: left;
    background: none;
    border: 0;
    border-radius: 14px;
    cursor: pointer;
  }
  /* Every other row on a softer step of the tiles' tone, so stripes don't read
     as tiles; three dots under the tiles. */
  .row:nth-of-type(odd) {
    background-color: color-mix(in oklab, var(--well) 45%, transparent);
  }
  /* The chat you are in: a calm tint of the accent over the tile's or row's own tone, as the rail marks its current row. */
  .tile.current,
  .row.current {
    background-color: color-mix(in oklab, var(--well), var(--accent) 11%);
  }
  .dots {
    width: 36px;
    height: 6px;
    margin: 0 auto 14px;
    background: radial-gradient(
        circle,
        color-mix(in oklab, var(--text) 22%, transparent) 2.5px,
        transparent 3px
      )
      0 0 / 12px 6px repeat-x;
    border: 0;
  }
  .row .name {
    flex: 1;
    min-width: 0;
    overflow: hidden;
    white-space: nowrap;
    text-overflow: ellipsis;
  }
  .none {
    margin: 24px 0;
    color: var(--muted);
    font-size: calc(var(--type-lg) * var(--ui-scale));
    text-align: center;
  }
  .filter-bar {
    position: relative;
    display: flex;
    flex-direction: column;
    gap: 6px;
    padding: 6px 12px 2px;
  }
  /* The search sits on its own step of tone, so it never reads as one more row. */
  .bottom {
    display: flex;
    gap: 8px;
    padding: 10px 12px
      calc(10px + env(safe-area-inset-bottom) * (1 - var(--keyboard, 0)));
    background: var(--bg);
    border-radius: 18px 18px 0 0;
  }
  .search {
    display: flex;
    flex: 1;
    /* The field's own width would push the new-session button off a cover
       screen as narrow as a Galaxy Z Fold's. */
    min-width: 0;
    align-items: center;
    gap: 8px;
    height: 46px;
    padding: 0 16px;
    color: var(--muted);
    background: var(--field);
    border-radius: 23px;
  }
  .search input {
    flex: 1;
    min-width: 0;
    color: var(--text);
    font: inherit;
    /* Below 16px, iOS zooms the page when the field takes focus. */
    font-size: max(16px, calc(var(--type-xl) * var(--ui-scale)));
    background: none;
    border: 0;
    outline: 0;
  }
  .new {
    display: grid;
    flex: none;
    place-items: center;
    width: 46px;
    height: 46px;
    padding: 0;
    color: var(--accent);
    background: var(--field);
    border: 0;
    border-radius: 23px;
    cursor: pointer;
  }
  /* What waits on you and what is at work, each under a quiet label. */
  .group {
    margin-bottom: 18px;
  }
  h2 {
    display: flex;
    align-items: baseline;
    gap: 6px;
    margin: 10px 6px 8px;
    color: var(--muted);
    font-size: calc(var(--type-md) * var(--ui-scale));
    font-weight: var(--weight-strong);
  }
  .count {
    color: var(--faint);
    font-weight: var(--weight-regular);
  }
  .calm {
    margin: 10px 6px 16px;
    color: var(--muted);
    font-size: calc(var(--type-md) * var(--ui-scale));
  }
  .calm .spark {
    color: var(--brand-from);
  }
  /* A chat that waits on you: its own words, and the answer within reach of
     the thumb. The card is a step warmer than a tile, so it reads first. */
  .ask {
    margin-bottom: 8px;
    overflow: hidden;
    background: color-mix(in oklab, var(--field), var(--accent) 6%);
    border-radius: 16px;
  }
  .ask.blocked {
    background: color-mix(in oklab, var(--field), var(--danger) 6%);
  }
  .ask.current {
    box-shadow: inset 0 0 0 1px
      color-mix(in oklab, var(--accent) 35%, transparent);
  }
  .ask .open {
    display: grid;
    gap: 6px;
    width: 100%;
    padding: 13px 14px 12px;
    color: var(--text);
    font: inherit;
    text-align: left;
    background: none;
    border: 0;
    cursor: pointer;
  }
  .ask .open:active {
    background: var(--selected);
  }
  .head {
    display: flex;
    align-items: baseline;
    gap: 10px;
  }
  .head .name {
    flex: 1;
    min-width: 0;
    overflow: hidden;
    font-size: calc(var(--type-xl) * var(--ui-scale));
    font-weight: var(--weight-medium);
    white-space: nowrap;
    text-overflow: ellipsis;
  }
  .flag {
    justify-self: start;
    color: var(--accent);
    font-size: calc(var(--type-sm) * var(--ui-scale));
    font-weight: var(--weight-strong);
  }
  .blocked .flag {
    color: var(--danger);
  }
  .said {
    display: -webkit-box;
    overflow: hidden;
    color: color-mix(in oklab, var(--text) 88%, var(--surface));
    font-size: calc(var(--type-lg) * var(--ui-scale));
    line-height: 1.45;
    white-space: pre-line;
    -webkit-line-clamp: 4;
    line-clamp: 4;
    -webkit-box-orient: vertical;
  }
  .answers {
    display: flex;
    gap: 8px;
    padding: 0 10px 10px;
  }
  .answers button {
    flex: 1;
    /* Thumb-sized, and no wider than a thumb wants on a phone turned sideways. */
    max-width: 180px;
    height: 44px;
    padding: 0 16px;
    color: var(--text);
    font: inherit;
    font-size: calc(var(--type-xl) * var(--ui-scale));
    font-weight: var(--weight-medium);
    background: var(--surface);
    border: 0;
    border-radius: 22px;
    cursor: pointer;
  }
  .answers .yes {
    color: var(--surface);
    background: var(--accent);
  }
  .answers .other {
    flex: none;
    color: var(--muted);
    background: none;
  }
  .answers button:active {
    filter: brightness(0.94);
  }
  /* A chat at work: its name, and under it what it is doing now. */
  .row.busy {
    align-items: center;
  }
  .stack {
    display: grid;
    flex: 1;
    min-width: 0;
    gap: 2px;
  }
  .stack .name {
    overflow: hidden;
    white-space: nowrap;
    text-overflow: ellipsis;
  }
  .doing {
    overflow: hidden;
    color: var(--faint);
    font-size: calc(var(--type-md) * var(--ui-scale));
    white-space: nowrap;
    text-overflow: ellipsis;
  }
  .all {
    margin-top: 4px;
  }
</style>

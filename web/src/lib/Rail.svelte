<script lang="ts">
  import type { Session } from './api';
  import { flash } from './board/board.svelte';
  import ExpandIcon from './tiles/ExpandIcon.svelte';
  import { boards } from './board/boards.svelte';
  import { ago, homePath, sessionPlace } from './ui/format';
  import { layout } from './ui/layout.svelte';
  import { busy } from './transcript/live.svelte';
  import Ask from './Ask.svelte';
  import { notifications } from './sessions/notifications.svelte';
  import { triage } from './sessions/triage';
  import LiveFace from './LiveFace.svelte';
  import { tick } from 'svelte';
  import FilterChips from './FilterChips.svelte';
  import FilterMenu from './FilterMenu.svelte';
  import { FilterInput } from './sessions/filter-input.svelte';
  import FilterSuggest from './FilterSuggest.svelte';
  import { SessionSearch } from './sessions/session-search.svelte';
  import { sessions } from './sessions/sessions.svelte';

  let {
    search = $bindable(),
    onnew,
    onopen,
  }: {
    search?: HTMLInputElement;
    onnew?: () => void;
    /**
     * A session was opened from here: a rail sliding over the canvas goes,
     * and beside a docked chat it shows the session there.
     */
    onopen?: (session: Session) => void;
  } = $props();
  let query = $state('');

  const filter = new FilterInput({
    query: () => query,
    setQuery: (value) => (query = value),
    input: () => search,
    defaults: () => sessions.defaults,
  });
  const result = new SessionSearch(
    () => filter.activeTyped,
    () => filter.parsed.text,
  );
  const found = $derived(result.items);

  function handleSearchKey(event: KeyboardEvent) {
    if (filter.handleKey(event, { arrows: true, enter: true, escape: true }))
      return;
    if (event.key === 'Escape') {
      if (query) query = '';
      else filter.clear();
      search?.blur();
    }
  }
  const visible = $derived(
    found.filter((session) => !session.preferences.archived),
  );
  const archived = $derived(
    found.filter((session) => session.preferences.archived),
  );
  let showArchived = $state(false);
  // Where a finger is the pointer, what waits on you comes first with its
  // yes and no, as on the phone, and leaves the dated sections below.
  const needs = $derived(
    layout.coarse && !query && !filter.hasTyped
      ? triage(visible, notifications.unread).needs
      : [],
  );
  const waiting = $derived(new Set(needs.map(({ session }) => session.id)));
  // Grouped as the terminal groups them: pinned, then by when they last moved.
  const DAY = 86_400_000;
  const sections = $derived.by(() => {
    const midnight = new Date().setHours(0, 0, 0, 0);
    const when = (session: Session) =>
      Date.parse(session.activity_at ?? '') || 0;
    const named: [string, (session: Session) => boolean][] = [
      ['pinned', (session) => session.preferences.pinned],
      ['today', (session) => when(session) >= midnight],
      ['this week', (session) => when(session) >= midnight - 6 * DAY],
      ['earlier', () => true],
    ];
    const left = visible
      .filter((session) => !waiting.has(session.id))
      .sort(
        (a, b) =>
          (a.preferences.pin_order ?? Infinity) -
          (b.preferences.pin_order ?? Infinity),
      );
    return named
      .map(([label, belongs]) => {
        const rows = left.filter(belongs);
        for (const row of rows) left.splice(left.indexOf(row), 1);
        return { label, rows };
      })
      .filter((section) => section.rows.length);
  });
  // The session whose chat is the board's selected window reads as current.
  const current = $derived.by(() => {
    const board = boards.board;
    const window = board?.selected ? board.windows[board.selected] : undefined;
    return window?.type === 'session' ? window.data.sessionId : null;
  });
  const onBoard = $derived(
    new Set(
      boards.board?.list.flatMap((node) =>
        node.type === 'note' || node.type === 'artifact'
          ? []
          : [node.data.sessionId],
      ),
    ),
  );

  // Pinned rows move among themselves: dragged, or with Alt and the arrow keys.
  let dragging = $state<string | null>(null);
  let over = $state<{ id: string; after: boolean } | null>(null);

  const reorderable = $derived(new Set(sessions.pins.map((pin) => pin.id)));

  function pointed(event: DragEvent, session: Session) {
    if (!dragging || dragging === session.id || !reorderable.has(session.id))
      return;
    event.preventDefault();
    const box = (event.currentTarget as HTMLElement).getBoundingClientRect();
    over = { id: session.id, after: event.clientY > box.top + box.height / 2 };
  }

  function dropped() {
    if (dragging && over) {
      const rest = sessions.pins
        .map((pin) => pin.id)
        .filter((id) => id !== dragging);
      const at = rest.indexOf(over.id);
      sessions.movePin(dragging, over.after ? (rest[at + 1] ?? null) : over.id);
    }
    dragging = over = null;
  }

  async function nudge(event: KeyboardEvent, session: Session) {
    if (
      !event.altKey ||
      !reorderable.has(session.id) ||
      (event.key !== 'ArrowUp' && event.key !== 'ArrowDown')
    )
      return;
    event.preventDefault();
    const ids = sessions.pins.map((pin) => pin.id);
    const at = ids.indexOf(session.id);
    const button = event.currentTarget as HTMLElement;
    if (event.key === 'ArrowUp' ? at > 0 : at < ids.length - 1) {
      await sessions.movePin(
        session.id,
        event.key === 'ArrowUp' ? ids[at - 1] : (ids[at + 2] ?? null),
      );
      await tick();
      button.focus();
    }
  }

  // The end of the list asks the daemon for more when it scrolls into view.
  function reaching(node: HTMLElement) {
    const watcher = new IntersectionObserver((entries) => {
      if (entries.some((entry) => entry.isIntersecting)) void result.load();
    });
    watcher.observe(node);
    return { destroy: () => watcher.disconnect() };
  }

  function submit(event: SubmitEvent) {
    event.preventDefault();
    const first =
      visible[0] ??
      (query || filter.hasTyped || filter.effective.archived
        ? archived[0]
        : undefined);
    if (first) open(first);
  }

  // An open session's window is shown and selected, and pulses once, so it
  // can be found wherever it sits.
  function open(session: Session) {
    const id = `session:${session.id}`;
    const known = !!boards.board?.windows[id];
    boards.openSession(session);
    if (known && !layout.phone) flash(id);
    onopen?.(session);
  }

  function answer(session: Session, text: string) {
    focus(session);
    layout.queue(session.id, session.activity?.latest_answer?.message_id, text);
  }

  // Full screen is the session as a plain chat over the canvas; the window
  // opens on the board too, so it is there when the chat closes.
  function focus(session: Session) {
    boards.openSession(session);
    layout.focusSession(session.id);
    onopen?.(session);
  }
</script>

<aside>
  <div class="search-wrap">
    <div class="top">
      <form class="search" onsubmit={submit}>
        <svg viewBox="0 0 16 16" width="13" height="13" aria-hidden="true">
          <circle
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
          />
        </svg>
        <input
          bind:this={search}
          bind:value={query}
          placeholder="filter sessions"
          aria-label="filter sessions"
          spellcheck="false"
          oninput={filter.syncCursor}
          onclick={filter.syncCursor}
          onkeyup={filter.syncCursor}
          onkeydown={handleSearchKey}
        />
        <kbd>/</kbd>
        <FilterMenu {filter} />
      </form>
      {#if onnew}
        <button
          class="new"
          aria-label="new session"
          title="new session (S)"
          onclick={onnew}
        >
          <svg viewBox="0 0 16 16" width="14" height="14" aria-hidden="true">
            <path
              d="M8 3.5v9M3.5 8h9"
              stroke="currentColor"
              stroke-width="1.5"
              stroke-linecap="round"
            />
          </svg>
          <kbd>S</kbd>
        </button>
      {/if}
    </div>
    {#if filter.suggestions}
      <FilterSuggest
        items={filter.suggestions.items}
        active={filter.activeIndex}
        onhover={(index) => filter.setActive(index)}
        onpick={(token) => void filter.pick(token)}
      />
    {/if}
  </div>
  {#if filter.chips.length}
    <div class="chips-wrap">
      <FilterChips
        chips={filter.chips}
        ontoggle={(chip) => void filter.flip(chip)}
      />
    </div>
  {/if}

  <nav>
    {#if needs.length}
      <h3>needs you<span class="count">{needs.length}</span></h3>
      <div class="needs">
        {#each needs as { session, need } (session.id)}
          <Ask
            {session}
            {need}
            dense
            current={current === session.id}
            onopen={() => open(session)}
            onanswer={(text) => answer(session, text)}
          />
        {/each}
      </div>
    {/if}
    {#each sections as section (section.label)}
      <h3>{section.label}<span class="count">{section.rows.length}</span></h3>
      <div class="rows">
        {#each section.rows as session (session.id)}{@render row(
            session,
          )}{/each}
      </div>
    {/each}
    {#if archived.length}
      <button
        class="fold"
        aria-expanded={showArchived || !!query || !!filter.effective.archived}
        onclick={() => (showArchived = !showArchived)}
      >
        <span
          class="chev"
          class:down={showArchived || !!query || !!filter.effective.archived}
        >
          ›
        </span>archived<span class="count">{archived.length}</span>
      </button>
      {#if showArchived || query || filter.effective.archived}
        <div class="rows">
          {#each archived as session (session.id)}{@render row(session)}{/each}
        </div>
      {/if}
    {/if}
    {#if sessions.problem}<p class="none" role="alert">
        {sessions.problem}
      </p>{/if}
    {#if sessions.loaded && !result.loading && visible.length === 0 && (!(query || filter.effective.archived) || archived.length === 0)}
      <p class="none">
        {query || filter.hasTyped ? 'nothing matches' : 'no sessions yet'}
        <span aria-hidden="true">
          {query || filter.hasTyped ? '(・_・ )' : '(・ω・)ﾉ'}
        </span>
      </p>
    {:else if !sessions.loaded && sessions.link === 'connecting'}
      {#each { length: 6 } as _}<div class="ghost"></div>{/each}
    {/if}
    {#if result.more}
      {#key result.items.length}<div class="more" use:reaching></div>{/key}
    {/if}
  </nav>
</aside>

{#snippet row(session: Session)}
  <div
    class="row"
    class:open={onBoard.has(session.id)}
    class:current={current === session.id}
    class:archived={session.preferences.archived}
    class:dragging={dragging === session.id}
    class:before={over?.id === session.id && !over.after}
    class:after={over?.id === session.id && over.after}
    draggable={reorderable.has(session.id)}
    role="presentation"
    ondragstart={() => {
      if (reorderable.has(session.id)) dragging = session.id;
    }}
    ondragover={(event) => pointed(event, session)}
    ondrop={dropped}
    ondragend={() => (dragging = over = null)}
  >
    <button
      class="main"
      onclick={() => open(session)}
      onkeydown={(event) => nudge(event, session)}
      title="{session.name}\n{session.moved
        ? `moved to ${session.moved.workspace}`
        : session.move_pending
          ? `${homePath(session.workspace)}\nmoving to ${session.move_pending.host} · checklist pending`
          : homePath(session.workspace)}{reorderable.has(session.id)
        ? '\nmove: drag, or Alt + ↑ ↓'
        : ''}"
    >
      <span class="name">
        {#if session.preferences.pinned}<span class="star" aria-label="pinned">
            ★
          </span>{/if}{session.name || 'untitled session'}
      </span>
      {#if busy(session)}
        <span class="when"><LiveFace {session} /></span>
      {:else}
        <span class="when">{ago(session.activity_at)}</span>
      {/if}
      <span class="where">{sessionPlace(session)}</span>
    </button>
    <span class="actions">
      <button
        aria-label="open full screen"
        title="open full screen"
        onclick={() => focus(session)}
      >
        <ExpandIcon expanded={false} />
      </button>
      {#if !session.preferences.archived}
        <button
          aria-label={session.preferences.pinned ? 'unpin' : 'pin'}
          title={session.preferences.pinned ? 'unpin' : 'pin'}
          onclick={() =>
            sessions.mark(session.id, { pinned: !session.preferences.pinned })}
        >
          {session.preferences.pinned ? '★' : '☆'}
        </button>
      {/if}
      <button
        aria-label={session.preferences.archived ? 'unarchive' : 'archive'}
        title={session.preferences.archived ? 'unarchive' : 'archive'}
        onclick={() =>
          sessions.mark(session.id, {
            archived: !session.preferences.archived,
          })}
      >
        <svg viewBox="0 0 16 16" width="13" height="13" aria-hidden="true">
          <path
            d="M2.5 4.5h11v2h-11zM3.5 6.5v6h9v-6M6.5 9h3"
            fill="none"
            stroke="currentColor"
            stroke-width="1.3"
            stroke-linejoin="round"
            stroke-linecap="round"
          />
        </svg>
      </button>
    </span>
  </div>
{/snippet}

<style>
  aside {
    position: relative;
    display: flex;
    flex-direction: column;
    min-height: 0;
    padding-top: 10px;
    background: var(--rail);
  }
  /* The filter, and beside it a new session. */
  .search-wrap {
    position: relative;
  }
  .top {
    display: flex;
    gap: 6px;
    margin: 0 10px 8px;
  }
  .search {
    display: flex;
    flex: 1;
    align-items: center;
    gap: 8px;
    min-width: 0;
    height: 30px;
    padding: 0 6px 0 9px;
    color: var(--muted);
    background: var(--field);
    border-radius: 8px;
    transition: box-shadow 120ms ease;
  }
  .search:focus-within {
    box-shadow: 0 0 0 2px var(--focus-ring);
  }
  .search input {
    flex: 1;
    min-width: 0;
    padding: 0;
    color: var(--text);
    font: inherit;
    font-size: calc(var(--type-md) * var(--ui-scale));
    background: none;
    border: 0;
    outline: 0;
  }
  .search:focus-within kbd {
    visibility: hidden;
  }
  .new {
    display: flex;
    flex: none;
    align-items: center;
    gap: 5px;
    height: 30px;
    padding: 0 5px 0 7px;
    background: var(--field);
    border: 0;
    border-radius: 8px;
    cursor: pointer;
    transition: background-color 120ms ease;
  }
  .new:hover {
    background: var(--selected);
  }
  .new svg {
    color: var(--accent);
  }
  .new kbd {
    background: color-mix(in oklab, var(--text) 12%, transparent);
  }
  .chips-wrap {
    margin: -2px 10px 8px;
  }
  .more {
    height: 1px;
  }
  nav {
    flex: 1;
    min-height: 0;
    padding: 0 6px 12px;
    overflow-y: auto;
    overscroll-behavior: contain;
    scrollbar-width: thin;
  }
  /* As the terminal's section rules: the label, its count, then a rule to the edge. */
  h3 {
    display: flex;
    align-items: center;
    gap: 8px;
    margin: 16px 10px 6px;
    color: var(--text);
    font-size: calc(var(--type-md) * var(--ui-scale));
    font-weight: var(--weight-strong);
  }
  h3::after {
    flex: 1;
    height: 1px;
    background: color-mix(in oklab, var(--text) 28%, transparent);
    content: '';
  }
  .needs {
    padding: 0 4px;
  }
  .count {
    color: var(--faint);
    font-weight: var(--weight-regular);
  }
  .star {
    margin-right: 5px;
    color: var(--agent);
    font-size: calc(var(--type-xs) * var(--ui-scale));
  }
  .row {
    position: relative;
    border-radius: 7px;
    transition: background-color 100ms ease;
  }
  .main {
    display: grid;
    grid-template-columns: 1fr auto;
    grid-template-areas: 'name when' 'where where';
    align-items: baseline;
    gap: 1px 10px;
    width: 100%;
    padding: 7px 10px;
    color: inherit;
    font: inherit;
    text-align: left;
    background: none;
    border: 0;
    border-radius: inherit;
    cursor: pointer;
  }
  .archived .main {
    opacity: 0.65;
  }
  .row.dragging {
    opacity: 0.45;
  }
  /* Where a dragged pin would land: a line in the accent on that side of the row. */
  .row.before {
    box-shadow: 0 -2px 0 var(--accent);
  }
  .row.after {
    box-shadow: 0 2px 0 var(--accent);
  }
  /* Pin and archive sit over the time while the row is pointed at or has focus within. */
  .actions {
    position: absolute;
    top: 4px;
    right: 6px;
    display: none;
    gap: 2px;
    padding: 1px;
    background: var(--rail);
    border-radius: 6px;
  }
  .row:hover .actions,
  .row:focus-within .actions {
    display: flex;
  }
  .actions button {
    display: grid;
    place-items: center;
    width: 24px;
    height: 22px;
    padding: 0;
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--ui-scale));
    background: none;
    border: 0;
    border-radius: 5px;
    cursor: pointer;
  }
  .actions button:hover {
    color: var(--text);
    background: var(--selected);
  }
  /* On a touch screen: rows, filter and buttons a finger hits, and with no
     keyboard or trackpad (keyboard.ts), no keys to press. */
  @media (pointer: coarse) {
    .search,
    .new {
      height: 40px;
    }
    .main {
      padding: 11px 12px;
    }
    .actions button {
      width: 36px;
      height: 32px;
    }
  }
  :global(html[data-touch]) .top kbd {
    display: none;
  }
  :global(html[data-touch]) .new {
    padding: 0 10px;
  }
  .fold {
    display: flex;
    align-items: center;
    gap: 6px;
    width: 100%;
    margin: 16px 0 4px;
    padding: 2px 10px;
    color: var(--muted);
    font: inherit;
    font-size: calc(var(--type-md) * var(--ui-scale));
    background: none;
    border: 0;
    cursor: pointer;
  }
  .chev {
    display: inline-block;
    transition: transform 100ms ease;
  }
  .chev.down {
    transform: rotate(90deg);
  }
  /* Every other row a step down from the rail, as the phone's list steps
     from its ground, starting again in each section. Hover lays a step over
     a row's own tone, so it never reads as a stripe. */
  .row:hover {
    background-image: linear-gradient(var(--selected), var(--selected));
  }
  /* Open on the board: one flat tint of the accent, full for the selected
     window's session and half for the rest, opaque so the stripes don't
     show through it and a run of open rows reads as one block, its meeting
     corners squared. Hover still lays its step over it. */
  .rows > .row.open {
    --tint: color-mix(in oklab, var(--rail), var(--open-tint) 50%);
    background-color: var(--tint);
  }
  .rows > .row.current {
    --tint: var(--open-tint);
  }
  .row.open:has(+ .row.open) {
    border-bottom-right-radius: 0;
    border-bottom-left-radius: 0;
  }
  /* The rows sit at fractional heights, so the edges the two meet on come out
     half covered; a pixel of the tint over the join closes it. */
  .row.open + .row.open {
    border-top-left-radius: 0;
    border-top-right-radius: 0;
    box-shadow: 0 -1px 0 var(--tint);
  }
  .name {
    grid-area: name;
    overflow: hidden;
    font-size: calc(var(--type-md) * var(--ui-scale));
    white-space: nowrap;
    text-overflow: ellipsis;
  }
  .when {
    grid-area: when;
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--ui-scale));
    font-variant-numeric: tabular-nums;
  }
  .where {
    grid-area: where;
    overflow: hidden;
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--ui-scale));
    white-space: nowrap;
    text-overflow: ellipsis;
  }
  .none {
    margin: 16px 8px;
    color: var(--muted);
    font-size: calc(var(--type-md) * var(--ui-scale));
  }
  .ghost {
    height: 38px;
    margin: 2px 8px 6px;
    background: var(--hover);
    border-radius: 7px;
  }
</style>

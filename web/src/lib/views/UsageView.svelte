<script lang="ts">
  import { untrack } from 'svelte';
  import LimitRows from '../LimitRows.svelte';
  import UsageIcon from '../UsageIcon.svelte';
  import {
    USAGE_COPY,
    USAGE_WINDOWS,
    callsText,
    countText,
    dayDate,
    dayLabel,
    failedText,
    fillPercent,
    groupLimits,
    isToday,
    lineName,
    lineWho,
    localOffset,
    offsetName,
    percentOf,
    scopeChoices,
    scopeFilter,
    scopeKey,
    scopeLabels,
    scopeText,
    scopesOf,
    sinceText,
    sizeOf,
    totalsOf,
    troubled,
    usageNote,
    weekdayName,
    windowText,
    type Line,
    type Scope,
    type Totals,
  } from '../usage/usage';
  import {
    pokeUsage,
    watchUsage,
    type Reading,
    type UsageDays,
  } from '../usage/usageWatch';
  import Icon from '../ui/foundation/Icon.svelte';
  import Button from '../ui/parts/Button.svelte';
  import Select from '../ui/parts/Select.svelte';

  // What the provider calls used (today, the last week by day, the last month
  // when asked) and what is left of each limit (robot-docs/web.md). The top-bar
  // menu and the phone's sheet show the same reading; this asks for its own period
  // and scope, and the limits stay account-wide whatever it asks. The totals, the
  // chart and the model list come from one read, and the limits are read on their
  // own, so a failed read of one still shows the other.

  let days = $state<UsageDays>(7);
  let chosen = $state<Scope | null>(null);
  // The day whose numbers are printed under the chart: the newest until one is picked.
  let picked = $state<string | null>(null);
  // null only before the watcher has said anything; it says "loading" at once.
  let reading = $state<Reading | null>(null);
  // What the last day a person picked says, spoken once: the counts behind it move
  // every half minute, and announcing those would talk over whatever else they do.
  let announced = $state('');

  $effect(() => {
    const filter = scopeFilter(chosen);
    return watchUsage((next) => (reading = next), { days, ...filter });
  });

  const usage = $derived(reading?.usage ?? null);
  const limits = $derived(reading?.limits ?? null);
  const summary = $derived(usage?.data ?? null);
  const now = $derived(reading?.now ?? Date.now());
  const offset = $derived(reading?.offset ?? localOffset());

  // The scopes are the unfiltered ones, so the selector keeps offering an account
  // that the chosen filter leaves out of the totals; with none to offer there is no
  // selector, and the line under the totals says which scope it shows.
  let scopeList = $state<ReturnType<typeof scopesOf>>({
    scopes: [],
    truncated: false,
  });
  let nameLines = $state<Line[]>([]);
  $effect(() => {
    if (summary) {
      const nextScopes = scopesOf(summary);
      scopeList = nextScopes;
      // Names carry over from an earlier read: a period, a filter or a day with no
      // rows still names what is selected, and a scope chosen earlier keeps the
      // label it had while it is still selected. Only the pairs that can still be
      // shown are kept, so this never grows past the scopes on offer.
      const wanted = new Set(nextScopes.scopes.map(scopeKey));
      if (chosen) wanted.add(scopeKey(chosen));
      const fresh = new Set(summary.lines.map((line) => scopeKey(line)));
      nameLines = [
        ...untrack(() => nameLines).filter(
          (line) => !fresh.has(scopeKey(line)) && wanted.has(scopeKey(line)),
        ),
        ...summary.lines,
      ];
    }
  });
  // The labels are what the window's own rows name, never a mapping from a usage
  // identity to an account handle: none is verified, so none is shown.
  const labels = $derived(scopeLabels(scopeList.scopes, nameLines));
  const choices = $derived(scopeChoices(scopeList.scopes, labels, chosen));
  const scopeLine = $derived.by(() => {
    const shown = chosen
      ? scopeText(chosen, scopeList.scopes, labels)
      : 'every provider and account';
    return scopeList.truncated
      ? `${shown} · the selector lists only the first 200 account scopes`
      : shown;
  });

  const daysData = $derived(summary?.days ?? []);
  const lines = $derived(summary?.lines ?? []);
  const totals = $derived(totalsOf(daysData));
  const busiest = $derived(
    daysData.reduce((most, entry) => Math.max(most, sizeOf(entry)), 0),
  );
  const cachedShare = $derived(
    percentOf(totals.cached_input_tokens, totals.input_tokens),
  );
  const shown = $derived(
    daysData.find((entry) => entry.start === picked) ?? daysData.at(-1),
  );
  const groups = $derived(groupLimits(limits?.data ?? []));
  const retrying = $derived(
    usage?.state === 'error' || usage?.state === 'stale',
  );
  const linesCut = $derived(summary?.lines_truncated === true);

  const exact = (count: number): string => count.toLocaleString();

  function choosePeriod(event: Event) {
    days = Number(
      (event.currentTarget as HTMLSelectElement).value,
    ) as UsageDays;
    picked = null;
  }

  function chooseScope(event: Event) {
    const key = (event.currentTarget as HTMLSelectElement).value;
    chosen =
      choices.options.find((option) => option.key === key)?.scope ?? null;
  }

  /** One day in words for a column's tooltip and for what a screen reader reads instead of its height. */
  function describe(entry: Totals & { start: string }): string {
    const cached = percentOf(entry.cached_input_tokens, entry.input_tokens);
    const parts = [
      dayDate(Date.parse(entry.start), offset),
      `${exact(entry.calls)} ${entry.calls === 1 ? 'call' : 'calls'}`,
      `${exact(entry.input_tokens)} input${cached === null ? '' : `, ${cached}% cached`}`,
      `${exact(entry.output_tokens)} output`,
      entry.reasoning_tokens
        ? `${exact(entry.reasoning_tokens)} reasoning`
        : '',
      entry.errors ? `${exact(entry.errors)} failed` : '',
    ];
    return parts.filter(Boolean).join(', ');
  }

  /** Choosing a day says what that day holds, once; the numbers of a day already shown are not announced again. */
  function pick(entry: Totals & { start: string }) {
    picked = entry.start;
    announced = describe(entry);
  }

  /** A model line in full, exact, for its row's tooltip. */
  function lineTitle(line: Line): string {
    const parts = [
      `${exact(line.calls)} ${line.calls === 1 ? 'call' : 'calls'}`,
      `${exact(line.input_tokens)} input tokens, ${exact(line.cached_input_tokens)} of them cached and ${exact(line.cache_creation_tokens)} written to cache`,
      `${exact(line.output_tokens)} output tokens${line.reasoning_tokens ? `, ${exact(line.reasoning_tokens)} of them reasoning` : ''}`,
    ];
    if (line.errors) parts.push(`${exact(line.errors)} failed`);
    return parts.join(' · ');
  }

  /**
   * What a column is labelled under: the weekday over a week, and over a month
   * every seventh day counted back from today, so a bar can be found without
   * hovering it. Today keeps the word in both, on the same row as the other
   * labels; over a month it is right-aligned to its column, so it grows over the
   * empty labels beside it rather than off the edge of the panel.
   */
  function tick(start: number, index: number, length: number): string {
    if (isToday(start, now, offset)) return 'today';
    if (length <= 7) return weekdayName(start, offset);
    const back = length - 1 - index;
    return back > 0 && back % 7 === 0
      ? String(new Date(start + offset * 60_000).getUTCDate())
      : '';
  }

  // A chart reads with the arrow keys, Home and End: one column is in the tab order.
  function move(event: KeyboardEvent) {
    const length = daysData.length;
    if (!length) return;
    const at = Math.max(
      0,
      daysData.findIndex((entry) => entry.start === shown?.start),
    );
    const next =
      event.key === 'Home'
        ? 0
        : event.key === 'End'
          ? length - 1
          : event.key === 'ArrowRight' || event.key === 'ArrowDown'
            ? Math.min(length - 1, at + 1)
            : event.key === 'ArrowLeft' || event.key === 'ArrowUp'
              ? Math.max(0, at - 1)
              : null;
    if (next === null) return;
    event.preventDefault();
    event.stopPropagation(); // Svelte Flow otherwise moves the containing window with these arrows.
    pick(daysData[next]);
    (event.currentTarget as HTMLElement)
      .closest('.chart')
      ?.querySelectorAll<HTMLButtonElement>('.col')
      [next]?.focus();
  }
</script>

<div class="usage nodrag nowheel">
  <header class="head">
    <Select
      class="period"
      value={days}
      onchange={choosePeriod}
      onkeydown={(event) => event.stopPropagation()}
      aria-label="period"
    >
      {#each USAGE_WINDOWS as option (option.days)}
        <option value={option.days}>{option.label}</option>
      {/each}
    </Select>
    {#if choices.options.length > 1}
      <!-- A native select holds no images, so the chosen provider's mark sits beside it and the
           options name their provider in words. -->
      <div class="scope-row">
        <UsageIcon provider={chosen?.provider ?? ''} />
        <Select
          class="scope"
          value={chosen ? scopeKey(chosen) : ''}
          onchange={chooseScope}
          onkeydown={(event) => event.stopPropagation()}
          aria-label="provider and account"
        >
          <option value="">{choices.all.text}</option>
          {#each choices.groups as group (group.provider)}
            <optgroup label={group.name}>
              {#each group.options as option (option.key)}
                <option value={option.key}>{option.text}</option>
              {/each}
            </optgroup>
          {/each}
        </Select>
      </div>
    {/if}
    <p class="freshness">
      {#if usage?.refreshedAt}
        <span>usage read {sinceText(now - usage.refreshedAt)}</span>
      {:else if summary && usage?.state === 'loading'}
        <!-- With nothing read yet the totals section says it under its heading, so it is said only once. -->
        <span>{USAGE_COPY.readingUsage}</span>
      {/if}
      {#if usage?.state === 'stale'}
        <span class="warn">not the newest read</span>
      {/if}
      {#if retrying && summary}
        <Button variant="ghost" size="sm" icon="refresh-cw" onclick={pokeUsage}>
          {USAGE_COPY.retry}
        </Button>
      {/if}
    </p>
  </header>

  {#if !summary}
    <!-- The heading and its context stay while there is nothing to total, so the page keeps its
         shape and the limits section below is not the only one with a title. -->
    <section aria-label="{windowText(days)} totals">
      <h3>{windowText(days)} in albedo</h3>
      <p class="context">{usageNote(offsetName(offset))} · {scopeLine}</p>
      {#if usage?.state === 'error'}
        <p class="quiet bad" role="status">
          <span aria-hidden="true">(｡•︿•｡)</span>
          {USAGE_COPY.usageFailed}
          <Button
            variant="ghost"
            size="sm"
            icon="refresh-cw"
            onclick={pokeUsage}
          >
            {USAGE_COPY.retry}
          </Button>
        </p>
      {:else}
        <p class="quiet">{USAGE_COPY.readingUsage}</p>
      {/if}
    </section>
  {:else}
    <section aria-label="{windowText(days)} totals">
      <h3>{windowText(days)} in albedo</h3>
      <p class="context">{usageNote(offsetName(offset))} · {scopeLine}</p>
      <div class="tiles">
        <div class="tile" title="{exact(totals.calls)} provider calls">
          <b>{callsText(totals.calls)}</b>
          <span>provider calls</span>
          {#if totals.errors}<span
              class="sub"
              class:bad={troubled(totals.errors, totals.calls)}
            >
              {failedText(totals.errors)} failed
            </span>{/if}
        </div>
        <div
          class="tile"
          title="{exact(totals.input_tokens)} input tokens, {exact(
            totals.cached_input_tokens,
          )} cached, {exact(totals.cache_creation_tokens)} written to cache"
        >
          <b>{countText(totals.input_tokens)}</b>
          <span>input tokens</span>
          <span class="sub">
            {#if cachedShare !== null}{cachedShare}% cached{:else if totals.cached_input_tokens}{countText(
                totals.cached_input_tokens,
              )} cached{:else if totals.input_tokens}nothing from cache{/if}
          </span>
        </div>
        <div
          class="tile"
          title="{exact(totals.output_tokens)} output tokens, {exact(
            totals.reasoning_tokens,
          )} reasoning"
        >
          <b>{countText(totals.output_tokens)}</b>
          <span>output tokens</span>
          {#if totals.reasoning_tokens}<span class="sub">
              {countText(totals.reasoning_tokens)} reasoning
            </span>{/if}
        </div>
      </div>
    </section>

    {#if days > 1}
      <section aria-label="by day">
        <h3>by day</h3>
        {#if busiest > 0 && daysData.length > 1}
          <div class="chart-wrap">
            <ol
              class="chart"
              class:month={daysData.length > 7}
              aria-label="{windowText(days)}, input plus output"
            >
              {#each daysData as entry, index (entry.start)}
                {@const start = Date.parse(entry.start)}
                {@const mine = shown?.start === entry.start}
                <li
                  class:today={isToday(start, now, offset)}
                  class:picked={mine}
                >
                  <button
                    class="col"
                    aria-current={mine ? 'true' : undefined}
                    aria-label={describe(entry)}
                    title={describe(entry)}
                    tabindex={mine ? 0 : -1}
                    onkeydown={move}
                    onclick={() => pick(entry)}
                  >
                    <span class="bar">
                      <span
                        class="fill"
                        style:height="{fillPercent(sizeOf(entry), busiest)}%"
                      ></span>
                    </span>
                    <span class="tick" aria-hidden="true">
                      {tick(start, index, daysData.length)}
                    </span>
                  </button>
                </li>
              {/each}
            </ol>
          </div>
          {#if shown}
            {@const start = Date.parse(shown.start)}
            {@const cached = percentOf(
              shown.cached_input_tokens,
              shown.input_tokens,
            )}
            <!-- The picked day under its own label, in the tiles' order and units: three groups packed
                 from the left in one fixed gap, so they read as one line however wide the panel is.
                 Each bar's tooltip and aria-label carry the exact figures. -->
            <div class="dayline">
              <p class="day">{dayLabel(start, now, offset)}</p>
              <div class="day-figures">
                <div class="day-figure">
                  <p class="value"><b>{callsText(shown.calls)}</b> calls</p>
                  {#if shown.errors}
                    <p
                      class="sub"
                      class:bad={troubled(shown.errors, shown.calls)}
                    >
                      {failedText(shown.errors)} failed
                    </p>
                  {/if}
                </div>
                <div class="day-figure">
                  <p class="value">
                    <b>{countText(shown.input_tokens)}</b> input
                  </p>
                  {#if cached !== null}<p class="sub">{cached}% cached</p>{/if}
                </div>
                <div class="day-figure">
                  <p class="value">
                    <b>{countText(shown.output_tokens)}</b> output
                  </p>
                  {#if shown.reasoning_tokens}<p class="sub">
                      {countText(shown.reasoning_tokens)} reasoning
                    </p>{/if}
                </div>
              </div>
            </div>
            <p class="sr" aria-live="polite">{announced}</p>
          {/if}
        {:else if totals.calls > 0}
          <p class="quiet">
            no tokens recorded {days === 1
              ? 'today'
              : `in the last ${days} days`}, only calls
          </p>
        {:else}
          <p class="quiet">
            no recorded calls {days === 1
              ? 'today'
              : `in the last ${days} days`}
          </p>
        {/if}
      </section>
    {/if}

    <section aria-label="by model">
      <h3>by model · {windowText(days)}</h3>
      {#if lines.length}
        <ul class="models">
          {#each lines as line (`${line.profile}\n${line.provider}\n${line.account ?? ''}\n${line.model}`)}
            {@const cached = percentOf(
              line.cached_input_tokens,
              line.input_tokens,
            )}
            <li title={lineTitle(line)}>
              <span class="who">
                <span class="model">
                  <UsageIcon model={lineName(line)} /><span>
                    {lineName(line)}
                  </span>
                </span>
                <span class="by">{lineWho(line, lines)}</span>
              </span>
              <span class="figures">
                <span class="fig">
                  <span class="k">calls</span><span class="v">
                    {exact(line.calls)}
                  </span>
                </span>
                <span class="fig">
                  <span class="k">input</span><span class="v">
                    {exact(line.input_tokens)}
                  </span>
                </span>
                <span class="fig">
                  <span class="k">output</span><span class="v">
                    {exact(line.output_tokens)}
                  </span>
                </span>
                {#if cached !== null}
                  <span class="fig">
                    <span class="k">cached</span><span class="v">
                      {cached}%
                    </span>
                  </span>
                {:else if line.cached_input_tokens}
                  <span class="fig">
                    <span class="k">cached</span><span class="v">
                      {exact(line.cached_input_tokens)}
                    </span>
                  </span>
                {/if}
                {#if line.reasoning_tokens}<span class="fig">
                    <span class="k">reasoning</span><span class="v">
                      {exact(line.reasoning_tokens)}
                    </span>
                  </span>{/if}
                {#if line.errors}<span
                    class="fig"
                    class:bad={troubled(line.errors, line.calls)}
                  >
                    <span class="k">failed</span><span class="v">
                      {exact(line.errors)}
                    </span>
                  </span>{/if}
              </span>
            </li>
          {/each}
        </ul>
        {#if linesCut}
          <p class="note">
            the busiest hundred model lines of {windowText(days)}; smaller ones
            are left out
          </p>
        {/if}
      {:else}
        <p class="quiet">
          nothing recorded {days === 1 ? 'today' : `in the last ${days} days`} yet
        </p>
      {/if}
    </section>
  {/if}

  <section aria-label="limits">
    <h3>limits</h3>
    <p class="context">
      {USAGE_COPY.limitsNote} · not filtered by period or scope
    </p>
    {#if !limits || (limits.state === 'loading' && !limits.data)}
      <p class="quiet">{USAGE_COPY.readingLimits}</p>
    {:else if !limits.data}
      <p class="quiet bad" role="status">
        <span aria-hidden="true">(｡•︿•｡)</span>
        {USAGE_COPY.limitsFailed}
        <Button variant="ghost" size="sm" icon="refresh-cw" onclick={pokeUsage}>
          {USAGE_COPY.retry}
        </Button>
      </p>
    {:else}
      {#if limits.state === 'stale'}
        <p class="stale" role="status">
          as of {limits.refreshedAt === null
            ? 'an unknown time'
            : sinceText(now - limits.refreshedAt)} · {USAGE_COPY.limitsStale}
          <Button
            variant="ghost"
            size="sm"
            icon="refresh-cw"
            onclick={pokeUsage}
          >
            {USAGE_COPY.retry}
          </Button>
        </p>
      {/if}
      {#if groups.length}
        <LimitRows {groups} {now} stale={limits.state === 'stale'} />
      {:else}
        <p class="quiet">{USAGE_COPY.noLimits}</p>
      {/if}
    {/if}
  </section>

  <details class="about">
    <summary>
      <Icon name="chevron-right" class="chev" />about these counts
    </summary>
    <p>
      totals are hourly counts, and the whole window is cut with the offset this
      page has now ({offsetName(offset)}). days across a clock change may
      therefore differ from their historical local boundaries, and in a zone
      that is not a whole number of hours from UTC the hour that straddles
      midnight counts in the earlier day.
    </p>
    <p>
      a call is one provider request, so a compaction summary and a warm-up ping
      count as calls. input tokens include what was served from cache, which is
      shown beside them and never added to them, and what was written to it.
      output tokens include reasoning where a provider reports it separately.
      today's counts are so far.
    </p>
    <p>
      nothing here is priced: what a call costs depends on the plan it was made
      under. limits are what the providers report for the account itself, so
      they may count use outside albedo.
    </p>
  </details>
</div>

<style>
  .usage {
    display: grid;
    flex: 1;
    align-content: start;
    justify-content: center;
    /* Past this a wide window only spreads the tiles and the chart apart. */
    grid-template-columns: minmax(0, 720px);
    gap: var(--space-7);
    min-height: 0;
    padding: var(--space-6) var(--space-6) var(--space-7);
    overflow-y: auto;
    overscroll-behavior: contain;
    scrollbar-width: thin;
    container-type: inline-size;
  }
  /* Nothing in here may be wider than the column: a long account name wraps rather than widening the window. */
  .usage > * {
    min-width: 0;
  }
  .head {
    display: flex;
    flex-wrap: wrap;
    gap: var(--space-4);
    align-items: center;
    min-width: 0;
  }
  /* A select is as wide as its longest option unless it is told otherwise: one long
     account email would push the sheet sideways. */
  .head :global(.select) {
    width: auto;
    max-width: 100%;
    text-overflow: ellipsis;
  }
  .head :global(.period) {
    flex: 0 1 auto;
  }
  /* The mark sits inside the select's own field: a native <option> cannot hold an image, and a mark
     outside the field read as belonging to the period beside it. */
  .scope-row {
    position: relative;
    display: flex;
    flex: 1 1 12rem;
    align-items: center;
    min-width: 0;
  }
  .scope-row :global(.mark) {
    position: absolute;
    left: 9px;
    top: 50%;
    translate: 0 -50%;
    pointer-events: none;
  }
  .scope-row :global(.scope) {
    flex: 1 1 auto;
  }
  /* The gutter is reserved only for a provider that has a mark: with none, the text starts at the field's edge.
     The text starts the same 6 px after the mark as a name does beside its mark everywhere else (UsageIcon's size,
     plus the 9 px the mark is inset by, less the few pixels a native select pads its text with on its own). */
  .scope-row:has(:global(.mark)) :global(.scope) {
    padding-inline-start: calc(10px + 16px * var(--canvas-scale));
  }
  .freshness {
    display: flex;
    flex-wrap: wrap;
    gap: var(--space-2) var(--space-4);
    align-items: center;
    margin: 0 0 0 auto;
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--canvas-scale));
  }
  /* A read that failed is not an error of what is shown: the numbers are still the last good ones. */
  .warn {
    color: var(--danger);
  }
  h3 {
    margin: 0 0 var(--space-3);
    color: var(--text);
    font-size: calc(var(--type-md) * var(--canvas-scale));
    font-weight: var(--weight-strong);
    letter-spacing: 0.01em;
  }
  .context {
    margin: 0 0 var(--space-5);
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--canvas-scale));
    line-height: 1.4;
  }
  .quiet {
    margin: var(--space-5) 0;
    color: var(--muted);
    font-size: calc(var(--type-md) * var(--canvas-scale));
    text-align: center;
  }
  .quiet.bad {
    color: var(--danger);
  }
  .stale {
    display: flex;
    flex-wrap: wrap;
    gap: var(--space-4);
    align-items: center;
    margin: 0 0 var(--space-5);
    color: var(--danger);
    font-size: calc(var(--type-sm) * var(--canvas-scale));
  }
  /* Read out when a day is picked, never on its own: see `announced`. */
  .sr {
    position: absolute;
    width: 1px;
    height: 1px;
    margin: -1px;
    overflow: hidden;
    clip-path: inset(50%);
    white-space: nowrap;
  }
  .tiles {
    display: grid;
    grid-template-columns: repeat(3, minmax(0, 1fr));
    gap: var(--space-4);
  }
  /* Each total is a card: lifted, never outlined. */
  .tile {
    display: grid;
    align-content: start;
    gap: var(--space-1);
    min-width: 0;
    padding: var(--space-6);
    background: var(--raised);
    border-radius: var(--r-lg);
    box-shadow: var(--rise);
  }
  .tile b {
    font-size: calc(var(--type-2xl) * var(--canvas-scale));
    font-variant-numeric: tabular-nums;
    font-weight: var(--weight-strong);
    letter-spacing: -0.02em;
  }
  .tile span {
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--canvas-scale));
    line-height: 1.35;
  }
  .tile .sub {
    color: var(--muted);
  }
  .tile .bad {
    color: var(--danger);
  }
  /* One chart: columns on a shared baseline in one panel, each exactly as tall as its share of the busiest day. */
  .chart-wrap {
    position: relative;
  }
  .chart {
    display: grid;
    grid-auto-flow: column;
    grid-auto-columns: minmax(0, 1fr);
    gap: 1px;
    margin: 0;
    padding: var(--space-6) var(--space-4) var(--space-3);
    background: var(--well);
    border-radius: var(--r-lg);
    list-style: none;
  }
  .chart li {
    display: flex;
    min-width: 0;
  }
  .col {
    position: relative;
    display: grid;
    grid-template-rows: 64px auto;
    gap: 6px;
    width: 100%;
    min-width: 0;
    /* Room inside the picked ring, so a full bar never touches it. */
    padding: 4px 3px 2px;
    color: inherit;
    font: inherit;
    background: none;
    border: 0;
    border-radius: var(--r-sm);
    cursor: pointer;
  }
  .col:focus-visible {
    outline: var(--ring);
    outline-offset: 1px;
  }
  .bar {
    display: flex;
    align-items: flex-end;
    justify-content: center;
    min-width: 0;
    min-height: 0;
  }
  /* A week in a wide window: the column is the hit area, the bar a readable width inside it. */
  .fill {
    display: block;
    width: min(100%, 40px);
    background: color-mix(in oklab, var(--accent) 45%, var(--well));
    border-radius: 3px 3px 1px 1px;
    transition: background-color var(--dur-quick) ease;
  }
  .col:hover .fill,
  li.picked .fill {
    background: var(--accent);
  }
  /* The picked day is ringed, not filled: a full-height box behind a short bar read as a bar of its own.
     The ring holds the bar and stops above the labels, so no label, however wide the text size makes it,
     ever runs into or across it; the button under it still takes a click on the label. */
  li.picked .col::before {
    content: '';
    position: absolute;
    inset: 0 0 auto;
    height: calc(4px + 64px + 3px);
    border-radius: var(--r-sm);
    box-shadow: inset 0 0 0 1px var(--edge);
    pointer-events: none;
  }
  /* A column is as wide as its share of the panel, and a month's label is longer than that: it
     paints over the empty columns beside it (centred, so both ways) rather than widening one. */
  .tick {
    min-width: 0;
    overflow: visible;
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--canvas-scale));
    font-variant-numeric: tabular-nums;
    text-align: center;
    white-space: nowrap;
    /* A drag across the chart is a drag, not a text selection of the labels. */
    user-select: none;
    -webkit-user-select: none;
  }
  /* Today is told by its word and an accent underline, whichever day is picked; only the picked
     day is ringed, drawn solid and set bold, so two columns never both read as chosen. */
  li.today .tick {
    color: var(--text);
    text-decoration: underline;
    text-decoration-color: var(--accent);
    text-decoration-thickness: 1.5px;
    text-underline-offset: 3px;
  }
  li.picked .tick {
    color: var(--text);
    font-weight: var(--weight-strong);
  }
  /* A month's column is narrower than the word: today's label ends at its column's right edge and grows
     left over the empty labels beside it (an overflowing flex item spills toward its start), on the same
     row and baseline as every other label. */
  .month li.today .tick {
    display: flex;
    justify-content: flex-end;
  }
  /* What the picked day holds, under a label of its own: the three figures pack from the left in
     one fixed gap rather than sitting under the tile columns, so they read as a group at any width. */
  .dayline {
    margin: var(--space-4) 0 0;
  }
  .day {
    margin: 0 0 var(--space-3);
    font-size: calc(var(--type-md) * var(--canvas-scale));
    font-weight: var(--weight-strong);
    font-variant-numeric: tabular-nums;
  }
  .day-figures {
    display: flex;
    flex-wrap: wrap;
    gap: 6px 32px;
  }
  .day-figure {
    display: grid;
    gap: 1px;
    font-variant-numeric: tabular-nums;
  }
  .day-figure .value {
    margin: 0;
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--canvas-scale));
    line-height: 1.4;
  }
  .day-figure .value b {
    color: var(--text);
    font-size: calc(var(--type-md) * var(--canvas-scale));
    font-weight: var(--weight-strong);
  }
  .day-figure .sub {
    margin: 0;
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--canvas-scale));
    line-height: 1.35;
  }
  .day-figure .sub.bad {
    color: var(--danger);
  }
  /* Models are numbers, not bars: a name keeps its own line, and the figures sit under it when narrow. */
  /* The artifact's table rows: split by a rule, lit when pointed at. */
  .models {
    display: grid;
    margin: 0;
    padding: 0;
    list-style: none;
  }
  .models li {
    display: grid;
    grid-template-columns: minmax(0, 1fr);
    gap: var(--space-3);
    align-items: baseline;
    padding: var(--space-4) 12px;
    border-top: 1px solid var(--line);
    transition: background-color var(--dur-quick) ease;
  }
  .models li:first-child {
    border-top: 0;
  }
  .models li:hover {
    background: var(--hover);
  }
  /* The model leads; who made its calls sits at the row's right in the muted
     meta voice, as a rail row's time does, and gives way first when space runs out. */
  .who {
    display: flex;
    gap: var(--space-5);
    align-items: center;
    min-width: 0;
  }
  .model {
    display: flex;
    gap: var(--space-3);
    align-items: flex-start;
    min-width: 0;
  }
  .model :global(.mark) {
    margin-block-start: calc((1lh - var(--mark-size)) / 2);
  }
  .model span {
    overflow-wrap: anywhere;
  }
  .by {
    flex: 0 100 auto;
    min-width: 0;
    margin-inline-start: auto;
    overflow: hidden;
    text-align: end;
    text-overflow: ellipsis;
    white-space: nowrap;
  }
  .model {
    font-size: calc(var(--type-md) * var(--canvas-scale));
  }
  .by {
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--canvas-scale));
  }
  .figures {
    display: flex;
    flex-wrap: wrap;
    gap: 2px 10px;
    justify-content: flex-start;
  }
  .fig {
    display: inline-flex;
    gap: var(--space-2);
    align-items: baseline;
    font-size: calc(var(--type-sm) * var(--canvas-scale));
    font-variant-numeric: tabular-nums;
    white-space: nowrap;
  }
  .fig .k {
    color: var(--muted);
  }
  .fig .v {
    color: var(--text);
    font-size: calc(var(--type-md) * var(--canvas-scale));
  }
  .fig.bad .v {
    color: var(--danger);
  }
  .note {
    margin: var(--space-4) 0 0;
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--canvas-scale));
  }
  .about {
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--canvas-scale));
    line-height: 1.45;
  }
  /* The artifact's collapsible: a quiet line that lights when pointed at. */
  .about summary {
    display: flex;
    align-items: center;
    gap: var(--space-4);
    width: fit-content;
    min-height: var(--h-md);
    margin: 0 -6px;
    padding: 4px 6px;
    color: var(--muted);
    list-style: none;
    border-radius: var(--r-sm);
    cursor: pointer;
  }
  .about summary::-webkit-details-marker {
    display: none;
  }
  .about summary:hover {
    color: var(--text);
    background: var(--hover);
  }
  .about summary :global(.chev) {
    --icon: 14px;
    transition: transform var(--dur-base) var(--ease-out);
  }
  .about[open] summary :global(.chev) {
    transform: rotate(90deg);
  }
  .about p {
    margin: var(--space-3) 0 0;
  }
  /* A phone's sheet or a narrow window: names wrap rather than truncate, controls grow to a thumb's size. */
  @container (max-width: 420px) {
    .usage {
      padding: var(--space-5) var(--space-5) var(--space-6);
      gap: var(--space-6);
    }
    .head :global(.select),
    .about summary {
      min-height: 44px;
      font-size: calc(var(--type-md) * var(--canvas-scale));
    }
    .scope-row {
      flex: 1 1 100%;
    }
    .freshness {
      width: 100%;
      margin: 0;
    }
    .tiles {
      gap: var(--space-3);
    }
    .tile {
      padding: var(--space-4) var(--space-5);
    }
    .models li {
      grid-template-columns: minmax(0, 1fr);
      gap: var(--space-2);
    }
    .who {
      display: grid;
      gap: 0;
    }
    .by {
      margin-inline-start: 0;
      text-align: start;
    }
    .model span,
    .by {
      overflow: visible;
      overflow-wrap: anywhere;
      text-overflow: clip;
      white-space: normal;
    }
    .figures {
      justify-content: flex-start;
    }
  }
</style>

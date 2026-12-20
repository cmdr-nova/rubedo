<script lang="ts">
  import { ApiError, getStats, type StatsReport } from '../api';
  import {
    badges,
    chronotype,
    dayWords,
    favouriteTool,
    figure,
    homePath,
    hourWords,
    peakHour,
    progressPercent,
    progressShare,
    sharePercent,
    shortText,
    thinkingWords,
  } from '../usage/recap';
  import { countText, localOffset } from '../usage/usage';
  import BarList from '../ui/parts/BarList.svelte';
  import Button from '../ui/parts/Button.svelte';
  import CalendarHeatmap from '../ui/parts/CalendarHeatmap.svelte';
  import HourBars from '../ui/parts/HourBars.svelte';
  import Punchcard from '../ui/parts/Punchcard.svelte';
  import Segmented from '../ui/parts/Segmented.svelte';
  import StatTile from '../ui/parts/StatTile.svelte';

  // The year-round dashboard (robot-docs/web.md#stats-and-wrapped): what the
  // daemon remembers doing in a calendar year of this page's clock, or all
  // time. Tokens by day and limits stay in usage & limits. While the daemon
  // still gathers older history the totals are partial; it says so and reads
  // again every few seconds until they are whole.

  let {
    onwrapped,
  }: {
    /** Replays a year's wrapped; without it there is no replay button. */
    onwrapped?: (year: number) => void;
  } = $props();

  const thisYear = new Date().getFullYear();
  let span = $state(String(thisYear));
  let report = $state<StatsReport | null>(null);
  let failure = $state<{ old: boolean; text: string } | null>(null);
  let loading = $state(true);
  let firstYear = $state(thisYear);
  let round = $state(0);

  const year = $derived(span === 'all' ? null : Number(span));
  const spans = $derived([
    ...Array.from(
      { length: Math.min(3, thisYear - firstYear + 1) },
      (_, back) => ({
        value: String(thisYear - back),
        label: String(thisYear - back),
      }),
    ),
    { value: 'all', label: 'all time' },
  ]);

  $effect(() => {
    const asked = year;
    void round;
    const controller = new AbortController();
    loading = true;
    getStats(asked, localOffset(), controller.signal)
      .then((found) => {
        report = found;
        failure = null;
        if (found.first_activity_at)
          firstYear = new Date(found.first_activity_at).getFullYear();
      })
      .catch((error) => {
        if (controller.signal.aborted) return;
        failure = {
          old:
            error instanceof ApiError &&
            (error.status === 404 || error.status === 405),
          text: String((error as Error).message ?? error),
        };
      })
      .finally(() => {
        if (!controller.signal.aborted) loading = false;
      });
    return () => controller.abort();
  });

  // Partial counts: read again until the daemon has gathered everything.
  $effect(() => {
    if (!report?.progress) return;
    const timer = setTimeout(() => round++, 3000);
    return () => clearTimeout(timer);
  });

  const totals = $derived(report?.totals ?? null);
  const today = new Date().toLocaleDateString('en-CA');
  const range = $derived.by(() => {
    if (!report) return null;
    const first = report.days[0]?.date;
    if (report.year !== null) {
      const end = `${report.year}-12-31`;
      return { from: `${report.year}-01-01`, to: end < today ? end : today };
    }
    return first
      ? { from: first, to: report.days.at(-1)?.date ?? today }
      : null;
  });
  const type = $derived(report ? chronotype(report.hours) : null);
  const earned = $derived(report ? badges(report) : []);
  const peak = $derived(report ? peakHour(report.hours) : null);
  const others = $derived(
    report?.tools.filter((tool) => tool.name !== 'python') ?? [],
  );
  const since = $derived(
    report?.first_activity_at
      ? new Date(report.first_activity_at)
          .toLocaleDateString('en-US', {
            month: 'long',
            day: 'numeric',
            year: 'numeric',
          })
          .toLowerCase()
      : null,
  );
</script>

<div class="stats nodrag nowheel">
  <header class="head">
    <Segmented label="period" bind:value={span} options={spans} />
    {#if onwrapped && year !== null}
      <Button variant="ghost" icon="sparkles" onclick={() => onwrapped(year)}>
        replay {year} wrapped
      </Button>
    {/if}
  </header>

  {#if failure && !report}
    <p class="quiet" role="alert">
      <span aria-hidden="true">(｡•︿•｡)</span>
      {failure.old
        ? 'this daemon doesn’t keep stats yet. update albedo and they start counting.'
        : `couldn’t read the stats: ${failure.text}`}
    </p>
  {:else if !report || !totals}
    <p class="quiet" role="status">reading what this daemon remembers…</p>
  {:else}
    <section aria-labelledby="stats-totals" aria-busy={loading}>
      <h3 id="stats-totals">
        {report.year === null
          ? 'all time'
          : report.year === thisYear
            ? `${report.year} so far`
            : report.year}
        {#if failure}<span class="warn">· not the newest read</span>{/if}
      </h3>
      <p class="context">
        {since ? `since ${since} · ` : ''}everything this daemon remembers, in
        this page’s days and hours
      </p>
      {#if report.progress}
        {@const share = progressShare(report.progress)}
        <p class="gathering">
          <span class="face" aria-hidden="true">(˘ω˘)</span>
          <span role="status">
            still gathering older history
          </span>{#if share !== null}<span class="percent" aria-hidden="true">
              · {progressPercent(share)}
            </span>{/if}
        </p>
      {/if}
      <div class="tiles">
        <StatTile
          value={figure(totals.sessions)}
          label="sessions"
          title="{totals.sessions.toLocaleString()} sessions, subagents included"
        />
        <StatTile
          value={figure(totals.typed_messages)}
          label="messages you typed"
        />
        <StatTile
          value={figure(totals.turns_completed)}
          label="turns answered"
        />
        <StatTile value={figure(totals.cells)} label="python cells" />
        <StatTile
          value={shortText(totals.output_tokens)}
          label="tokens written"
          title="{totals.output_tokens.toLocaleString()} output tokens"
        />
        <StatTile
          value="{sharePercent(
            totals.cached_input_tokens,
            totals.input_tokens,
          ) ?? 0}%"
          label="input from cache"
          title="{totals.cached_input_tokens.toLocaleString()} of {totals.input_tokens.toLocaleString()} input tokens"
        />
        <StatTile
          value={figure(totals.subagents)}
          label="subagents"
          sub={totals.max_agent_depth > 1
            ? `${totals.max_agent_depth} generations deep`
            : undefined}
        />
        <StatTile
          value="{totals.longest_streak_days} days"
          label="longest streak"
        />
        <StatTile value={figure(totals.active_days)} label="active days" />
        <StatTile
          value={thinkingWords(totals.thought_ms)}
          label="spent thinking"
        />
        <StatTile value={figure(totals.tool_calls)} label="tool calls" />
        <StatTile value={figure(totals.stops)} label="times you said stop" />
      </div>
    </section>

    {#if range && report.days.length}
      <section aria-labelledby="stats-days">
        <h3 id="stats-days">turns per day</h3>
        <p class="context">
          {#if report.busiest_day}busiest: {dayWords(report.busiest_day.date)},
            {report.busiest_day.turns.toLocaleString()} turns{/if}
          {#if report.year === null && report.days.length >= 366}· the latest
            366 active days{/if}
        </p>
        <CalendarHeatmap
          days={report.days.map((day) => ({
            date: day.date,
            value: day.turns,
          }))}
          from={range.from}
          to={range.to}
          label="turns per day"
          describe={(date, value) => {
            const day = report?.days.find((entry) => entry.date === date);
            return `${dayWords(date)}: ${value.toLocaleString()} ${value === 1 ? 'turn' : 'turns'}${day?.typed_messages ? `, ${day.typed_messages.toLocaleString()} typed` : ''}`;
          }}
        />
      </section>
    {/if}

    <div class="columns">
      {#if type && peak !== null}
        <section aria-labelledby="stats-hours">
          <h3 id="stats-hours">
            when you write <span class="aside">{type.name}</span>
          </h3>
          <p class="context">{type.blurb}. busiest at {hourWords(peak)}.</p>
          {#if earned.length}
            <ul class="badges">
              {#each earned as badge (badge.id)}
                <li>
                  <b>also {badge.name}</b>
                  <span>{badge.blurb} {badge.kaomoji}</span>
                </li>
              {/each}
            </ul>
          {/if}
          <HourBars
            hours={report.hours}
            label="typed messages by hour; busiest at {hourWords(peak)}"
          />
          <div class="gap"></div>
          <Punchcard
            rows={report.punchcard}
            label="typed messages by weekday and hour"
          />
        </section>
      {/if}

      {#if report.models.length}
        <section aria-labelledby="stats-models">
          <h3 id="stats-models">models <span class="aside">calls</span></h3>
          <BarList
            label="models by provider calls"
            items={report.models.map((model) => ({
              key: model.model,
              label: model.model,
              value: model.calls,
              text: model.calls.toLocaleString(),
              note: `${sharePercent(model.calls, totals.provider_calls) ?? 0}% · ${countText(model.output_tokens)} tokens written`,
            }))}
          />
        </section>
      {/if}

      {#if report.workspaces.length}
        <section aria-labelledby="stats-places">
          <h3 id="stats-places">
            workspaces <span class="aside">sessions</span>
          </h3>
          <BarList
            mono
            label="workspaces by sessions"
            items={report.workspaces.map((place) => ({
              key: place.path,
              label: homePath(place.path),
              value: place.sessions,
              title: place.path,
            }))}
          />
        </section>
      {/if}

      {#if others.length}
        <section aria-labelledby="stats-tools">
          <h3 id="stats-tools">
            tools beyond python <span class="aside">calls</span>
          </h3>
          <BarList
            label="tools other than python by calls"
            items={others.map((tool) => ({
              key: tool.name,
              label: tool.name,
              value: tool.calls,
            }))}
          />
          <p class="note">
            python itself ran {totals.cells.toLocaleString()} cells{#if favouriteTool(report.tools)};
              {favouriteTool(report.tools)?.name} is the favourite sidekick{/if}.
          </p>
        </section>
      {/if}

      {#if report.longest_sessions.length}
        <section aria-labelledby="stats-epic">
          <h3 id="stats-epic">
            epic sessions <span class="aside">transcript rows</span>
          </h3>
          <BarList
            label="the longest sessions by transcript rows"
            items={report.longest_sessions.map((session) => ({
              key: session.id,
              label: session.title || 'untitled session',
              value: session.rows,
            }))}
          />
        </section>
      {/if}

      <section aria-labelledby="stats-made">
        <h3 id="stats-made">made &amp; tended</h3>
        <ul class="facts">
          {#each report.extension_facts as fact (fact.id)}
            <li>
              <span>{fact.label}</span><b>{fact.value.toLocaleString()}</b>
            </li>
          {/each}
          <li>
            <span>turns that failed</span><b>
              {totals.turns_failed.toLocaleString()}
            </b>
          </li>
          <li>
            <span>turns stopped or cut short</span><b>
              {(
                totals.turns_interrupted + totals.turns_abandoned
              ).toLocaleString()}
            </b>
          </li>
          <li>
            <span>provider errors</span><b>
              {totals.provider_errors.toLocaleString()}
            </b>
          </li>
        </ul>
      </section>
    </div>

    <p class="foot">
      usage &amp; limits has tokens by day and what is left of each limit<br />
      <span aria-hidden="true">˚ ✦ . ˚ made with love by albedo ˚ . ✦ ˚</span>
    </p>
  {/if}
</div>

<style>
  .stats {
    display: grid;
    flex: 1;
    align-content: start;
    justify-content: center;
    grid-template-columns: minmax(0, 980px);
    gap: var(--space-8);
    min-height: 0;
    padding: var(--space-6) var(--space-6) var(--space-8);
    overflow-y: auto;
    overscroll-behavior: contain;
    scrollbar-width: thin;
    container-type: inline-size;
  }
  .stats > *,
  .columns > * {
    min-width: 0;
  }
  .head {
    display: flex;
    flex-wrap: wrap;
    gap: var(--space-4);
    align-items: center;
    justify-content: space-between;
  }
  h3 {
    display: flex;
    gap: var(--space-4);
    align-items: baseline;
    justify-content: space-between;
    margin: 0 0 var(--space-3);
    font-size: calc(var(--type-md) * var(--canvas-scale));
    font-weight: var(--weight-strong);
  }
  .aside,
  .warn {
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--canvas-scale));
    font-weight: var(--weight-regular);
  }
  .warn {
    color: var(--danger);
  }
  .context {
    margin: 0 0 var(--space-5);
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--canvas-scale));
    line-height: 1.4;
  }
  .gathering {
    width: fit-content;
    margin: calc(-1 * var(--space-3)) 0 var(--space-5);
    padding: var(--space-2) var(--space-4);
    color: var(--accent-text);
    font-size: calc(var(--type-sm) * var(--canvas-scale));
    font-variant-numeric: tabular-nums;
    background: var(--accent-soft);
    border-radius: var(--r-full);
  }
  .gathering .face {
    margin-inline-end: var(--space-3);
  }
  .gathering .percent {
    margin-inline-start: var(--space-2);
  }
  .quiet {
    margin: var(--space-8) 0;
    color: var(--muted);
    font-size: calc(var(--type-md) * var(--canvas-scale));
    text-align: center;
  }
  .tiles {
    display: grid;
    grid-template-columns: repeat(auto-fill, minmax(140px, 1fr));
    gap: var(--space-4);
  }
  .columns {
    display: grid;
    grid-template-columns: repeat(2, minmax(0, 1fr));
    gap: var(--space-8) var(--space-8);
    align-items: start;
  }
  @container (max-width: 640px) {
    .columns {
      grid-template-columns: minmax(0, 1fr);
    }
  }
  .badges {
    display: grid;
    gap: var(--space-3);
    margin: 0 0 var(--space-6);
    padding: 0;
    list-style: none;
  }
  .badges li {
    display: grid;
    gap: var(--space-1);
    padding: var(--space-4) var(--space-5);
    background: var(--accent-soft);
    border-radius: var(--r-md);
  }
  .badges b {
    color: var(--accent-text);
    font-size: calc(var(--type-md) * var(--canvas-scale));
    font-weight: var(--weight-strong);
  }
  .badges span {
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--canvas-scale));
  }
  .gap {
    height: var(--space-6);
  }
  .note {
    margin: var(--space-5) 0 0;
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--canvas-scale));
  }
  .facts {
    display: grid;
    margin: 0;
    padding: 0;
    list-style: none;
  }
  .facts li {
    display: flex;
    justify-content: space-between;
    gap: var(--space-5);
    padding: var(--space-3) 0;
    font-size: calc(var(--type-md) * var(--canvas-scale));
    border-top: 1px solid var(--line);
  }
  .facts li:first-child {
    border-top: 0;
  }
  .facts b {
    font-variant-numeric: tabular-nums;
    font-weight: var(--weight-medium);
  }
  .foot {
    margin: 0;
    color: var(--faint);
    font-size: calc(var(--type-sm) * var(--canvas-scale));
    line-height: 1.7;
    text-align: center;
  }
</style>

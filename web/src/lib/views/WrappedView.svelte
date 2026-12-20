<script lang="ts">
  import { getWrapped, markWrappedSeen, type WrappedState } from '../api';
  import {
    MASCOT_HANDLE,
    MASCOT_URL,
    chronotype,
    figure,
    homePath,
    progressPercent,
    progressShare,
    progressWords,
    shareSpec,
    shareSummary,
    shareText,
    shortText,
    wrappedCards,
    type Card,
    type Part,
  } from '../usage/recap';
  import { countText, localOffset } from '../usage/usage';
  import BarList from '../ui/parts/BarList.svelte';
  import Button from '../ui/parts/Button.svelte';
  import Confetti from '../ui/parts/Confetti.svelte';
  import Dialog from '../ui/parts/Dialog.svelte';
  import ShareCard from '../ui/parts/ShareCard.svelte';
  import CountUp from '../ui/parts/CountUp.svelte';
  import ProgressBar from '../ui/parts/ProgressBar.svelte';
  import Punchcard from '../ui/parts/Punchcard.svelte';
  import StatTile from '../ui/parts/StatTile.svelte';
  import Story from '../ui/parts/Story.svelte';
  import StoryCard from '../ui/parts/StoryCard.svelte';

  // A year's wrapped as a story (robot-docs/web.md#stats-and-wrapped): the
  // daemon's facts, this client's words (usage/recap.ts). While the daemon is
  // still counting, a loading card shows how far it has got and asks again
  // until the story can start; the first card on screen tells the daemon the
  // year was seen, so no other client offers it.

  let {
    year,
    state: initial = null,
    onclose,
    onstats,
  }: {
    year: number;
    /** What the page already read, so the story starts at once. */
    state?: WrappedState | null;
    onclose: () => void;
    onstats: () => void;
  } = $props();

  // svelte-ignore state_referenced_locally
  let wrapped = $state<WrappedState | null>(initial);
  let failure = $state('');
  let index = $state(0);
  let paused = $state(false);
  let burst = $state(0);
  let marked = false;
  let sharing = $state(false);

  async function read(signal?: AbortSignal) {
    try {
      wrapped = await getWrapped(year, localOffset(), signal);
      failure = '';
    } catch (error) {
      if (!signal?.aborted) failure = String((error as Error).message ?? error);
    }
  }

  // Ask until it is counted: at once without a state, then every two seconds.
  $effect(() => {
    if (wrapped && wrapped.status !== 'computing') return;
    const controller = new AbortController();
    const timer = setTimeout(() => read(controller.signal), wrapped ? 2000 : 0);
    return () => {
      clearTimeout(timer);
      controller.abort();
    };
  });

  const cards = $derived(wrapped ? wrappedCards(wrapped) : []);
  const report = $derived(wrapped?.report ?? null);
  const summary = $derived(wrapped ? shareSummary(wrapped) : null);
  const progress = $derived(wrapped?.progress ?? null);
  const share = $derived(progressShare(progress));

  function shown(at: number) {
    if (!marked) {
      marked = true;
      markWrappedSeen(year).catch(() => (marked = false));
    }
    if (cards[at]?.id === 'finale') burst++;
  }

  function headlineText(card: Card): string {
    const big = card.headline;
    if ('words' in big) return big.words;
    return format(card)(big.count);
  }

  function format(card: Card): (count: number) => string {
    const big = card.headline;
    if ('words' in big) return () => big.words;
    if (big.style === 'percent') return (count) => `${count.toFixed(1)}%`;
    if (big.style === 'short') return (count) => shortText(count);
    return (count) => Math.round(count).toLocaleString();
  }

  /** Short words take the display size; a model's name, say, only where the card is wide. */
  const sizeOf = (words: string) =>
    words.length <= 10 ? 'display' : words.length <= 16 ? 'fit' : 'title';

  function replay() {
    index = 0;
    paused = false;
  }
</script>

{#snippet sentence(parts: Part[])}
  <p>
    {#each parts as part, at (at)}{#if typeof part === 'string'}{part}{:else}<b>
          {part.strong}
        </b>{/if}{/each}
  </p>
{/snippet}

{#snippet close()}
  <Button
    variant="ghost"
    size="sm"
    icon="x"
    label="close wrapped"
    onclick={onclose}
  />
{/snippet}

{#snippet endings(lead: boolean)}
  <div class="row">
    <Button
      variant={lead ? 'primary' : 'default'}
      icon="bar-chart"
      onclick={onstats}
    >
      see all stats
    </Button>
    <Button icon="image" onclick={() => ((sharing = true), (paused = true))}>
      screenshot
    </Button>
    <Button icon="repeat" onclick={replay}>replay</Button>
  </div>
{/snippet}

<div class="wrapped">
  {#if report && cards.length}
    <Story
      count={cards.length}
      bind:index
      bind:paused
      seconds={(at) => cards[at].seconds}
      label="albedo wrapped {year}"
      onshow={shown}
      actions={close}
    >
      {#snippet card(at)}
        {@const card = cards[at]}
        <StoryCard
          kicker={card.kicker}
          unit={card.unit}
          kaomoji={card.kaomoji}
          tone={card.tone}
          size={sizeOf(headlineText(card))}
        >
          {#snippet headline()}
            {#if 'count' in card.headline}
              <CountUp value={card.headline.count} format={format(card)} />
            {:else}
              <span class:face={card.id === 'kaomoji'}>
                {headlineText(card)}
              </span>
            {/if}
          {/snippet}
          {#each card.lines as line, at (at)}
            {@render sentence(line)}
          {/each}
          {#if card.id === 'model'}
            <BarList
              grow
              label="models by provider calls"
              items={report.models.slice(0, 5).map((model) => ({
                key: model.model,
                label: model.model,
                value: model.calls,
                text: countText(model.calls),
                title: `${model.calls.toLocaleString()} calls`,
              }))}
            />
          {:else if card.id === 'chronotype'}
            <Punchcard
              pop
              rows={report.punchcard}
              label="typed messages by weekday and hour; {chronotype(
                report.hours,
              ).name}"
            />
          {:else if card.id === 'subagents'}
            <p
              class="tree"
              aria-label="{report.totals.max_agent_depth} generations of agents"
            >
              <span>you</span>
              {#each { length: Math.max(1, report.totals.max_agent_depth) } as _, depth (depth)}
                <span class="arrow">→</span><span class="face">ʕ•ᴥ•ʔ</span>
              {/each}
            </p>
          {:else if card.id === 'home'}
            <ul class="places">
              {#each report.workspaces.slice(1, 5) as place (place.path)}
                <li>
                  <span class="path">{homePath(place.path)}</span>
                  <span>{place.sessions.toLocaleString()}</span>
                </li>
              {/each}
            </ul>
          {:else if card.id === 'made'}
            <div class="tiles">
              {#each report.extension_facts
                .filter((fact) => fact.value > 0)
                .slice(0, 6) as fact (fact.id)}
                <StatTile value={figure(fact.value)} label={fact.label} />
              {/each}
            </div>
          {:else if card.id === 'kaomoji' && wrapped?.kaomoji}
            <ol class="faces" aria-label="the runners up">
              {#each wrapped.kaomoji.top.slice(1, 5) as face (face.kaomoji)}
                <li>
                  <span class="face">{face.kaomoji}</span>
                  <span class="count">{face.count.toLocaleString()}</span>
                </li>
              {/each}
            </ol>
          {:else if card.id === 'finale'}
            {@const totals = report.totals}
            <div class="tiles">
              <StatTile
                value={figure(totals.typed_messages)}
                label="messages"
              />
              <StatTile
                value={shortText(totals.output_tokens)}
                label="tokens written"
              />
              <StatTile
                value="{totals.longest_streak_days} days"
                label="longest streak"
              />
              <StatTile
                value={chronotype(report.hours).name}
                label="chronotype"
              />
            </div>
            {@render endings(true)}
          {:else if card.id === 'mascot'}
            <div class="row">
              <Button
                variant="primary"
                icon="external-link"
                href={MASCOT_URL}
                target="_blank"
                rel="noopener noreferrer"
              >
                {MASCOT_HANDLE} on bluesky<span class="sr-only">
                  (opens in a new tab)
                </span>
              </Button>
            </div>
            {@render endings(false)}
          {/if}
        </StoryCard>
      {/snippet}
    </Story>
    <Confetti {burst} />
    {#if sharing && summary}
      <Dialog
        width="720px"
        dismissible
        oncancel={() => (sharing = false)}
        aria-labelledby="wrapped-share-title"
      >
        {#snippet header()}
          <h2 id="wrapped-share-title">your {year}, in one picture</h2>
          <p>
            made right here in the browser, ready for bluesky. nothing is sent
            anywhere.
          </p>
        {/snippet}
        <ShareCard
          spec={shareSpec(summary)}
          label={summary.alt}
          filename="albedo-wrapped-{year}.png"
          text={shareText(summary)}
        />
        {#snippet footer()}
          <Button variant="ghost" onclick={() => (sharing = false)}>
            close
          </Button>
        {/snippet}
      </Dialog>
    {/if}
  {:else if failure || wrapped?.status === 'failed'}
    <div class="waiting" role="alert">
      <p class="face" aria-hidden="true">(｡•︿•｡)</p>
      <p>i couldn’t count {year} this time.</p>
      <p class="quiet">{failure || wrapped?.failure?.detail || ''}</p>
      <div class="row">
        <Button
          icon="refresh-cw"
          onclick={() => ((failure = ''), (wrapped = null))}
        >
          try again
        </Button>
        <Button variant="ghost" onclick={onclose}>close</Button>
      </div>
    </div>
  {:else}
    <div class="waiting">
      <p class="face" aria-hidden="true">(˘ω˘)</p>
      <p class="title">gathering your {year}…</p>
      <div class="loading">
        <ProgressBar
          value={share}
          label="gathering {year}"
          valuetext={share === null
            ? progressWords(progress, year)
            : `${progressPercent(share)}, ${progressWords(progress, year)}`}
        />
        <p class="quiet phase">
          <span role="status">{progressWords(progress, year)}</span>
          {#if share !== null}<span aria-hidden="true">
              {progressPercent(share)}
            </span>{/if}
        </p>
      </div>
      <p class="quiet">
        the first time takes a little while. the story starts here when it’s
        ready.
      </p>
      <div class="row">
        <Button variant="ghost" onclick={onclose}>
          skip<kbd aria-hidden="true">esc</kbd>
        </Button>
      </div>
    </div>
  {/if}
</div>

<style>
  .wrapped {
    position: relative;
    height: 100%;
    min-height: 0;
    overflow: hidden;
    color: var(--text);
    background: var(--surface);
  }
  .wrapped :global(b) {
    font-weight: var(--weight-strong);
  }
  .face {
    font-family: var(--face);
    letter-spacing: -0.03em;
  }
  .row {
    display: flex;
    flex-wrap: wrap;
    gap: var(--space-4);
  }
  .tiles {
    display: grid;
    grid-template-columns: repeat(2, minmax(0, 1fr));
    gap: var(--space-4);
  }
  .tree {
    display: flex;
    flex-wrap: wrap;
    gap: var(--space-3);
    align-items: baseline;
    color: var(--muted);
  }
  .tree .face {
    color: var(--subagent);
  }
  .arrow {
    color: var(--faint);
  }
  .places,
  .faces {
    display: grid;
    gap: var(--space-4);
    margin: 0;
    padding: 0;
    list-style: none;
  }
  .places li,
  .faces li {
    display: flex;
    justify-content: space-between;
    gap: var(--space-5);
    padding-bottom: var(--space-3);
    border-bottom: 1px dashed var(--line);
  }
  .path {
    overflow: hidden;
    font-family: var(--mono);
    font-size: calc(var(--type-md) * var(--ui-scale));
    text-overflow: ellipsis;
    white-space: nowrap;
  }
  .count {
    color: var(--muted);
    font-variant-numeric: tabular-nums;
  }
  .waiting {
    display: grid;
    align-content: center;
    justify-items: center;
    gap: var(--space-4);
    height: 100%;
    padding: var(--space-8);
    text-align: center;
  }
  .waiting p {
    margin: 0;
    max-width: 34ch;
  }
  .waiting .face {
    color: var(--accent);
    font-size: calc(var(--type-3xl) * var(--ui-scale));
  }
  .quiet {
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--ui-scale));
  }
  .title {
    font-size: calc(var(--type-xl) * var(--ui-scale));
    font-weight: var(--weight-strong);
  }
  .loading {
    display: grid;
    gap: var(--space-3);
    width: min(100%, 320px);
    margin-block: var(--space-2);
  }
  .waiting .phase {
    display: flex;
    gap: var(--space-4);
    justify-content: space-between;
    max-width: none;
    font-variant-numeric: tabular-nums;
    text-align: left;
  }
  /* Esc means nothing without a keyboard; the button says skip on its own. */
  @media (hover: none) and (pointer: coarse) {
    .waiting kbd {
      display: none;
    }
  }
</style>

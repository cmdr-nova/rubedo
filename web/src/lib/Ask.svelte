<script lang="ts">
  import type { Session } from './api';
  import { ago } from './ui/format';
  import type { Need } from './sessions/triage';

  // A chat that waits on you (triage.ts), as a card: its name, why it waits,
  // its own last words, and for a question a yes and a no to send straight
  // back. The phone's list and the sessions rail on a touch screen both show
  // it, so the answer is one tap away on every size. `dense` is the rail's
  // narrower cut.
  let {
    session,
    need,
    current = false,
    dense = false,
    onopen,
    onanswer,
  }: {
    session: Session;
    need: Need;
    current?: boolean;
    dense?: boolean;
    onopen: () => void;
    onanswer: (text: string) => void;
  } = $props();
  const name = $derived(session.name || 'untitled session');
</script>

<article
  class="ask"
  class:blocked={need.kind === 'blocked'}
  class:current
  class:dense
>
  <button class="open" onclick={onopen}>
    <span class="head">
      <span class="name">{name}</span>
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
        aria-label="answer yes to {name}"
        onclick={() => onanswer('yes')}
      >
        yes
      </button>
      <button aria-label="answer no to {name}" onclick={() => onanswer('no')}>
        no
      </button>
      <button class="other" onclick={onopen}>reply…</button>
    </div>
  {/if}
</article>

<style>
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
  .when {
    flex: none;
    color: var(--faint);
    font-size: calc(var(--type-sm) * var(--ui-scale));
  }
  /* The rail's cut: a size down, three lines of words, buttons that still
     take a finger. */
  .dense {
    border-radius: 12px;
  }
  .dense .open {
    gap: 4px;
    padding: 10px 12px;
  }
  .dense .head .name {
    font-size: calc(var(--type-lg) * var(--ui-scale));
  }
  .dense .said {
    font-size: calc(var(--type-md) * var(--ui-scale));
    -webkit-line-clamp: 3;
    line-clamp: 3;
  }
  .dense .answers {
    gap: 6px;
    padding: 0 8px 8px;
  }
  .dense .answers button {
    height: 40px;
    padding: 0 12px;
    font-size: calc(var(--type-lg) * var(--ui-scale));
    border-radius: 20px;
  }
  /* A phone on its side has about 390px of height: two lines of words keep
     more than one card in view. */
  @media (max-height: 500px) {
    .dense .open {
      padding: 8px 12px;
    }
    .dense .said {
      -webkit-line-clamp: 2;
      line-clamp: 2;
    }
  }
</style>

<script lang="ts">
  import { onMount } from 'svelte';
  import { FRAME_MS, frames } from '../moods';
  import { NOTE, QUESTION, type CdQuestion } from './cd.svelte';

  // The /cd question for a folder on another host, centred over the page
  // like the terminal's box: ↑ ↓ move the highlight between yes and no,
  // Enter does the highlighted one, Esc changes nothing, or, once yes is
  // moving, puts the box away while the daemon goes on.
  let {
    question,
    onno,
    onclose,
  }: {
    question: CdQuestion;
    /** No: move only the kernel, as /cd always did. */
    onno: () => void;
    onclose: () => void;
  } = $props();

  let dialog = $state<HTMLDialogElement>();
  let frame = $state(0);
  const q = $derived(question);
  const animating = $derived(q.checking || q.phase === 'moving');
  const face = $derived.by(() => {
    const shown = frames('connecting', [...q.host].reduce((sum, char) => sum * 31 + char.charCodeAt(0), 7));
    return shown[frame % shown.length];
  });

  onMount(() => dialog?.showModal());
  $effect(() => {
    if (!animating) return;
    const timer = setInterval(() => frame++, FRAME_MS);
    return () => clearInterval(timer);
  });
  // A box put away comes back when the move settles.
  $effect(() => {
    if (!dialog) return;
    if (q.hidden && dialog.open) dialog.close();
    else if (!q.hidden && !dialog.open) dialog.showModal();
  });

  function act() {
    if (q.phase === 'asking') {
      if (q.yes && q.canMove) void q.begin();
      else onno();
    } else if (q.phase === 'failed') void q.begin();
    else if (q.phase === 'moved') onclose();
  }

  function dismiss() {
    if (q.phase === 'moving') q.hidden = true;
    else onclose();
  }

  function keydown(event: KeyboardEvent) {
    const key = event.key;
    // Enter on a footer button is that button's; anywhere else it does the highlighted line.
    if (q.phase === 'asking' && ['ArrowUp', 'ArrowDown', 'Tab'].includes(key)) q.toggle();
    else if (key === 'Enter' && !event.isComposing && !(event.target as HTMLElement).closest('footer')) act();
    else if (key !== 'Escape') return;
    else dismiss();
    event.preventDefault();
    event.stopPropagation();
  }

  const verb = $derived(q.phase === 'failed' ? 'retry' : q.phase === 'moved' ? 'close' : q.yes ? 'move' : 'cd');

  // The focus stays on the highlighted line, so the keys and the ring agree.
  $effect(() => {
    if (q.phase === 'asking' && !q.hidden) dialog?.querySelector<HTMLElement>(q.yes ? '[data-choice="yes"]' : '[data-choice="no"]')?.focus();
  });
</script>

<dialog bind:this={dialog} aria-label="/cd" oncancel={(event) => (event.preventDefault(), dismiss())} onkeydown={keydown} onclick={(event) => event.target === dialog && q.phase !== 'moving' && dismiss()}>
  <div class="box">
    <header><span class="title">/cd</span><span class="target" title={q.target}>{q.target}</span></header>
    <p class="question">{QUESTION}</p>
    <p class="note">{NOTE}</p>

    {#if q.phase === 'asking'}
      <div class="choices" role="radiogroup" aria-label="move the agent">
        <button
          type="button"
          role="radio"
          data-choice="yes"
          class="choice"
          class:on={q.yes}
          aria-checked={q.yes}
          aria-disabled={!q.canMove}
          onclick={() => q.canMove && (q.yes ? act() : ((q.touched = true), (q.yes = true)))}
        >
          <span class="mark" aria-hidden="true">{q.yes ? '›' : ''}</span>
          <span class="label">yes</span>
          {#if q.checking}
            <span class="aside">checking {q.host} <span class="face">{face}</span></span>
          {:else if !q.canMove}
            <span class="aside">unavailable</span>
          {/if}
          {#if q.checking}
            <span class="detail"></span>
          {:else if q.canMove}
            <span class="detail">{q.facts}</span>
          {:else}
            <span class="detail reason">{q.unavailable}</span>
          {/if}
        </button>
        <button type="button" role="radio" data-choice="no" class="choice" class:on={!q.yes} aria-checked={!q.yes} onclick={() => (!q.yes ? act() : ((q.touched = true), (q.yes = false)))}>
          <span class="mark" aria-hidden="true">{q.yes ? '' : '›'}</span>
          <span class="label">no</span>
        </button>
      </div>
    {:else if q.phase === 'moving'}
      <div class="state" role="status">
        <p><span class="lead">moving to {q.host}</span> <span class="face">{face}</span></p>
        <div class="bar" class:unknown={q.share === null}><span style:width="{(q.share ?? 0.3) * 100}%"></span></div>
        <p class="faint">{q.progress}</p>
      </div>
    {:else if q.phase === 'moved'}
      <div class="state" role="status">
        <p><span class="ok">moved</span> <span class="lead">to {q.host} · {q.target}</span></p>
        <p class="faint">open it there: <code>albedo web</code> on {q.host}{q.move?.target_home ? ` (albedo home ${q.move.target_home})` : ''}</p>
        {#if q.move?.lost.length}<p class="faint">not restored: {q.move.lost.join(', ')}</p>{/if}
      </div>
    {:else}
      <div class="state" role="alert">
        <p class="error">{q.failure}</p>
        <p class="faint">the session stays here, as it was.</p>
      </div>
    {/if}

    <footer>
      {#if q.phase === 'moving'}
        <button type="button" class="quiet" onclick={dismiss}>hide<span class="why">· the move goes on</span><kbd>esc</kbd></button>
      {:else}
        {#if q.phase !== 'moved'}
          <button type="button" class="quiet" onclick={dismiss}>{q.phase === 'failed' ? 'close' : 'cancel'}<kbd>esc</kbd></button>
        {/if}
        <button type="button" class="primary" onclick={act}>{verb}<kbd>↵</kbd></button>
      {/if}
    </footer>
  </div>
</dialog>

<style>
  dialog {
    width: min(480px, calc(100vw - 24px));
    padding: 0;
    color: var(--text);
    background: var(--surface);
    border: 0;
    border-radius: 14px;
    box-shadow: var(--shadow-raised);
  }
  dialog::backdrop {
    background: var(--scrim);
  }
  .box {
    display: flex;
    flex-direction: column;
    padding: 14px 18px 16px;
    font-size: calc(13.5px * var(--ui-scale));
    line-height: 1.45;
  }
  header {
    display: flex;
    align-items: baseline;
    gap: 10px;
    min-width: 0;
    margin-bottom: 10px;
  }
  .title {
    flex: none;
    font: 600 calc(12.5px * var(--ui-scale)) var(--mono);
  }
  .target {
    min-width: 0;
    overflow: hidden;
    color: var(--muted);
    font: calc(12.5px * var(--ui-scale)) var(--mono);
    white-space: nowrap;
    text-overflow: ellipsis;
  }
  p {
    margin: 0;
  }
  .question {
    font-size: calc(15px * var(--ui-scale));
    font-weight: 600;
    text-wrap: balance;
  }
  .note,
  .faint {
    color: var(--faint);
  }
  .note {
    margin-top: 2px;
  }

  .choices {
    display: grid;
    gap: 2px;
    margin: 14px -8px 0;
  }
  .choice {
    display: grid;
    grid-template-columns: 14px auto 1fr;
    column-gap: 4px;
    align-items: baseline;
    padding: 7px 8px;
    color: var(--muted);
    font: inherit;
    text-align: left;
    background: none;
    border: 0;
    border-radius: 9px;
    cursor: pointer;
    transition: background-color 120ms ease;
  }
  .choice:hover:not([aria-disabled='true']) {
    background: var(--hover);
  }
  .choice.on {
    color: var(--accent);
    background: color-mix(in oklab, var(--accent) 14%, transparent);
  }
  .choice[aria-disabled='true'] {
    cursor: default;
  }
  .choice[aria-disabled='true'] .label {
    color: var(--faint);
  }
  .choice:focus-visible {
    outline: 1px solid color-mix(in oklab, var(--accent) 45%, transparent);
    outline-offset: -1px;
  }
  .mark {
    font-weight: 700;
  }
  .label {
    font-weight: 600;
  }
  .aside {
    justify-self: start;
    margin-left: 10px;
    color: var(--muted);
    font-size: calc(12.5px * var(--ui-scale));
  }
  .detail {
    grid-column: 2 / -1;
    color: var(--faint);
    font-size: calc(12.5px * var(--ui-scale));
  }
  .detail:empty {
    display: none;
  }
  .face {
    color: var(--accent);
    font-family: var(--face);
    white-space: pre;
  }

  .state {
    display: grid;
    gap: 6px;
    margin-top: 14px;
  }
  .lead {
    color: var(--muted);
  }
  .ok {
    color: var(--added);
    font-weight: 600;
  }
  .error {
    color: var(--danger);
    overflow-wrap: anywhere;
  }
  code {
    font: calc(12.5px * var(--ui-scale)) var(--mono);
  }
  .bar {
    height: 4px;
    overflow: hidden;
    background: var(--well);
    border-radius: 2px;
  }
  .bar span {
    display: block;
    height: 100%;
    background: var(--accent);
    border-radius: 2px;
    transition: width 300ms ease;
  }
  .bar.unknown span {
    animation: sweep 1.4s ease-in-out infinite;
  }
  @keyframes sweep {
    from {
      transform: translateX(-100%);
    }
    to {
      transform: translateX(340%);
    }
  }
  @media (prefers-reduced-motion: reduce) {
    .bar.unknown span {
      animation: none;
    }
  }

  footer {
    display: flex;
    justify-content: flex-end;
    gap: 8px;
    margin-top: 16px;
  }
  footer button {
    display: inline-flex;
    align-items: center;
    gap: 2px;
    padding: 6px 8px 6px 12px;
    color: var(--text);
    font: inherit;
    font-weight: 550;
    background: var(--well);
    border: 0;
    border-radius: 9px;
    cursor: pointer;
  }
  footer .primary {
    color: var(--surface);
    background: var(--accent);
  }
  .why {
    margin-left: 0.35em;
    color: var(--muted);
    font-weight: 400;
  }
  kbd {
    display: inline-grid;
    place-items: center;
    min-width: 18px;
    height: 18px;
    margin-left: 6px;
    padding: 0 4px;
    color: inherit;
    font: 600 calc(11px * var(--ui-scale)) var(--sans);
    background: color-mix(in oklab, currentColor 14%, transparent);
    border-radius: 5px;
    opacity: 0.8;
  }

  @media (max-width: 760px) {
    dialog {
      width: calc(100vw - 20px);
      margin: auto auto 10px;
    }
    kbd {
      display: none;
    }
    footer button {
      flex: 1;
      justify-content: center;
      padding: 10px 12px;
    }
  }
</style>

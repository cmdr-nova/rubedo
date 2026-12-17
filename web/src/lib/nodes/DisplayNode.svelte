<script lang="ts">
  import type { SelectedLineRange } from '@pierre/diffs';
  import { diffKey, diffs, quoteLines } from '../sessions/anchors';
  import { copyText } from '../api';
  import type { DisplayWindow, WindowProps } from '../board/board.svelte';
  import { boards } from '../board/boards.svelte';
  import type { DisplayMode } from '../transcript/display';
  import { prefs } from '../ui/prefs.svelte';
  import DisplayView from '../views/DisplayView.svelte';
  import WindowFrame from './WindowFrame.svelte';

  let { id, data, selected }: WindowProps<DisplayWindow> = $props();
  let pointerY = 0;
  let chosen = $state<'rendered' | 'raw' | null>(null);
  let natural = $state<DisplayMode>('markdown');
  let mode = $state<DisplayMode>('markdown');
  let text = $state('');
  let copied = $state(false);

  function comment(path: string, change: number, range: SelectedLineRange) {
    const board = boards.board;
    const known = diffs.get(diffKey(id, path, change));
    if (!board || !known) return;
    const side = range.endSide ?? range.side ?? 'additions';
    const [start, end] =
      range.start <= range.end
        ? [range.start, range.end]
        : [range.end, range.start];
    board.noteBeside(
      {
        kind: 'lines',
        window: id,
        path,
        change,
        side,
        start,
        end,
        quote: quoteLines(known.diff, side, start, end),
      },
      pointerY - 16,
    );
  }

  async function copy() {
    if (!text) return;
    await copyText(text);
    copied = true;
    setTimeout(() => (copied = false), 1400);
  }
</script>

<div
  class="display-node"
  onpointerdowncapture={(event) => (pointerY = event.clientY)}
>
  <WindowFrame {id} selected={!!selected} title={data.title || 'display'}>
    {#snippet meta()}
      <span class="controls nodrag">
        <span class="seg" role="tablist" aria-label="display format">
          <button
            role="tab"
            aria-selected={mode !== 'code'}
            class:on={mode !== 'code'}
            onclick={() => (chosen = 'rendered')}
          >
            {natural === 'diff' ? 'diff' : 'rendered'}
          </button>
          <button
            role="tab"
            aria-selected={mode === 'code'}
            class:on={mode === 'code'}
            onclick={() => (chosen = 'raw')}
          >
            {natural === 'code' ? 'code' : 'raw'}
          </button>
        </span>
        {#if mode === 'code' || mode === 'diff'}
          <button
            class="chip"
            aria-pressed={prefs.wrapCode}
            title="wrap long lines"
            onclick={() => (prefs.wrapCode = !prefs.wrapCode)}
          >
            wrap
          </button>
        {/if}
        <button
          class="chip"
          onclick={copy}
          title={copied ? 'copied' : 'copy content'}
        >
          {copied ? 'copied' : 'copy'}
        </button>
      </span>
    {/snippet}

    <DisplayView
      sessionId={data.sessionId}
      entryId={data.entryId}
      index={data.index}
      title={data.title}
      detail={boards.board?.displayDetail(id)}
      windowId={id}
      bind:chosen
      ontitle={(found) => boards.board?.setDisplayTitle(id, found)}
      onstate={(state) => ({ natural, mode, text } = state)}
      oncomment={comment}
    />
  </WindowFrame>
</div>

<style>
  .display-node {
    display: contents;
  }
  .controls {
    display: inline-flex;
    align-items: center;
    gap: 6px;
  }
  .seg {
    display: inline-flex;
    gap: 2px;
    padding: 2px;
    background: var(--well);
    border-radius: 8px;
  }
  .seg button {
    height: 20px;
    padding: 0 8px;
    color: var(--muted);
    font: inherit;
    font-size: calc(var(--type-sm) * var(--canvas-scale));
    background: none;
    border: 0;
    border-radius: 6px;
    cursor: pointer;
    transition:
      background-color 120ms ease,
      color 120ms ease;
  }
  .seg button:hover {
    color: var(--text);
  }
  .seg button.on {
    color: var(--text);
    background: var(--surface);
  }
  .chip {
    height: 24px;
    padding: 0 8px;
    color: var(--muted);
    font: inherit;
    font-size: calc(var(--type-sm) * var(--canvas-scale));
    background: var(--well);
    border: 0;
    border-radius: 8px;
    cursor: pointer;
    transition:
      background-color 120ms ease,
      color 120ms ease;
  }
  .chip:hover,
  .chip[aria-pressed='true'] {
    color: var(--text);
    background: var(--selected);
  }
</style>

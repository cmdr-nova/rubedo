<script lang="ts">
  import type { SelectedLineRange } from '@pierre/diffs';
  import { diffKey, diffs, quoteLines } from '../sessions/anchors';
  import { copyText } from '../api';
  import type { DisplayWindow, WindowProps } from '../board/board.svelte';
  import { boards } from '../board/boards.svelte';
  import type { DisplayMode } from '../transcript/display';
  import { prefs } from '../ui/prefs.svelte';
  import Button from '../ui/parts/Button.svelte';
  import Segmented from '../ui/parts/Segmented.svelte';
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
        <Segmented
          label="display format"
          size="sm"
          options={[
            {
              value: 'rendered',
              label: natural === 'diff' ? 'diff' : 'rendered',
            },
            { value: 'raw', label: natural === 'code' ? 'code' : 'raw' },
          ]}
          bind:value={
            () => (mode === 'code' ? 'raw' : 'rendered'),
            (next) => (chosen = next)
          }
        />
        {#if mode === 'code' || mode === 'diff'}
          <Button
            variant="ghost"
            size="sm"
            icon="wrap-text"
            label="wrap long lines"
            title="wrap long lines"
            pressed={prefs.wrapCode}
            onclick={() => (prefs.wrapCode = !prefs.wrapCode)}
          />
        {/if}
        <Button
          variant="ghost"
          size="sm"
          icon={copied ? 'check' : 'copy'}
          label={copied ? 'copied' : 'copy content'}
          title={copied ? 'copied' : 'copy content'}
          onclick={copy}
        />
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
    gap: var(--space-2);
  }
</style>

<script lang="ts">
  import {
    arrangeQueue,
    clearQueue,
    dropQueued,
    moveQueuedFirst,
    type QueueCollection,
    type QueueItem,
  } from '../api';
  import type { Transcript } from '../transcript/transcript.svelte';
  import Icon from '../ui/foundation/Icon.svelte';
  let { sessionId, transcript }: { sessionId: string; transcript: Transcript } =
    $props();
  const items = $derived(transcript.queue);
  const total = $derived(transcript.queueTotal);
  const blocker = $derived(transcript.blockingReason);
  // The newest few sit by the composer; the rest open above them on request.
  const FOLDED = 3;
  let unfolded = $state(false);
  const shown = $derived(
    unfolded
      ? items
      : items.filter(
          (item, index) =>
            index >= items.length - FOLDED ||
            transcript.editing?.id === item.id,
        ),
  );
  const folded = $derived(items.length - shown.length);
  let failed = $state('');
  const error = $derived(failed || transcript.queueError || '');
  let dragging = $state<string | null>(null);
  let busy = $state<string | null>(null);
  async function act(
    id: string,
    action: () => Promise<QueueCollection>,
    dropped: string[] = [],
  ) {
    busy = id;
    try {
      transcript.applyQueue(await action(), dropped);
      failed = '';
    } catch (cause) {
      failed = (cause as Error).message;
      void transcript.refreshQueue();
    } finally {
      busy = null;
    }
  }
  function delivery(item: QueueItem) {
    return {
      steer: 'next step',
      wait: 'after this turn',
      alone: 'own turn',
      next_turn: 'with next turn',
      attach: 'attached now',
    }[item.delivery];
  }
  function attached(item: QueueItem) {
    const images = item.images.length;
    return [
      ...(images ? [`${images} image${images === 1 ? '' : 's'}`] : []),
      ...item.files.map((file) => file.name),
    ].join(', ');
  }
  function preview(item: QueueItem) {
    const text = item.text.trim().replace(/\s+/g, ' ');
    return (
      text ||
      (item.images.length || item.files.length ? 'attachments' : 'empty input')
    );
  }
  async function clear() {
    if (
      !confirm(
        `clear ${total} waiting ${total === 1 ? 'item' : 'items'} from the queue?`,
      )
    )
      return;
    const ids = items.map((item) => item.id);
    await act('all', () => clearQueue(sessionId), ids);
  }
  async function unsend(id: string) {
    busy = id;
    try {
      await transcript.unsend(id);
      failed = '';
    } catch (cause) {
      failed = (cause as Error).message;
    } finally {
      busy = null;
    }
  }
  async function reorder(target: string) {
    if (!dragging || dragging === target) return;
    const ids = items.map((item) => item.id);
    const from = ids.indexOf(dragging),
      to = ids.indexOf(target);
    ids.splice(from, 1);
    ids.splice(to, 0, dragging);
    await act('order', () => arrangeQueue(sessionId, ids));
    dragging = null;
  }
</script>

{#if items.length || blocker || error}
  <section class="queue" aria-label="waiting inputs">
    <header>
      <span class="title">waiting <span class="count">{total}</span></span>
      {#if items.length > FOLDED}<button
          class="fold"
          aria-expanded={unfolded}
          onclick={() => (unfolded = !unfolded)}
        >
          {unfolded ? 'show fewer' : `${folded} more`}
          <Icon name="chevron-down" size={14} class={unfolded ? '' : 'up'} />
        </button>{/if}
      {#if total > 1}<button
          class="clear"
          disabled={busy !== null}
          onclick={clear}
        >
          clear all
        </button>{/if}
    </header>
    {#if blocker}
      <p class="error" role="status">can't start a turn · {blocker}</p>
    {/if}
    {#if error}<p class="error" role="alert">
        couldn't update the queue. {error}
      </p>{/if}
    {#if items.length}
      <ol>
        {#each shown as item (item.id)}
          {@const index = items.indexOf(item)}
          <li
            draggable="true"
            class:dragging={dragging === item.id}
            class:busy={busy === item.id}
            class:editing={transcript.editing?.id === item.id}
            ondragstart={() => (dragging = item.id)}
            ondragover={(event) => event.preventDefault()}
            ondrop={() => reorder(item.id)}
            ondragend={() => (dragging = null)}
          >
            <span class="from">{item.from || item.source}</span>
            {#if transcript.own(item.id)}<button
                class="preview own"
                title={item.text}
                disabled={busy !== null ||
                  transcript.editing !== null ||
                  transcript.editPending !== null}
                onclick={() => transcript.beginEdit(item.id)}
              >
                {preview(item)}{#if item.text_truncated}…{/if}
              </button>{:else}<span class="preview" title={item.text}>
                {preview(item)}{#if item.text_truncated}…{/if}
              </span>{/if}
            {#if item.images.length || item.files.length}<span
                class="attached"
                title={attached(item)}
              >
                {attached(item)}
              </span>{/if}
            <span class="delivery">
              {transcript.editing?.id === item.id ? 'editing' : delivery(item)}
            </span>
            <span class="actions">
              {#if transcript.own(item.id)}<button
                  aria-label="edit waiting message"
                  title="edit waiting message"
                  disabled={busy !== null ||
                    transcript.editing !== null ||
                    transcript.editPending !== null}
                  onclick={() => transcript.beginEdit(item.id)}
                >
                  <Icon name="pencil" size={14} />
                </button>{/if}
              <button
                class:first={index === 0}
                aria-label="move to the front"
                title="move to the front"
                disabled={busy !== null || index === 0}
                onclick={() =>
                  act(item.id, () => moveQueuedFirst(sessionId, item.id))}
              >
                <Icon name="arrow-up" size={14} />
              </button><button
                class="drop"
                aria-label={transcript.own(item.id)
                  ? 'take back into the composer'
                  : 'drop'}
                title={transcript.own(item.id)
                  ? 'take back into the composer'
                  : 'drop'}
                disabled={busy !== null}
                onclick={() =>
                  transcript.own(item.id)
                    ? unsend(item.id)
                    : act(item.id, () => dropQueued(sessionId, item.id), [
                        item.id,
                      ])}
              >
                <Icon name="x" size={14} />
              </button>
            </span>
            {#if item.last_error}<span class="failure">
                couldn't deliver: {item.last_error}
              </span>{/if}
          </li>
        {/each}
      </ol>
    {/if}
  </section>
{/if}

<style>
  .queue {
    flex: none;
    margin: 0 10px 6px;
    padding: 6px 0 4px;
    color: var(--text);
    border-top: 1px solid var(--line);
    font-size: calc(var(--type-sm) * var(--canvas-scale));
  }
  header {
    display: flex;
    align-items: center;
    gap: var(--space-2);
    min-height: var(--h-sm);
    padding: 0 0 var(--space-1) var(--space-4);
    color: var(--muted);
    font-weight: var(--weight-medium);
  }
  .title {
    margin-right: auto;
  }
  .count {
    margin-left: 3px;
    font-variant-numeric: tabular-nums;
  }
  /* Quiet buttons at the composer's sm height: ghost words in the header, ghost icons on a row. */
  button {
    display: inline-flex;
    align-items: center;
    justify-content: center;
    gap: var(--space-2);
    min-width: var(--h-sm);
    height: var(--h-sm);
    padding: 0 var(--space-4);
    color: var(--muted);
    font: inherit;
    font-weight: var(--weight-medium);
    background: transparent;
    border: 0;
    border-radius: var(--r-sm);
    cursor: pointer;
    transition:
      background-color var(--dur-quick) ease,
      color var(--dur-quick) ease;
  }
  button:hover:not(:disabled) {
    color: var(--text);
    background: var(--hover);
  }
  button:focus-visible {
    outline: var(--ring);
    outline-offset: -2px;
  }
  button:disabled {
    opacity: 0.5;
    cursor: wait;
  }
  .actions button {
    padding: 0;
  }
  .fold :global(.icon.up) {
    rotate: 180deg;
  }
  .clear:hover:not(:disabled),
  .drop:hover:not(:disabled) {
    color: var(--danger);
  }
  li.editing {
    background: var(--hover);
  }
  li.editing .delivery {
    color: var(--accent);
  }
  ol {
    display: grid;
    max-height: min(30vh, 220px);
    margin: 0;
    padding: 0;
    overflow-y: auto;
    list-style: none;
  }
  li {
    display: flex;
    flex-wrap: wrap;
    align-items: center;
    gap: var(--space-1) var(--space-4);
    min-width: 0;
    min-height: var(--h-md);
    padding: var(--space-2) var(--space-2) var(--space-2) var(--space-4);
    border-radius: var(--r-md);
    cursor: grab;
  }
  li:hover {
    background: var(--hover);
  }
  li.dragging,
  li.busy {
    opacity: 0.45;
  }
  .from {
    flex: none;
    max-width: 30%;
    overflow: hidden;
    font-weight: var(--weight-medium);
    white-space: nowrap;
    text-overflow: ellipsis;
  }
  .preview {
    flex: 1 1 0;
    min-width: 0;
    overflow: hidden;
    white-space: nowrap;
    text-overflow: ellipsis;
  }
  .preview.own {
    display: block;
    height: auto;
    padding: 0;
    color: inherit;
    font-weight: inherit;
    text-align: left;
    cursor: text;
  }
  .preview.own:hover:not(:disabled) {
    background: transparent;
  }
  .preview.own:disabled {
    opacity: 1;
    cursor: default;
  }
  .attached,
  .delivery {
    flex: none;
    color: var(--muted);
    white-space: nowrap;
  }
  .attached {
    max-width: 25%;
    overflow: hidden;
    text-overflow: ellipsis;
  }
  .actions {
    display: flex;
    flex: none;
  }
  .first {
    visibility: hidden;
  }
  .failure,
  .error {
    color: var(--danger);
  }
  .failure {
    flex-basis: 100%;
  }
  .error {
    margin: 0 var(--space-4) var(--space-2);
    overflow-wrap: anywhere;
  }
  @media (hover: hover) {
    .actions {
      opacity: 0;
    }
    li:hover .actions,
    li:focus-within .actions {
      opacity: 1;
    }
  }
  @media (max-width: 600px) {
    .queue {
      margin: 0 8px 4px;
      font-size: var(--type-md);
    }
    .delivery {
      display: none;
    }
  }
</style>

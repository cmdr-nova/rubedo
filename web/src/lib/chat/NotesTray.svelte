<script lang="ts">
  import { chip } from '../anchors';
  import type { Board, NoteWindow } from '../board.svelte';
  import { windowName } from '../notes';

  // The notes that go with the chat's next message, as a pending review
  // gathers its comments: one chip each, naming what it is on. A click shows
  // the note on the canvas; × holds it back from the send without losing it,
  // and + puts it back.
  let { board, notes, windowId }: { board: Board; notes: NoteWindow[]; windowId: string } = $props();
  const going = $derived(notes.filter((note) => !note.data.held).length);
  const held = $derived(notes.length - going);
  const name = (window: string) => (window === windowId ? 'this chat' : windowName(board, window));
</script>

<section class="tray" aria-label="notes">
  <p>
    {#if going}{going} {going === 1 ? 'note goes' : 'notes go'} with your next message{:else}no notes go with your next message{/if}{#if held}<span class="faint">{` · ${held} held back`}</span>{/if}
  </p>
  <ul>
    {#each notes as note (note.id)}
      <li class:held={note.data.held}>
        <button type="button" class="chip" title={note.data.text} onclick={() => board.focus(note.id)}>{chip(note.data.target!, name)}</button>
        <button
          type="button"
          class="hold"
          aria-label={note.data.held ? 'put this note back in' : 'hold this note back'}
          title={note.data.held ? 'put it back' : 'hold it back from this message'}
          onclick={() => board.updateNote(note.id, { held: !note.data.held })}
        >
          {#if note.data.held}
            <svg viewBox="0 0 16 16" width="10" height="10" aria-hidden="true"><path d="M8 3.5v9M3.5 8h9" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" /></svg>
          {:else}
            <svg viewBox="0 0 16 16" width="10" height="10" aria-hidden="true"><path d="M4.5 4.5l7 7M11.5 4.5l-7 7" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" /></svg>
          {/if}
        </button>
      </li>
    {/each}
  </ul>
</section>

<style>
  .tray {
    display: flex;
    flex-direction: column;
    gap: 5px;
    margin: 0 0 6px;
  }
  p {
    margin: 0;
    color: var(--muted);
    font-size: 11.5px;
  }
  .faint {
    color: var(--faint);
  }
  ul {
    display: flex;
    flex-wrap: wrap;
    gap: 4px;
    max-height: 64px;
    margin: 0;
    padding: 0;
    overflow-y: auto;
    list-style: none;
    scrollbar-width: thin;
  }
  li {
    display: flex;
    align-items: center;
    min-width: 0;
    max-width: 100%;
    color: var(--accent);
    background: color-mix(in oklab, var(--accent) 10%, transparent);
    border-radius: 999px;
    transition: opacity 120ms ease;
  }
  li.held {
    color: var(--muted);
    background: var(--well);
    opacity: 0.7;
  }
  li.held .chip {
    text-decoration: line-through;
  }
  button {
    color: inherit;
    font: inherit;
    background: none;
    border: 0;
    cursor: pointer;
  }
  .chip {
    min-width: 0;
    max-width: 220px;
    padding: 2px 2px 2px 9px;
    overflow: hidden;
    font-size: 12px;
    white-space: nowrap;
    text-overflow: ellipsis;
  }
  .hold {
    display: grid;
    flex: none;
    place-items: center;
    width: 20px;
    height: 20px;
    margin-right: 1px;
    padding: 0;
    border-radius: 50%;
    opacity: 0.6;
  }
  .hold:hover {
    background: var(--hover);
    opacity: 1;
  }
</style>

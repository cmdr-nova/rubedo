<script lang="ts">
  import { describe, showTarget, targetAt } from '../sessions/anchors';
  import type { NoteWindow, WindowProps } from '../board/board.svelte';
  import { windowBoard } from '../board/boards.svelte';
  import { sendable, sendNotes, windowName } from '../sessions/notes';
  import { tying } from '../runtime/tie.svelte';
  import Icon from '../ui/foundation/Icon.svelte';
  import Button from '../ui/parts/Button.svelte';

  // A note on the canvas. Drag its top edge to move it; drag the tie from
  // its corner onto a window, a message, a block or the selected text in a
  // chat, lines in a diff, or a part of a page to make it about that (drop
  // it on empty canvas to set it loose). A written, tied note goes with its
  // chat's next message unless it is kept on its own, which the footer
  // toggles; ⌘↵ sends it alone. A sent note stays, faded, until it is
  // dismissed.
  let { id, data, selected }: WindowProps<NoteWindow> = $props();
  const getBoard = windowBoard();
  const board = $derived(getBoard());
  let field = $state<HTMLTextAreaElement>();
  let sending = $state(false);
  let problem = $state('');

  const about = $derived(
    describe(data.target, (window) =>
      board ? windowName(board, window) : 'a closed window',
    ),
  );
  const ready = $derived(
    !!board && !data.sent && sendable(board, { id, type: 'note', data }),
  );

  // A note just made is for writing in. The canvas keeps a node hidden
  // until it has measured it, and a hidden field cannot take focus, so try
  // for a few frames.
  $effect(() => {
    if (!field || !board?.fresh.delete(id)) return;
    let tries = 10;
    let frame = 0;
    const attempt = () => {
      field?.focus();
      if (document.activeElement !== field && --tries > 0)
        frame = requestAnimationFrame(attempt);
    };
    frame = requestAnimationFrame(attempt);
    return () => cancelAnimationFrame(frame);
  });

  async function send() {
    if (!board || !ready) return;
    sending = true;
    problem = '';
    try {
      await sendNotes(board, [{ id, type: 'note', data }]);
    } catch (error) {
      problem = String((error as Error).message ?? error);
    } finally {
      sending = false;
    }
  }

  function keydown(event: KeyboardEvent) {
    event.stopPropagation();
    if (event.key === 'Enter' && (event.metaKey || event.ctrlKey)) send();
    if (event.key === 'Escape') field?.blur();
  }

  // The tie follows the pointer on the whole document, not the grip: the
  // note may redraw mid-drag and drop the grip's capture, and a tie that
  // never heard its pointer go up would stay drawn after the note is gone.
  function tie(event: PointerEvent) {
    event.preventDefault();
    event.stopPropagation();
    const pointer = event.pointerId;
    Object.assign(tying, { note: id, x: event.clientX, y: event.clientY });
    const move = (moved: PointerEvent) =>
      moved.pointerId === pointer &&
      Object.assign(tying, { x: moved.clientX, y: moved.clientY });
    const stop = () => {
      document.removeEventListener('pointermove', move, true);
      document.removeEventListener('pointerup', end, true);
      document.removeEventListener('pointercancel', stop, true);
      tying.note = null;
    };
    const end = (ended: PointerEvent) => {
      if (ended.pointerId !== pointer) return;
      stop();
      board?.updateNote(id, {
        target: targetAt(ended.clientX, ended.clientY),
        sent: false,
      });
    };
    document.addEventListener('pointermove', move, true);
    document.addEventListener('pointerup', end, true);
    document.addEventListener('pointercancel', stop, true);
  }

  // A click on what the note is about shows it: its window brought into
  // view, beside the note where they share a canvas, and scrolled to it. A
  // press that moved was the note being dragged by its header.
  let press: { x: number; y: number } | null = null;
  function visit(event: MouseEvent) {
    const target = data.target;
    const still =
      event.detail === 0 ||
      (!!press &&
        Math.hypot(event.clientX - press.x, event.clientY - press.y) < 4);
    if (!board || !target || !still) return;
    board.revealTogether([id, target.window]);
    requestAnimationFrame(() => showTarget(target));
  }

  // A note dismissed mid-tie takes its tie with it.
  $effect(() => () => {
    if (tying.note === id) tying.note = null;
  });
</script>

<article
  class="note"
  class:selected
  class:sent={data.sent}
  class:loose={!data.target}
>
  <header class="note-handle">
    <Button
      variant="ghost"
      size="sm"
      icon="link"
      class="grip nodrag"
      label="tie this note to something"
      title="drag onto what this note is about"
      onpointerdown={tie}
    />
    {#if data.target}
      <button
        class="about"
        title={data.target.kind === 'window' ? about : data.target.quote}
        onpointerdown={(event) =>
          (press = { x: event.clientX, y: event.clientY })}
        onclick={visit}
      >
        {about}
      </button>
    {:else}
      <span class="about">{about}</span>
    {/if}
    <Button
      variant="ghost"
      size="sm"
      icon="x"
      class="nodrag"
      label="dismiss note"
      title="dismiss"
      onclick={() => board?.remove(id)}
    />
  </header>
  <textarea
    bind:this={field}
    class="nodrag nowheel"
    style:zoom={data.zoom && data.zoom !== 1 ? data.zoom : undefined}
    value={data.text}
    readonly={data.sent}
    oninput={(event) =>
      board?.updateNote(id, { text: event.currentTarget.value })}
    onkeydown={keydown}
    rows="2"
    placeholder={data.target
      ? 'what about it?'
      : 'a note… tie it to something to send it'}></textarea>
  {#if data.sent}
    <footer><span class="state"><Icon name="check" />sent</span></footer>
  {:else if data.target}
    <footer>
      {#if problem}<span class="problem" title={problem}>not sent</span>
      {:else if ready}
        <Button
          variant="ghost"
          size="sm"
          class="state nodrag"
          title={data.alone
            ? 'only its own send button sends it; click to send it with your next message in the chat'
            : 'goes with your next message in the chat; click to send it only with its own button'}
          onclick={() => board?.updateNote(id, { alone: !data.alone })}
        >
          {data.alone ? 'on its own' : 'with next message'}
        </Button>
      {/if}
      <span class="spacer"></span>
      <Button
        variant="primary"
        size="sm"
        class="nodrag"
        disabled={!ready}
        busy={sending}
        onclick={send}
        title="send it to albedo now, on its own (⌘↵)"
      >
        send
      </Button>
    </footer>
  {/if}
</article>

<style>
  .note {
    display: flex;
    flex-direction: column;
    width: 100%;
    min-height: 0;
    padding: var(--space-3) var(--space-5) var(--space-4);
    color: var(--text);
    font-size: calc(var(--type-md) * var(--canvas-scale));
    background: var(--raised);
    border-radius: var(--r-lg);
    box-shadow: var(--float);
    transition:
      opacity var(--dur-base) ease,
      box-shadow var(--dur-quick) ease;
  }
  .note.selected {
    box-shadow:
      inset 0 0 0 1.5px var(--accent),
      var(--float);
  }
  .note.loose {
    background: color-mix(in oklab, var(--raised), var(--accent) 6%);
  }
  /* A sent note steps back but stays readable over whatever it sits on. */
  .note.sent {
    color: var(--muted);
    background: var(--surface);
    box-shadow: var(--window);
  }
  header {
    display: flex;
    align-items: center;
    gap: var(--space-3);
    min-width: 0;
    margin-bottom: var(--space-1);
    cursor: grab;
  }
  header > :global(.btn:first-child) {
    margin-inline-start: calc(-1 * var(--inset));
  }
  header > :global(.btn:last-child) {
    margin-inline-end: calc(-1 * var(--inset));
  }
  /* A line of text that lights up when pointed at. */
  .about {
    display: block;
    flex: 1;
    min-width: 0;
    padding: 0;
    overflow: hidden;
    color: var(--muted);
    font: inherit;
    font-size: calc(var(--type-xs) * var(--canvas-scale));
    text-align: start;
    white-space: nowrap;
    text-overflow: ellipsis;
    background: none;
    border: 0;
    cursor: inherit;
  }
  button.about:hover {
    color: var(--text);
  }
  header :global(.grip) {
    color: var(--accent);
    cursor: crosshair;
  }
  textarea {
    width: 100%;
    min-height: 44px;
    max-height: 320px;
    padding: 2px 0;
    color: var(--text);
    font: inherit;
    line-height: 1.45;
    background: none;
    border: 0;
    outline: 0;
    resize: none;
    field-sizing: content;
    cursor: text;
  }
  textarea::placeholder {
    color: var(--muted);
  }
  footer {
    display: flex;
    align-items: center;
    gap: var(--space-3);
    margin-top: var(--space-2);
  }
  .spacer {
    flex: 1;
  }
  .state {
    display: inline-flex;
    align-items: center;
    gap: var(--space-2);
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--canvas-scale));
  }
  .state :global(.icon) {
    --icon: 14px;
    color: var(--success);
  }
  /* The quiet toggle at the footer's start hangs into the padding by its inset. */
  footer :global(.btn.state) {
    min-width: 0;
    margin-inline-start: calc(-1 * var(--inset));
    overflow: hidden;
    text-overflow: ellipsis;
  }
  .problem {
    color: var(--danger);
    font-size: calc(var(--type-sm) * var(--canvas-scale));
  }
</style>

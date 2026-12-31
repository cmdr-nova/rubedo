<script lang="ts">
  import { mount, untrack, type Component } from 'svelte';
  import {
    BOARD_CONTEXT,
    buffered,
    limits,
    type Board,
    type Window,
    type WindowProps,
    type WindowType,
  } from '../board/board.svelte';
  import ChipNode from '../nodes/ChipNode.svelte';
  import { loaders, type Eager, type WindowComponent } from '../nodes/loaders';
  import NoteNode from '../nodes/NoteNode.svelte';
  import SessionNode from '../nodes/SessionNode.svelte';
  import { layout } from '../ui/layout.svelte';
  import { hosted } from './hosts';
  import LazyWindow from './LazyWindow.svelte';

  // Where a window shows: a tile, a tab, a spot on a canvas. The window is
  // mounted once (hosts.ts) and carried from slot to slot, so moving it
  // keeps its scroll, its page and its shell. A window off a canvas filling
  // the board is shown in BoardView's own slot (`over`), its place on the
  // canvas left empty until it goes back.
  let {
    board,
    window,
    tile,
    over = false,
  }: { board: Board; window: string; tile?: string; over?: boolean } = $props();

  // A chat, a note and a chip are there from the start; every other window loads on first use (nodes/loaders.ts).
  const eager: { [K in Eager]: WindowComponent<K> } = {
    session: SessionNode,
    note: NoteNode,
    chip: ChipNode,
  };

  const type = $derived(board.windows[window]?.type);
  /** Marked as the one keys act on, unless it is the only tile filling the board; a note marks itself. */
  const away = $derived(
    !over && board.expandedOver && board.expanded === window,
  );
  const marked = $derived(
    board.selected === window && type !== 'note' && board.root.kind !== 'leaf',
  );

  let slot = $state<HTMLElement>();
  let menuOpen = $state(false);

  // A floating chat keeps its board coordinates when the keyboard shrinks
  // the canvas. Shorten the slot first, then lift it if even its minimum
  // height would run below the keyboard. Leave the saved geometry alone.
  $effect(() => {
    const keyboard = layout.keyboard;
    const target = slot;
    if (type !== 'session' || !keyboard || !target?.contains(keyboard.field))
      return;
    void board.viewport;
    const frame = requestAnimationFrame(() => {
      const rect = target.getBoundingClientRect();
      if (!rect.height || rect.bottom <= keyboard.bottom) return;
      const height = target.offsetHeight;
      const covered = ((rect.bottom - keyboard.bottom) * height) / rect.height;
      const shrink = Math.min(
        covered,
        Math.max(0, height - limits('session').minHeight),
      );
      target.style.height = `${height - shrink}px`;
      target.style.top = `${shrink - covered}px`;
    });
    return () => {
      cancelAnimationFrame(frame);
      target.style.removeProperty('height');
      target.style.removeProperty('top');
    };
  });

  // Whether a menu inside is open, read when a trigger opens or closes. A
  // descendant :has() on the slot would do it in CSS, but Chrome matches it
  // again on every node a streaming reply adds, over the whole window.
  $effect(() => {
    const target = slot;
    if (!target) return;
    const read = () =>
      (menuOpen = !!target.querySelector(
        '[aria-haspopup][aria-expanded="true"]',
      ));
    read();
    const watch = new MutationObserver(read);
    watch.observe(target, {
      subtree: true,
      attributeFilter: ['aria-expanded'],
    });
    return () => watch.disconnect();
  });

  /**
   * Selects this window when a frame inside it (an artifact's page) takes the
   * focus. A press in a frame reaches neither handler on the slot: this
   * window only blurs, and the frame may become the active element after.
   */
  function framed() {
    setTimeout(() => {
      const focused = document.activeElement;
      if (focused instanceof HTMLIFrameElement && slot?.contains(focused))
        focusWindow();
    });
  }

  function focusWindow() {
    if (board.selected !== window || board.revealPane !== window)
      board.select(window);
  }

  function make(owner: Board, id: string) {
    return (target: HTMLElement) =>
      untrack(() => {
        // A closed window stays mounted until its host is swept, a frame later, still showing what it last held.
        let data: Window['data'] = owner.windows[id].data;
        const current = owner.windowData(id);
        const props: WindowProps<Window> = {
          id,
          get data() {
            return (data = current() ?? data);
          },
          get selected() {
            return owner.selected === id;
          },
        };
        const context = new Map<unknown, unknown>([[BOARD_CONTEXT, owner]]);
        const kind = owner.windows[id].type;
        if (kind in eager) {
          const component = eager[kind as Eager] as Component<
            WindowProps<Window>
          >;
          return mount(component, { target, props, context });
        }
        const load = loaders[
          kind as Exclude<WindowType, Eager>
        ] as () => Promise<Component<WindowProps<Window>>>;
        return mount(LazyWindow, {
          target,
          props: { load, props },
          context,
        });
      });
  }
</script>

<svelte:window onblur={framed} />

{#if type}
  <div
    bind:this={slot}
    class="window-slot"
    class:picked={board.picked.has(window)}
    class:selected={marked}
    class:menu-open={menuOpen}
    data-id={window}
    data-tile={tile}
    data-type={type}
    data-buffered={buffered(type) || undefined}
    data-place={over ? 'tile' : board.placeOf(window)}
    onpointerdowncapture={() => board.select(window)}
    onfocusin={focusWindow}
    {@attach away ? null : hosted(board.id, window, make(board, window))}
  ></div>
{/if}

<style>
  /* Its own stacking context, so nothing inside a window climbs over a
     floating note; a window with a menu open is lifted so the menu can
     hang over its neighbours and the notes. */
  .window-slot {
    position: relative;
    z-index: var(--z-window);
    width: 100%;
    height: 100%;
    border-radius: var(--r-xl);
  }
  .window-slot.menu-open {
    z-index: var(--z-window-menu);
  }
  /* Every mark on a window (selected, picked, a flash) is drawn on the slot,
     never on the window's frame: the window's own layers (its title bar, its
     menus) stay inside its host, so a mark lies over all of it. */
  .window-slot > :global(.window-host) {
    isolation: isolate;
  }
  /* flash() in board.svelte.ts animates it in. */
  .window-slot::before {
    position: absolute;
    inset: 0;
    z-index: 1;
    border: 2px solid var(--accent);
    border-radius: var(--r-xl);
    opacity: 0;
    content: '';
    pointer-events: none;
  }
</style>

<script lang="ts">
  import { MiniMap, NodeResizer, SvelteFlow, type NodeTypes } from '@xyflow/svelte';
  import { ZOOM, type Board } from './board.svelte';
  import { prefs } from './prefs.svelte';
  import Dots from './Dots.svelte';
  import FlowBinder from './FlowBinder.svelte';
  import { shortcut } from './keys';
  import NoteNode from './nodes/NoteNode.svelte';
  import ReviewNode from './nodes/ReviewNode.svelte';
  import TerminalNode from './nodes/TerminalNode.svelte';
  import TraceNode from './nodes/TraceNode.svelte';
  import AgentsNode from './nodes/AgentsNode.svelte';
  import Tethers from './Tethers.svelte';
  import { pixels, zoomFactor } from './wheel';
  import TraceTie from './TraceTie.svelte';
  import SessionNode from './nodes/SessionNode.svelte';
  import ArtifactNode from './nodes/ArtifactNode.svelte';
  import ChipNode from './nodes/ChipNode.svelte';
  import PtyNode from './nodes/PtyNode.svelte';

  // Mounted again on every tab switch (keyed on the board), so each board
  // opens on its own saved view.
  //
  // The wheel is handled here rather than by Svelte Flow, because a window's
  // contents and the canvas share the trackpad: a pinch zooms the canvas
  // anywhere but over a readable timeline that zooms and pans itself (a trace), an
  // up-down scroll over a readable window scrolls that window, a sideways one
  // over something that scrolls sideways (a diff's code, a wide table)
  // scrolls that, a menu floating over the canvas, or a view that pans and
  // zooms itself, keeps every scroll over it, and every other scroll pans the
  // canvas freely. Holding space drags the canvas from anywhere, over windows
  // too; the middle button drags it from the empty canvas, and over a card it
  // stays the browser's middle click; holding alt (option) drags a window by any
  // part of it, not only its title bar.
  let { board, onpalette, minimap, mapWidth }: { board: Board; onpalette: () => void; minimap: boolean; mapWidth: number } = $props();

  const nodeTypes: NodeTypes = { session: SessionNode, review: ReviewNode, terminal: TerminalNode, trace: TraceNode, agents: AgentsNode, artifact: ArtifactNode, chip: ChipNode, note: NoteNode, pty: PtyNode };

  // A double-click on empty canvas leaves a note there. Holding space, a
  // double-click anywhere, over windows too, takes the view there instead.
  const JUMP_ZOOM = 0.9;
  function dblclick(event: MouseEvent) {
    const at = { x: event.clientX, y: event.clientY };
    if (hand) {
      event.stopPropagation();
      board.centreOn(at, JUMP_ZOOM);
    } else if ((event.target as HTMLElement).classList.contains('svelte-flow__pane')) board.noteAt(at);
  }
  const READABLE = 0.6;
  let element = $state<HTMLElement>();

  function scrollerAt(under: HTMLElement | null): HTMLElement | null {
    if (board.viewport.zoom < READABLE) return null;
    const scroller = under?.closest<HTMLElement>('.nowheel') ?? null;
    return scroller && scroller.scrollHeight > scroller.clientHeight ? scroller : null;
  }

  // The path crosses into shadow roots, so Pierre's code element counts.
  function scrollsSideways(event: WheelEvent) {
    if (board.viewport.zoom < READABLE) return false;
    for (const target of event.composedPath()) {
      if (!(target instanceof HTMLElement) || target.classList.contains('svelte-flow__node')) break;
      const overflow = getComputedStyle(target).overflowX;
      if ((overflow === 'auto' || overflow === 'scroll') && target.scrollWidth > target.clientWidth + 1) return true;
    }
    return false;
  }

  let hand = $state(false);
  let panning = $state<{ x: number; y: number } | null>(null);
  let alt = $state(false);
  let carrying = $state<{ id: string; pointer: { x: number; y: number }; from: { x: number; y: number } } | null>(null);
  // The click that ends a carry is swallowed, so letting go over a link or a
  // button presses nothing (option-click would download a link).
  let swallow = false;

  function typing(target: EventTarget | null) {
    return !!(target as HTMLElement | null)?.closest('input, textarea, select, [contenteditable]:not([contenteditable="false"])');
  }

  function keydown(event: KeyboardEvent) {
    if (event.key === 'Alt') alt = true;
    if (event.key !== ' ' || typing(event.target) || event.metaKey || event.ctrlKey || event.altKey) return;
    // Held, not typed: no scrolling the page or pressing the focused button.
    event.preventDefault();
    hand = true;
  }

  function keyup(event: KeyboardEvent) {
    if (event.key === ' ') hand = false;
    if (event.key === 'Alt') alt = false;
  }

  function grab(event: PointerEvent) {
    const hit = event.button === 0 ? (event.target as Element | null)?.closest<HTMLElement>('.svelte-flow__node') : null;
    if (hit?.dataset.id) board.select(hit.dataset.id);
    const frame = hit && event.altKey && !hand ? hit : null;
    const node = frame && board.nodes.find((candidate) => candidate.id === frame.dataset.id);
    // The middle button over a card belongs to the card (its links, the
    // browser's autoscroll), so only the empty canvas pans from it.
    if (event.button === 1 && (event.target as Element).closest('.svelte-flow__node')) return;
    if (!(event.button === 1 || (hand && event.button === 0) || node)) return;
    // Taken before Svelte Flow or a window sees it, so nothing drags, selects or autoscrolls.
    event.preventDefault();
    event.stopPropagation();
    element!.setPointerCapture(event.pointerId);
    const pointer = { x: event.clientX, y: event.clientY };
    if (node) carrying = { id: node.id, pointer, from: node.position };
    else panning = pointer;
  }

  function drag(event: PointerEvent) {
    if (carrying) {
      const { pointer, from } = carrying;
      const zoom = board.viewport.zoom;
      board.place(carrying.id, { x: from.x + (event.clientX - pointer.x) / zoom, y: from.y + (event.clientY - pointer.y) / zoom });
      return;
    }
    if (!panning) return;
    const { x, y, zoom } = board.viewport;
    board.setView({ x: x + event.clientX - panning.x, y: y + event.clientY - panning.y, zoom });
    panning = { x: event.clientX, y: event.clientY };
  }

  function release() {
    if (carrying) {
      swallow = true;
      setTimeout(() => (swallow = false));
    }
    panning = null;
    carrying = null;
  }

  function click(event: MouseEvent) {
    if (!swallow) return;
    event.preventDefault();
    event.stopPropagation();
  }

  $effect(() => {
    if (!element) return;
    let gesture: 'scroller' | 'canvas' | null = null;
    let lastWheel = 0;
    const wheel = (event: WheelEvent) => {
      const rect = element!.getBoundingClientRect();
      const under = (document.elementFromPoint(event.clientX, event.clientY) ?? event.target) as HTMLElement | null;
      if (event.ctrlKey || event.metaKey) {
        // A readable window that zooms itself (a trace's timeline) takes the pinch.
        if (board.viewport.zoom >= READABLE && under?.closest('.zooms-itself')) return;
        event.preventDefault();
        board.zoomAt(zoomFactor(event), { x: event.clientX - rect.left, y: event.clientY - rect.top });
        return;
      }
      // A menu floating over the canvas, or a view that pans and zooms itself (the agents tree), keeps
      // every scroll over it, even with nothing left to scroll.
      if (board.viewport.zoom >= READABLE && under?.closest('.holds-wheel')) return;
      if (event.timeStamp - lastWheel > 140) gesture = null;
      lastWheel = event.timeStamp;
      const vertical = Math.abs(event.deltaY) >= Math.abs(event.deltaX);
      if (!vertical && board.viewport.zoom >= READABLE && under?.closest('.zooms-itself')) return;
      if (!vertical && gesture !== 'canvas' && scrollsSideways(event)) return;
      const scroller = gesture === 'canvas' ? null : scrollerAt(under);
      // A two-finger scroll over a window often starts with a 1-2 px sideways wobble as
      // both fingers land; calling preventDefault on that first event cancels native
      // scrolling of the window for the whole gesture.
      if (scroller && (gesture === 'scroller' || vertical || Math.abs(event.deltaX) <= 6)) {
        if (Math.abs(event.deltaY) > 0) gesture = 'scroller';
        // When the window was just panned under a stationary pointer, the browser's wheel
        // transaction still targets the canvas pane until the pointer moves; scroll it here.
        if ((event.target as HTMLElement | null)?.closest('.nowheel') !== scroller) {
          event.preventDefault();
          scroller.scrollTop += pixels(event, event.deltaY);
        }
        return;
      }
      gesture = 'canvas';
      event.preventDefault();
      const { x, y, zoom } = board.viewport;
      board.setView({ x: x - event.deltaX, y: y - event.deltaY, zoom });
    };
    element.addEventListener('wheel', wheel, { passive: false, capture: true });
    element.addEventListener('pointerdown', grab, { capture: true });
    return () => {
      element?.removeEventListener('wheel', wheel, { capture: true });
      element?.removeEventListener('pointerdown', grab, { capture: true });
    };
  });
</script>

<svelte:window onkeydown={keydown} onkeyup={keyup} onblur={() => (hand = alt = false)} />

<div
  class="canvas"
  class:hand
  class:panning={panning !== null}
  class:alt
  class:carrying={carrying !== null}
  bind:this={element}
  ondblclickcapture={dblclick}
  onclickcapture={click}
  onpointermove={drag}
  onpointerup={release}
  onpointercancel={release}
  role="presentation"
>
  <SvelteFlow
    bind:nodes={board.nodes}
    edges={board.edges}
    {nodeTypes}
    colorMode={prefs.resolved}
    initialViewport={board.viewport}
    minZoom={ZOOM.min}
    maxZoom={ZOOM.max}
    panOnDrag
    panOnScroll={false}
    zoomOnScroll={false}
    zoomOnPinch={false}
    zoomOnDoubleClick={false}
    deleteKey={null}
    panActivationKey={null}
    nodesConnectable={false}
    proOptions={{ hideAttribution: true }}
    onmove={(_, viewport) => (board.viewport = viewport)}
  >
    {#if prefs.dots}
      <Dots gap={36} size={3} />
    {/if}
    {#if minimap}
      <MiniMap position="bottom-right" pannable zoomable={false} width={mapWidth} height={Math.round((mapWidth * 104) / 168)} nodeBorderRadius={6} bgColor="var(--surface)" nodeColor="var(--minimap-window)" maskColor="var(--minimap-mask)" />
    {/if}
    <FlowBinder {board} />
  </SvelteFlow>
  <Tethers {board} />
  <TraceTie />

  {#if board.nodes.length === 0}
    <div class="empty">
      <p class="face kaomoji" aria-hidden="true">(・ω・)ﾉ</p>
      <p class="lead">an empty board</p>
      <p>open a session to start. windows can sit anywhere; pinch to zoom out and see them all. double-click to leave a note.</p>
      <button onclick={onpalette}>open a session <kbd>{shortcut('K')}</kbd></button>
    </div>
  {/if}
</div>

<style>
  .canvas {
    position: absolute;
    inset: 0;
  }
  .hand,
  .hand :global(*) {
    cursor: grab !important;
    user-select: none;
  }
  .panning,
  .panning :global(*) {
    cursor: grabbing !important;
  }
  .alt :global(.svelte-flow__node),
  .alt :global(.svelte-flow__node *),
  .carrying,
  .carrying :global(*) {
    cursor: move !important;
    user-select: none;
  }
  .empty {
    position: absolute;
    inset: 0;
    display: grid;
    place-content: center;
    justify-items: center;
    gap: 6px;
    text-align: center;
    pointer-events: none;
  }
  .empty p {
    max-width: 34ch;
    margin: 0;
    color: var(--muted);
    font-size: calc(13px * var(--ui-scale));
    text-wrap: balance;
  }
  .empty .face {
    margin-bottom: 4px;
    color: var(--agent);
    font-size: calc(22px * var(--ui-scale));
  }
  .empty .lead {
    color: var(--text);
    font-size: calc(15px * var(--ui-scale));
    font-weight: 560;
  }
  .empty button {
    display: flex;
    align-items: center;
    gap: 10px;
    height: 34px;
    margin-top: 12px;
    padding: 0 8px 0 14px;
    color: var(--text);
    font: inherit;
    font-size: calc(13px * var(--ui-scale));
    background: var(--surface);
    border: 0;
    border-radius: 10px;
    box-shadow: var(--shadow);
    cursor: pointer;
    pointer-events: auto;
    transition: transform 120ms ease-out, box-shadow 160ms ease;
  }
  .empty button:hover {
    box-shadow: var(--shadow-raised);
  }
  .empty button:active {
    transform: scale(0.97);
  }
</style>

<script lang="ts">
  import { untrack } from 'svelte';
  import type { Session } from '../api';
  import { stateOf, watchFamily } from '../agents';
  import { BAR, CARD, fitView, layoutTree, shapeOf, withoutInactive } from '../agentTree';
  import { boards } from '../boards.svelte';
  import { busy } from '../live.svelte';
  import LiveFace from '../LiveFace.svelte';
  import { pixels, zoomFactor } from '../wheel';

  // One family as a tree growing right: the session at the root, each agent
  // it started after it. Cards follow the agents' state and a click opens one
  // as a chat. The view is the tree's own to pan and zoom: it starts fitted
  // and centred with room around it, follows the window while it is
  // resized, and stays where the person put it once they move it, unless
  // auto-fit is on, which fits it again when agents come or go.
  let { sessionId, onopen, onfit }: { sessionId: string; onopen: (agent: Session) => void; onfit?: (content: { width: number; height: number }) => void } = $props();

  /** The room around the tree when it is fitted. */
  const PAD = 48;
  /** Inside a card, either side. */
  const CARD_PAD = 12;
  /** How far a view may zoom, how far fitting may enlarge it, and the size the window is made for it at. */
  const SCALE = { min: 0.25, max: 2.5, fit: 1.5, home: 1.2 };

  let family = $state.raw<Session[]>([]);
  let loaded = $state(false);
  let failed = $state(false);
  let surface = $state<HTMLElement>();
  let box = $state({ width: 0, height: 0 });
  let view = $state({ x: 0, y: 0, k: 1 });
  let fitted = true;
  let drag = $state<{ x: number; y: number; at: { x: number; y: number } } | null>(null);

  $effect(() =>
    watchFamily(sessionId, (found) => {
      if (found) family = found;
      loaded = !!found;
      failed = !found;
    }),
  );

  // How wide a card wants to be: as wide as its model name and its own name
  // (up to a limit), measured in the fonts the card is drawn in. Text measures
  // differently once the web fonts load, so a card is measured again then.
  let fonts = $state(0);
  let ruler: CanvasRenderingContext2D | null = null;
  $effect(() => {
    document.fonts?.ready.then(() => fonts++);
  });

  function wanted(session: Session) {
    fonts;
    ruler ??= document.createElement('canvas').getContext('2d');
    if (!surface || !ruler) return CARD.minWidth;
    const style = getComputedStyle(surface);
    const measure = (text: string, font: string) => {
      ruler!.font = font;
      return ruler!.measureText(text).width;
    };
    const name = measure(session.name || 'untitled session', `600 12.5px ${style.fontFamily}`);
    const model = measure(session.model ?? 'no model yet', `11.5px ${style.getPropertyValue('--mono')}`);
    // Slack beyond the text, so rounding in the measure never clips a name.
    return Math.max(name, model) + CARD_PAD * 2 + 8;
  }

  // The agents that are not working can be left out of the tree, the idle and
  // the closed alike. The choice is kept in this browser, since it is a way of
  // looking, not a fact about the family.
  const HIDE_KEY = 'albedo.agents.hideInactive';
  const remembered = () => {
    try {
      return localStorage.getItem(HIDE_KEY) === '1';
    } catch {
      return false;
    }
  };
  let hideInactive = $state(remembered());
  function toggleInactive() {
    hideInactive = !hideInactive;
    try {
      localStorage.setItem(HIDE_KEY, hideInactive ? '1' : '0');
    } catch {
      // Not remembered, still applied.
    }
  }
  const active = $derived(withoutInactive(family, sessionId, (session) => stateOf(session) === 'working'));
  const hasInactive = $derived(active.length < family.length);
  const shownFamily = $derived(hideInactive ? active : family);
  const hidden = $derived(family.length - shownFamily.length);

  const tree = $derived(layoutTree(shownFamily, sessionId, wanted));
  const working = $derived(new Set(family.filter(busy).map((session) => session.id)));
  // The agents that have a window on this board.
  const shown = $derived(new Set(boards.board?.nodes.flatMap((node) => (node.type === 'session' ? [node.data.sessionId] : [])) ?? []));

  // The window sizes itself to hold the tree with its room around it and the controls' below.
  $effect(() => {
    if (tree.nodes.length) onfit?.({ width: tree.width * SCALE.home + PAD * 2, height: tree.height * SCALE.home + PAD * 2 + BAR });
  });

  // The canvas may be zoomed, which scales this view too: pointer distances
  // are in screen pixels and the tree is drawn in the window's own.
  const unscale = () => (surface && surface.clientWidth ? surface.getBoundingClientRect().width / surface.clientWidth : 1);

  function fit() {
    if (!tree.nodes.length || !box.width || !box.height) return;
    view = fitView(box, tree, PAD, BAR, SCALE.min, SCALE.fit);
    fitted = true;
  }

  $effect(() => {
    tree;
    box.width;
    box.height;
    if (fitted) fit();
  });

  // Auto-fit keeps the whole tree in sight as agents come and go, even after the person has moved the view: it
  // fits again when the tree's shape changes (an agent started, finished or was hidden), and not otherwise, so
  // what they zoomed to stays while the agents only work. The choice is kept in this browser.
  const AUTO_KEY = 'albedo.agents.autoFit';
  const rememberedAuto = () => {
    try {
      return localStorage.getItem(AUTO_KEY) !== '0';
    } catch {
      return true;
    }
  };
  let auto = $state(rememberedAuto());
  function toggleAuto() {
    auto = !auto;
    try {
      localStorage.setItem(AUTO_KEY, auto ? '1' : '0');
    } catch {
      // Not remembered, still applied.
    }
    if (auto) fit();
  }
  let shape = '';
  $effect(() => {
    const now = shapeOf(tree.nodes);
    // The first shape is the first fit's, made above.
    if (now !== shape && shape !== '' && auto) untrack(fit);
    shape = now;
  });

  function zoomAt(factor: number, point: { x: number; y: number }) {
    const k = Math.min(SCALE.max, Math.max(SCALE.min, view.k * factor));
    const ratio = k / view.k;
    view = { k, x: point.x - (point.x - view.x) * ratio, y: point.y - (point.y - view.y) * ratio };
    fitted = false;
  }

  const zoomBy = (factor: number) => zoomAt(factor, { x: box.width / 2, y: box.height / 2 });

  // A pinch over the tree zooms it and a scroll pans it; the canvas leaves
  // both to anything marked holds-wheel and zooms-itself.
  $effect(() => {
    if (!surface) return;
    const element = surface;
    const wheel = (event: WheelEvent) => {
      // The canvas took it: it is zoomed out too far to read.
      if (event.defaultPrevented) return;
      event.preventDefault();
      const scale = unscale();
      if (event.ctrlKey || event.metaKey) {
        const rect = element.getBoundingClientRect();
        zoomAt(zoomFactor(event), { x: (event.clientX - rect.left) / scale, y: (event.clientY - rect.top) / scale });
      } else {
        view = { ...view, x: view.x - pixels(event, event.deltaX) / scale, y: view.y - pixels(event, event.deltaY) / scale };
        fitted = false;
      }
    };
    element.addEventListener('wheel', wheel, { passive: false });
    return () => element.removeEventListener('wheel', wheel);
  });

  function grab(event: PointerEvent) {
    if (event.button !== 0 || (event.target as Element).closest('button')) return;
    drag = { x: event.clientX, y: event.clientY, at: { x: view.x, y: view.y } };
    (event.currentTarget as Element).setPointerCapture(event.pointerId);
  }

  function move(event: PointerEvent) {
    if (!drag) return;
    const scale = unscale();
    view = { ...view, x: drag.at.x + (event.clientX - drag.x) / scale, y: drag.at.y + (event.clientY - drag.y) / scale };
    fitted = false;
  }
</script>

<div
  class="tree nowheel holds-wheel zooms-itself"
  class:moving={drag !== null}
  bind:this={surface}
  bind:clientWidth={box.width}
  bind:clientHeight={box.height}
  role="presentation"
  onpointerdown={grab}
  onpointermove={move}
  onpointerup={() => (drag = null)}
  onpointercancel={() => (drag = null)}
>
  {#if tree.nodes.length}
    <div class="stage" style:width="{tree.width}px" style:height="{tree.height}px" style:transform="translate({view.x}px, {view.y}px) scale({view.k})">
      <svg width={tree.width} height={tree.height} aria-hidden="true">
        {#each tree.links as link (link.id)}
          <path d={link.d} class:working={working.has(link.to)} />
        {/each}
      </svg>
      {#each tree.nodes as { session, x, y, width } (session.id)}
        <button
          class="agent"
          class:working={working.has(session.id)}
          class:closed={session.closed}
          class:shown={shown.has(session.id)}
          style:left="{x}px"
          style:top="{y}px"
          style:width="{width}px"
          style:height="{CARD.height}px"
          title="{session.name || 'untitled session'} · {session.model ?? 'no model yet'}"
          onclick={() => onopen(session)}
        >
          <span class="name">{session.name || 'untitled session'}</span>
          <span class="model">{session.model ?? 'no model yet'}</span>
          <span class="state">{stateOf(session)}{#if working.has(session.id)}<LiveFace {session} />{/if}</span>
        </button>
      {/each}
    </div>
    <div class="controls">
      {#if hasInactive || hideInactive}
        <button class="toggle" aria-pressed={hideInactive} title={hideInactive ? 'show every agent again' : 'hide the agents that are not working'} onclick={toggleInactive}>
          {hideInactive ? `show inactive${hidden ? ` (${hidden})` : ''}` : 'hide inactive'}
        </button>
      {/if}
      <button aria-label="Zoom out" title="zoom out" onclick={() => zoomBy(1 / 1.25)}>−</button>
      <button aria-label="Zoom in" title="zoom in" onclick={() => zoomBy(1.25)}>+</button>
      <button class="toggle" aria-pressed={auto} title={auto ? 'stop fitting the tree again as agents come and go' : 'fit the tree again whenever agents come or go'} onclick={toggleAuto}>auto-fit</button>
      <button class="fit" aria-label="Fit the tree" title="fit the tree" onclick={fit}>fit</button>
    </div>
  {:else}
    <p class="quiet" class:error={failed}>{loaded ? 'no agents here (・_・ )' : failed ? "(｡•︿•｡) couldn't read the agents" : 'reading the agents… (・ω・)ﾉ'}</p>
  {/if}
</div>

<style>
  .tree {
    position: relative;
    flex: 1;
    min-height: 0;
    overflow: hidden;
    background: var(--well);
    cursor: grab;
    touch-action: none;
  }
  .tree.moving {
    cursor: grabbing;
  }
  .stage {
    position: absolute;
    top: 0;
    left: 0;
    transform-origin: 0 0;
  }
  svg {
    position: absolute;
    inset: 0;
    pointer-events: none;
  }
  path {
    fill: none;
    stroke: var(--faint);
    stroke-width: 1.5;
  }
  path.working {
    stroke: var(--accent);
  }
  .agent {
    position: absolute;
    display: grid;
    align-content: center;
    gap: 2px;
    padding: 0 12px;
    color: var(--text);
    font: inherit;
    text-align: left;
    background: var(--surface);
    border: 0;
    border-radius: 12px;
    cursor: pointer;
    transition: box-shadow 160ms ease;
  }
  .agent:hover {
    background-image: linear-gradient(var(--hover), var(--hover));
  }
  .agent.shown {
    box-shadow: 0 0 0 2px var(--focus-ring);
  }
  .agent.closed {
    opacity: 0.55;
  }
  /* The card lines stay at their base size: cards are measured and laid out in
     px (agentTree.ts), and the tree's own zoom is what makes them bigger. */
  .name {
    overflow: hidden;
    font-size: 12.5px;
    font-weight: 600;
    white-space: nowrap;
    text-overflow: ellipsis;
  }
  .model {
    overflow: hidden;
    color: var(--muted);
    font-family: var(--mono);
    font-size: 11.5px;
    white-space: nowrap;
    text-overflow: ellipsis;
  }
  .state {
    display: flex;
    align-items: baseline;
    gap: 8px;
    color: var(--muted);
    font-size: 11.5px;
  }
  .working .state {
    color: var(--accent);
  }
  .controls {
    position: absolute;
    right: 12px;
    bottom: 12px;
    display: flex;
    gap: 2px;
    padding: 4px;
    background: var(--surface);
    border-radius: 12px;
    box-shadow: var(--shadow);
  }
  .controls button {
    min-width: 28px;
    height: 28px;
    padding: 0 8px;
    color: var(--muted);
    font: inherit;
    font-size: calc(13px * var(--canvas-scale));
    background: none;
    border: 0;
    border-radius: 8px;
    cursor: pointer;
    transition: background-color 120ms ease, color 120ms ease;
  }
  .controls button:hover {
    color: var(--text);
    background: var(--hover);
  }
  .controls .fit,
  .controls .toggle {
    font-size: calc(12px * var(--canvas-scale));
  }
  .controls .toggle[aria-pressed='true'] {
    color: var(--accent);
  }
  .quiet {
    margin: 20px;
    color: var(--muted);
  }
  .quiet.error {
    color: var(--danger);
  }
</style>

<script lang="ts">
  import { onMount } from 'svelte';
  import { devicePixelRatio } from 'svelte/reactivity/window';
  import { listBrowsers } from '../api';
  import { BrowserClient } from '../browsers.svelte';
  import {
    letterbox,
    modifiers,
    newest,
    pagePoint,
    printable,
    startedAt,
    targetLabel,
    type BrowserHandle,
    type Bytes,
    type FrameMeta,
    type Placement,
  } from '../browser-view';
  import { ago } from '../format';

  // The agent's own browser, relayed from the session's kernel (see the
  // browser extension and the view relay it opens): the body of a browser
  // window on the canvas, and of the one that opens beside a focused chat.
  // Frames come one way and the person's pointer, keys and toolbar go the
  // other. The lock stops every command this view makes, so a page can be
  // read while the agent works in it.
  let {
    sessionId,
    browserId = null,
    locked = false,
    onbrowser,
    onlock,
  }: {
    sessionId: string;
    /** The browser this view shows; null picks the newest the session registered. */
    browserId?: string | null;
    locked?: boolean;
    onbrowser?: (id: string | null) => void;
    onlock?: (locked: boolean) => void;
  } = $props();

  /** How often the view looks for a browser while it has none to draw. */
  const LIST_EVERY = 2000;
  /** How long a size must hold before the browser is asked to draw at it. */
  const RESIZE = 150;

  let root = $state<HTMLElement>();
  let stage = $state<HTMLElement>();
  let canvas = $state<HTMLCanvasElement>();

  let browsers = $state<BrowserHandle[]>([]);
  let listed = $state(false);
  let problem = $state('');
  /** Why the browser this window showed ended, while none replaces it. */
  let ended = $state('');
  /** Counts the asks to try again, which opens a new socket for the same browser. */
  let tries = $state(0);
  let client = $state<BrowserClient | null>(null);
  let url = $state('');

  // What is on the canvas, and the bitmap for it: the last frame's bitmap is
  // kept so a resize, or a zoom of the window, draws it again at its new size
  // instead of waiting for the next frame.
  let bitmap: ImageBitmap | null = null;
  let shown: FrameMeta | null = null;
  let latest = -1;
  let clicks = { at: 0, x: 0, y: 0, count: 0 };
  let moving: PointerEvent | null = null;
  let movingFrame = 0;

  /**
   * The browser to show: the one asked for while the session still has it,
   * else the newest it registered, else none yet.
   */
  const chosen = $derived(
    browsers.length
      ? (browsers.find((browser) => browser.id === browserId)?.id ??
          newest(browsers))
      : null,
  );
  const live = $derived(client?.state === 'live');
  const target = $derived(
    client?.targets.find((tab) => tab.id === client?.active) ?? null,
  );
  const status = $derived.by(() => {
    if (!chosen) return ended ? 'closed' : listed ? '' : 'looking';
    if (client?.state === 'live') return 'live';
    if (client?.state === 'closed') return 'closed';
    if (client?.state === 'failed') return 'offline';
    return 'connecting';
  });
  const note = $derived(client?.detail || problem);

  /** Whether this window says anything: a parked board keeps its windows mounted but out of sight. */
  function onScreen(): boolean {
    if (document.hidden || !root?.isConnected) return false;
    return root.checkVisibility?.({ visibilityProperty: true }) ?? true;
  }

  /** Asks the session's daemon what browsers it has, and what each is doing. */
  async function refresh() {
    if (!onScreen()) return;
    try {
      browsers = await listBrowsers(sessionId);
      problem = '';
    } catch (error) {
      problem = String((error as Error).message ?? error);
    } finally {
      listed = true;
    }
  }

  // Which browser it shows, kept for the next reload of the page.
  $effect(() => {
    if (!listed) return;
    if (chosen !== browserId) onbrowser?.(chosen);
  });

  // Nothing to draw, or the browser went away: look for one while the window
  // is on screen, and stop asking once there is something to connect to.
  $effect(() => {
    if (chosen) return;
    let stopped = false;
    let timer: ReturnType<typeof setTimeout> | undefined;
    const again = async () => {
      if (stopped) return;
      await refresh();
      if (!stopped) timer = setTimeout(again, LIST_EVERY);
    };
    void again();
    return () => {
      stopped = true;
      clearTimeout(timer);
    };
  });

  // One socket per browser, for as long as this shows it.
  $effect(() => {
    const id = chosen;
    void tries;
    if (!id) return;
    // A socket's frames count from its own first one, so what the last one
    // left on the canvas is not something this one's frames follow.
    latest = -1;
    bitmap?.close();
    bitmap = null;
    shown = null;
    blank();
    const made = new BrowserClient(sessionId, id);
    made.onframe(paint);
    made.onclosed(() => {
      // The browser itself is gone: drop it, so the view looks for another.
      ended = made.detail || 'the browser closed';
      browsers = browsers.filter((browser) => browser.id !== id);
      void refresh();
    });
    ended = '';
    client = made;
    made.connect();
    return () => {
      made.dispose();
      if (client === made) client = null;
      // Nothing of a browser this view no longer shows stays on the canvas,
      // where the state over it would be read against a page.
      latest = -1;
      bitmap?.close();
      bitmap = null;
      shown = null;
      blank();
    };
  });

  // A live socket draws at this view's size, and asks again whenever the size
  // settles somewhere else.
  $effect(() => {
    if (!live) return;
    client?.resize(stage?.clientWidth ?? 0, stage?.clientHeight ?? 0);
  });

  // The address follows the page, but a person typing in the field keeps it.
  $effect(() => {
    const address = target?.url ?? '';
    if (address) url = address;
  });

  onMount(() => {
    const element = stage;
    const face = canvas;
    if (!element || !face) return;

    let frame = 0;
    let wait: ReturnType<typeof setTimeout> | undefined;
    const observer = new ResizeObserver(() => {
      // Repaint at the new size first; the browser is asked to draw for it
      // once the drag of an edge holds still.
      cancelAnimationFrame(frame);
      frame = requestAnimationFrame(draw);
      clearTimeout(wait);
      wait = setTimeout(
        () => client?.resize(element.clientWidth, element.clientHeight),
        RESIZE,
      );
    });
    observer.observe(element);

    // The wheel zooms and scrolls the page under the pointer, never the board
    // around the window, so its listener must be able to prevent both.
    const wheel = (event: WheelEvent) => {
      if (locked) return;
      event.preventDefault();
      event.stopPropagation();
      const at = spot(event);
      const open = client;
      if (!at || !open) return;
      open.send({
        type: 'mouse',
        event: 'wheel',
        x: at.x,
        y: at.y,
        button: 'none',
        buttons: event.buttons,
        clickCount: 0,
        modifiers: modifiers(event),
        deltaX: event.deltaX,
        deltaY: event.deltaY,
      });
    };
    face.addEventListener('wheel', wheel, { passive: false });

    return () => {
      observer.disconnect();
      cancelAnimationFrame(frame);
      clearTimeout(wait);
      face.removeEventListener('wheel', wheel);
    };
  });

  /** Where the last frame sits in the canvas, in its CSS pixels. */
  function placement(): Placement | null {
    const face = canvas;
    const page = client?.page;
    if (!face || !page) return null;
    return letterbox(page, {
      width: face.clientWidth,
      height: face.clientHeight,
    });
  }

  /** The point in the page a point on the canvas means. */
  function spot(event: { offsetX: number; offsetY: number }): {
    x: number;
    y: number;
  } | null {
    const where = placement();
    return where ? pagePoint(event.offsetX, event.offsetY, where) : null;
  }

  /** How many device pixels one CSS pixel of the canvas covers, a zoomed window included. */
  function density(face: HTMLCanvasElement): number {
    if (!face.offsetWidth) return 1;
    return face.getBoundingClientRect().width / face.offsetWidth;
  }

  /** Empties the canvas. */
  function blank() {
    const face = canvas;
    const context = face?.getContext('2d');
    if (!face || !context) return;
    context.setTransform(1, 0, 0, 1, 0, 0);
    context.clearRect(0, 0, face.width, face.height);
  }

  /** Draws the frame held, letterboxed into the canvas at the screen's density. */
  function draw() {
    const face = canvas;
    const frame = shown;
    if (!face || !frame || !bitmap) return;
    const where = placement();
    if (!where) return;
    const ratio = Math.min(
      3,
      Math.max(0.5, (devicePixelRatio.current ?? 1) * (density(face) || 1)),
    );
    const across = Math.max(1, Math.round(face.clientWidth * ratio));
    const down = Math.max(1, Math.round(face.clientHeight * ratio));
    if (face.width !== across || face.height !== down) {
      face.width = across;
      face.height = down;
    }
    const context = face.getContext('2d');
    if (!context) return;
    context.setTransform(ratio, 0, 0, ratio, 0, 0);
    context.clearRect(0, 0, face.clientWidth, face.clientHeight);
    context.drawImage(bitmap, where.left, where.top, where.width, where.height);
  }

  /** Takes one frame: draws it unless a newer one is already on its way, and says it has it. */
  function paint(meta: FrameMeta, jpeg: Bytes) {
    if (meta.seq <= latest) {
      client?.send({ type: 'ack', seq: meta.seq });
      return;
    }
    latest = meta.seq;
    createImageBitmap(new Blob([jpeg], { type: 'image/jpeg' })).then(
      (made) => {
        // A frame drawn while this one decoded has superseded it.
        if (meta.seq < latest) {
          made.close();
          client?.send({ type: 'ack', seq: meta.seq });
          return;
        }
        bitmap?.close();
        bitmap = made;
        shown = meta;
        draw();
        client?.send({ type: 'ack', seq: meta.seq });
      },
      () => client?.send({ type: 'ack', seq: meta.seq }),
    );
  }

  const BUTTONS = ['left', 'middle', 'right'] as const;

  function press(
    event: PointerEvent,
    kind: 'down' | 'up',
    count: number,
  ): void {
    const at = spot(event);
    if (!at || !client) return;
    client.send({
      type: 'mouse',
      event: kind,
      x: at.x,
      y: at.y,
      button: BUTTONS[event.button] ?? 'none',
      buttons: kind === 'up' ? 0 : event.buttons,
      clickCount: count,
      modifiers: modifiers(event),
    });
  }

  function pointerdown(event: PointerEvent) {
    if (locked) return;
    canvas?.focus({ preventScroll: true });
    const at = spot(event);
    if (!at) return;
    canvas?.setPointerCapture(event.pointerId);
    const now = event.timeStamp;
    // A second press in the same place, soon enough, is a double click; the
    // page needs each press to say how many it is part of.
    const near =
      Math.abs(at.x - clicks.x) <= 6 && Math.abs(at.y - clicks.y) <= 6;
    clicks = {
      at: now,
      x: at.x,
      y: at.y,
      count: near && now - clicks.at < 500 ? Math.min(clicks.count + 1, 3) : 1,
    };
    press(event, 'down', clicks.count);
  }

  function pointerup(event: PointerEvent) {
    if (locked) return;
    if (canvas?.hasPointerCapture(event.pointerId))
      canvas.releasePointerCapture(event.pointerId);
    press(event, 'up', Math.max(1, clicks.count));
  }

  // Movement arrives far oftener than a frame; the page reads one position per frame.
  function pointermove(event: PointerEvent) {
    if (locked) return;
    moving = event;
    if (movingFrame) return;
    movingFrame = requestAnimationFrame(() => {
      movingFrame = 0;
      const moved = moving;
      moving = null;
      if (!moved || locked) return;
      const at = spot(moved);
      const open = client;
      if (!at || !open) return;
      open.send({
        type: 'mouse',
        event: 'move',
        x: at.x,
        y: at.y,
        button: 'none',
        buttons: moved.buttons,
        clickCount: 0,
        modifiers: modifiers(moved),
      });
    });
  }

  function keydown(event: KeyboardEvent) {
    if (locked || event.metaKey || event.ctrlKey) return;
    // The page gets the key, not the board: no board shortcut, no scrolling,
    // and nothing typed into the page a second time.
    event.preventDefault();
    event.stopPropagation();
    if (event.isComposing) return;
    client?.send({
      type: 'key',
      event: 'down',
      key: event.key,
      code: event.code,
      keyCode: event.keyCode,
      text: printable(event),
      modifiers: modifiers(event),
    });
  }

  function keyup(event: KeyboardEvent) {
    if (locked || event.metaKey || event.ctrlKey) return;
    event.preventDefault();
    event.stopPropagation();
    client?.send({
      type: 'key',
      event: 'up',
      key: event.key,
      code: event.code,
      keyCode: event.keyCode,
      text: '',
      modifiers: modifiers(event),
    });
  }

  function paste(event: ClipboardEvent) {
    if (locked) return;
    const text = event.clipboardData?.getData('text') ?? '';
    if (!text) return;
    event.preventDefault();
    event.stopPropagation();
    client?.send({ type: 'text', text });
  }

  function go(event: SubmitEvent) {
    event.preventDefault();
    const wanted = url.trim();
    if (locked || !wanted) return;
    client?.send({ type: 'navigate', url: wanted });
  }

  function history(delta: -1 | 1) {
    if (!locked) client?.send({ type: 'history', delta });
  }

  function reload() {
    if (!locked) client?.send({ type: 'reload' });
  }

  function pick(event: Event) {
    const id = (event.currentTarget as HTMLSelectElement).value;
    if (id) onbrowser?.(id);
  }

  /** What the picker calls a browser: who started it, and how long ago. */
  function label(browser: BrowserHandle): string {
    const at = startedAt(browser.registered_at);
    const when = at ? ago(new Date(at).toISOString()) : '';
    const kind = browser.owned ? 'agent' : 'attached';
    return when ? `${kind} · ${when}` : kind;
  }
</script>

<div class="browser-view" class:holds-wheel={!locked} bind:this={root}>
  <header class="bar">
    <span class="nav">
      <button
        class="icon"
        aria-label="back"
        title="back"
        disabled={locked}
        onclick={() => history(-1)}
      >
        <svg viewBox="0 0 16 16" width="14" height="14" aria-hidden="true"
          ><path
            d="M10 3 5 8l5 5"
            fill="none"
            stroke="currentColor"
            stroke-width="1.5"
            stroke-linecap="round"
            stroke-linejoin="round"
          /></svg
        >
      </button>
      <button
        class="icon"
        aria-label="forward"
        title="forward"
        disabled={locked}
        onclick={() => history(1)}
      >
        <svg viewBox="0 0 16 16" width="14" height="14" aria-hidden="true"
          ><path
            d="M6 3l5 5-5 5"
            fill="none"
            stroke="currentColor"
            stroke-width="1.5"
            stroke-linecap="round"
            stroke-linejoin="round"
          /></svg
        >
      </button>
      <button
        class="icon"
        aria-label="reload"
        title="reload the page"
        disabled={locked}
        onclick={reload}
      >
        <svg viewBox="0 0 16 16" width="14" height="14" aria-hidden="true"
          ><path
            d="M13 8a5 5 0 1 1-1.6-3.7M13 2.5V5h-2.5"
            fill="none"
            stroke="currentColor"
            stroke-width="1.4"
            stroke-linecap="round"
            stroke-linejoin="round"
          /></svg
        >
      </button>
    </span>

    <form class="address" onsubmit={go}>
      <input
        bind:value={url}
        readonly={locked}
        spellcheck="false"
        autocomplete="off"
        aria-label="the browser's address"
        placeholder="https://"
        title={locked ? 'locked: this view sends nothing' : url}
      />
    </form>

    {#if browsers.length > 1}
      <select
        class="pick"
        aria-label="which browser"
        title="which browser"
        value={chosen ?? ''}
        onchange={pick}
      >
        {#each browsers as browser (browser.id)}
          <option value={browser.id}>{label(browser)}</option>
        {/each}
      </select>
    {/if}

    {#if (client?.targets.length ?? 0) > 1}
      <select
        class="pick tabs"
        aria-label="which tab"
        title="which tab"
        value={client?.active ?? ''}
        disabled={locked}
        onchange={(event) => {
          const id = (event.currentTarget as HTMLSelectElement).value;
          if (id && !locked) client?.send({ type: 'target', id });
        }}
      >
        {#each client?.targets ?? [] as tab (tab.id)}
          <option value={tab.id}>{targetLabel(tab)}</option>
        {/each}
      </select>
    {/if}

    {#if status}
      <span class="state" class:live data-state={status} title={note || status}
        >{status}</span
      >
    {/if}

    <button
      class="lock"
      class:on={locked}
      aria-pressed={locked}
      aria-label={locked
        ? 'unlock: let this view drive the browser'
        : 'lock: stop sending input to the browser'}
      title={locked
        ? 'locked: clicks and keys stay in this view'
        : 'lock: read along without touching the page'}
      onclick={() => onlock?.(!locked)}
    >
      <svg viewBox="0 0 16 16" width="14" height="14" aria-hidden="true">
        <rect
          x="3.5"
          y="7.5"
          width="9"
          height="6"
          rx="1.4"
          fill="none"
          stroke="currentColor"
          stroke-width="1.4"
        />
        {#if locked}
          <path
            d="M5.75 7.5V5.5a2.25 2.25 0 0 1 4.5 0v2"
            fill="none"
            stroke="currentColor"
            stroke-width="1.4"
            stroke-linecap="round"
          />
        {:else}
          <path
            d="M5.75 7.5V5.5a2.25 2.25 0 0 1 4.4-.65"
            fill="none"
            stroke="currentColor"
            stroke-width="1.4"
            stroke-linecap="round"
          />
        {/if}
      </svg>
    </button>
  </header>

  <div class="stage" bind:this={stage}>
    <canvas
      bind:this={canvas}
      tabindex={locked ? -1 : 0}
      aria-label="the agent's browser"
      class:framed={live}
      onpointerdown={pointerdown}
      onpointermove={pointermove}
      onpointerup={pointerup}
      onpointercancel={pointerup}
      onkeydown={keydown}
      onkeyup={keyup}
      onpaste={paste}
      oncontextmenu={(event) => event.preventDefault()}
    ></canvas>

    {#if !chosen}
      <div class="empty">
        {#if listed}
          {#if ended}<p>(・_・;) {ended}</p>{/if}
          <p>no browser</p>
          {#if problem}<small>{problem}</small>{/if}
        {:else}
          <p>(・ω・)ﾉ looking for a browser…</p>
        {/if}
      </div>
    {:else if !live}
      <div class="empty">
        <p>
          {#if client?.state === 'closed'}
            (・_・;) the browser closed
          {:else if client?.state === 'failed'}
            (・_・;) the browser is not reachable
          {:else}
            (・ω・)ﾉ connecting to the browser…
          {/if}
        </p>
        {#if note}<small>{note}</small>{/if}
        {#if client?.state !== 'connecting'}
          <button
            class="again"
            onclick={() => {
              tries += 1;
              void refresh();
            }}>look again</button
          >
        {/if}
      </div>
    {/if}
  </div>
</div>

<style>
  .browser-view {
    container-type: inline-size;
    display: flex;
    flex: 1;
    flex-direction: column;
    min-height: 0;
    width: 100%;
    height: 100%;
    background: var(--well);
    overflow: hidden;
  }

  .bar {
    display: flex;
    flex: none;
    align-items: center;
    gap: 6px;
    height: 34px;
    padding: 0 8px;
    background: var(--title-bar);
    border-bottom: 1px solid color-mix(in oklab, var(--border) 45%, transparent);
    font-size: calc(var(--type-sm) * var(--canvas-scale));
    color: var(--muted);
    user-select: none;
  }

  .nav {
    display: flex;
    flex: none;
    align-items: center;
    gap: 2px;
  }

  .icon {
    display: inline-flex;
    align-items: center;
    height: 24px;
    padding: 0 5px;
    color: var(--muted);
    background: none;
    border: 0;
    border-radius: 6px;
    cursor: pointer;
    transition:
      background-color 120ms ease,
      color 120ms ease;
  }

  .icon:hover:not(:disabled) {
    color: var(--text);
    background: var(--hover);
  }

  .icon:disabled {
    opacity: 0.4;
    cursor: default;
  }

  .address {
    display: flex;
    flex: 1 1 auto;
    min-width: 0;
  }

  .address input {
    width: 100%;
    min-width: 0;
    height: 22px;
    padding: 0 8px;
    font-family: var(--mono);
    font-size: calc(var(--type-xs) * var(--canvas-scale));
    color: var(--text);
    background: var(--well);
    border: 1px solid transparent;
    border-radius: 6px;
    outline: none;
  }

  .address input:focus {
    border-color: color-mix(in oklab, var(--accent) 55%, transparent);
  }

  .address input:read-only {
    color: var(--muted);
    cursor: default;
  }

  .pick {
    flex: 0 1 auto;
    min-width: 0;
    max-width: 160px;
    height: 22px;
    padding: 0 20px 0 8px;
    overflow: hidden;
    font: inherit;
    font-size: calc(var(--type-xs) * var(--canvas-scale));
    color: var(--muted);
    white-space: nowrap;
    text-overflow: ellipsis;
    /* The native arrow sits over the text instead of beside it, so the
       select draws its own chevron in the padding it leaves. */
    appearance: none;
    background-color: var(--well);
    background-image:
      linear-gradient(45deg, transparent 50%, currentColor 50%),
      linear-gradient(135deg, currentColor 50%, transparent 50%);
    background-position:
      right 11px center,
      right 7px center;
    background-size: 4px 4px;
    background-repeat: no-repeat;
    border: 1px solid transparent;
    border-radius: 6px;
    /* The open list follows the page's light or dark theme. */
    color-scheme: light dark;
    cursor: pointer;
  }
  .pick:hover:not(:disabled) {
    color: var(--text);
  }
  .pick:disabled {
    cursor: default;
    opacity: 0.6;
  }

  .state {
    flex: none;
    font-size: calc(var(--type-xs) * var(--canvas-scale));
    font-variant-numeric: tabular-nums;
    opacity: 0.75;
  }

  .state.live {
    color: var(--added);
  }

  .lock {
    display: inline-flex;
    flex: none;
    align-items: center;
    height: 24px;
    padding: 0 5px;
    color: var(--muted);
    background: none;
    border: 1px solid transparent;
    border-radius: 6px;
    cursor: pointer;
    transition:
      background-color 120ms ease,
      color 120ms ease;
  }

  .lock:hover {
    color: var(--text);
    background: var(--hover);
  }

  .lock.on {
    color: var(--accent);
    background: color-mix(in oklab, var(--accent) 12%, transparent);
    border-color: color-mix(in oklab, var(--accent) 45%, transparent);
  }

  .stage {
    position: relative;
    display: grid;
    /* Fixed tracks: a canvas's pixel size is its intrinsic size, so an auto
       track would grow with every draw at the screen's density. */
    grid-template: minmax(0, 1fr) / minmax(0, 1fr);
    flex: 1;
    min-height: 0;
    background: var(--well);
    overflow: hidden;
  }

  canvas {
    display: block;
    width: 100%;
    height: 100%;
    cursor: default;
    outline: none;
  }

  .stage canvas:focus-visible {
    outline: 2px solid var(--accent);
    outline-offset: -2px;
  }

  /* A picture with nothing to show yet: the state sits over it. */
  .empty {
    position: absolute;
    inset: 0;
    display: flex;
    align-items: center;
    justify-content: center;
    flex-direction: column;
    gap: 8px;
    padding: 24px;
    font-size: calc(var(--type-md) * var(--canvas-scale));
    color: var(--muted);
    text-align: center;
    pointer-events: none;
  }

  .empty p {
    max-width: 40ch;
    margin: 0;
    line-height: 1.5;
  }

  .empty small {
    max-width: 46ch;
    font-size: calc(var(--type-sm) * var(--canvas-scale));
    color: var(--faint);
  }

  .empty .again {
    height: 24px;
    padding: 0 10px;
    font: inherit;
    font-size: calc(var(--type-sm) * var(--canvas-scale));
    color: var(--surface);
    background: var(--accent);
    border: 0;
    border-radius: 6px;
    cursor: pointer;
    pointer-events: auto;
  }

  /* A narrow window (a phone, or a window dragged small) keeps the address and
     the lock, and lets the status go. */
  @container (max-width: 380px) {
    .state {
      display: none;
    }
  }
</style>

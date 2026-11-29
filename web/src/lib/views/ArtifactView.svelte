<script lang="ts">
  import { untrack } from 'svelte';
  import { devicePixelRatio } from 'svelte/reactivity/window';
  import { frameUrl } from '../api';
  import {
    FRAME_SHELL,
    frameRequest,
    frameRoot,
    serveFrame,
  } from '../artifact-frame';
  import { paired } from '../mode';
  import { artifacts, PageHost, pageHosts } from '../artifacts.svelte';
  import { boards } from '../boards.svelte';
  import { prefs } from '../prefs.svelte';
  import { tying } from '../tie.svelte';

  // One version of an artifact's page, live: the body of an artifact window
  // on the canvas and of the artifact that opens inside a chat on a phone.
  // The page runs sandboxed in a frame of its own (robot-docs/artifacts.md);
  // this answers its bridge, holds what the loop guard holds, and shows what
  // broke in it. `version` pins one version; null follows the newest, which
  // `latest` says is at least that. `windowId` is the canvas window it
  // fills, which notes tie into. `fill` is off the canvas at full size: the
  // full-screen chat's panel.
  let {
    windowId,
    artifactId,
    sessionId,
    latest = 0,
    version = null,
    reloads = 0,
    inline = false,
    fill = false,
    onfailures,
  }: {
    windowId?: string;
    artifactId: string;
    sessionId: string;
    latest?: number;
    version?: number | null;
    /** Counts the reader's reloads; each one loads the page again. */
    reloads?: number;
    inline?: boolean;
    fill?: boolean;
    onfailures?: (failures: string[]) => void;
  } = $props();

  /** How far, as a share, the page's zoom may lag the canvas's mid-zoom. */
  const DRIFT = 0.1;
  /** How long the canvas holds still before the page takes its zoom exactly. */
  const SETTLE = 40;

  let frame = $state<HTMLIFrameElement>();
  let loaded = $state(false);
  let asked = $state(false);

  const detail = $derived(artifacts.get(artifactId));
  const problem = $derived(artifacts.problem(artifactId));
  const shown = $derived(version ?? detail?.version ?? null);
  const entry = $derived(
    detail?.history.find((item) => item.version === shown)?.entry ??
      detail?.entry ??
      'index.html',
  );
  const url = $derived(detail && shown ? frameUrl(detail, shown, entry) : null);
  // A paired browser has no /frame/ route to load. It frames a static
  // document instead and hands it the artifact's files as it asks for them.
  /** Another page of the artifact the reader followed a link to. */
  let followed = $state<string | null>(null);
  const page = $derived(followed ?? url);
  const root = $derived(detail ? frameRoot(detail) : null);
  /**
   * The frame now mounted: the one-use token its document must show to be
   * served, and how to stop serving it. The frame keeps its window when it
   * navigates, so only the document this view loaded there, which carries
   * the token in its address, is answered.
   */
  type Mount = { token: string | null; stop?: () => void };
  let mounted: Mount | null = null;

  /** Loads the static document into a frame made for a new page or reload. */
  function loadShell(node: HTMLIFrameElement) {
    const bytes = crypto.getRandomValues(new Uint8Array(16));
    const mount: Mount = {
      token: Array.from(bytes, (byte) =>
        byte.toString(16).padStart(2, '0'),
      ).join(''),
    };
    mounted = mount;
    node.src = `${FRAME_SHELL}#${mount.token}`;
    // The frame is gone: its reads stop.
    return () => {
      mount.token = null;
      mount.stop?.();
      if (mounted === mount) mounted = null;
    };
  }

  function serve(event: MessageEvent) {
    const message = event.data as {
      type?: unknown;
      path?: unknown;
      token?: unknown;
    } | null;
    if (!root || !page) return;
    if (message?.type === 'albedo-artifact-ready') {
      // The document made the channel and sent one end with its token.
      const port = event.ports[0];
      const mount = mounted;
      if (!mount?.token || message.token !== mount.token || !port) return;
      mount.token = null;
      mount.stop?.();
      mount.stop = serveFrame(port, root);
      port.postMessage({ type: 'albedo-artifact', page });
      started();
    } else if (
      message?.type === 'albedo-artifact-open' &&
      frameRequest(root, 'GET', message.path)
    ) {
      followed = message.path as string;
    }
  }
  // The page's messages go to the session that made it, while it lives.
  const session = $derived(
    detail ? (detail.session_deleted ? null : detail.session_id) : sessionId,
  );

  const host = new PageHost(
    () => frame,
    () => ({
      title: detail?.title ?? 'artifact',
      version: shown ?? 1,
      session,
      theme: prefs.resolved,
    }),
  );

  $effect(() => {
    artifacts.want(artifactId, latest);
  });

  $effect(() => {
    onfailures?.(host.failures);
  });

  $effect(() => {
    if (!windowId) return;
    pageHosts.set(windowId, host);
    return () => {
      if (pageHosts.get(windowId) === host) pageHosts.delete(windowId);
    };
  });

  $effect(() => {
    const receive = (event: MessageEvent) => {
      if (paired && frame && event.source === frame.contentWindow) serve(event);
      host.receive(event);
    };
    window.addEventListener('message', receive);
    return () => {
      window.removeEventListener('message', receive);
      mounted?.stop?.();
    };
  });

  // The page follows the client's colours: when the theme or palette changes,
  // after the client's own variables have.
  $effect(() => {
    prefs.resolved;
    JSON.stringify(prefs.palettes[prefs.resolved]);
    JSON.stringify(prefs.fonts);
    const frameId = requestAnimationFrame(() =>
      host.notify('ui/notifications/host-context-changed', host.context()),
    );
    return () => cancelAnimationFrame(frameId);
  });

  // A new version, or a reload, is a new page to wait for.
  $effect(() => {
    url;
    followed = null;
    if (reloads) artifacts.read(artifactId);
    loaded = false;
    asked = false;
  });

  function started() {
    loaded = true;
    host.reset();
  }

  /** Asks the agent to look at what failed, with the page's own words. */
  async function askToFix() {
    if (!session || !detail || !shown) return;
    asked = true;
    const list = host.failures.map((failure) => `- ${failure}`).join('\n');
    await host
      .say(
        `The page failed:\n${list}\n\nartifacts.errors("${detail.id}") has the details.`,
      )
      .catch(() => (asked = false));
  }

  // Too small to use, the canvas is being moved, or a note's tie is drawn
  // over it: the page lets the pointer through, so the drag carries on over
  // it (the tie asks the page what it is over instead).
  /** The zoom of the canvas the window is on, 1 in a tile. */
  const canvasZoom = () =>
    (windowId ? boards.board?.zoomOf(windowId) : boards.board?.viewport.zoom) ??
    1;
  // Give dense screens more room without making tiny pages interactive:
  // 60% at 1x, 45% at 2x, 40% at 3x, approaching a 30% floor.
  // Clamp the ratio so browser zoom below 100% never raises the old cutoff.
  const readable = $derived(
    0.3 + 0.3 / Math.max(1, devicePixelRatio.current ?? 1),
  );
  const resting = $derived(
    (canvasZoom() < readable && !inline && !fill) || !!tying.note,
  );
  const height = $derived(
    inline && host.height
      ? Math.min(Math.max(host.height, 160), window.innerHeight * 0.7)
      : null,
  );

  // On the canvas the page is zoomed, not scaled: the frame takes the
  // canvas's zoom as CSS zoom, which draws the page at that resolution, and
  // undoes the canvas's scale, so no scaled picture of it reaches the
  // screen. Chrome draws a scaled frame from another process blurry while
  // it scrolls. Each zoom change draws the page again, so mid-zoom the
  // frame catches up only once it is a tenth off, and settles on the
  // canvas's zoom once that holds still; until then the page is scaled.
  const zoom = $derived(fill ? 1 : canvasZoom());
  // svelte-ignore state_referenced_locally
  let drawn = $state(fill ? 1 : canvasZoom());
  let across = $state(0);
  let down = $state(0);
  $effect(() => {
    const next = zoom;
    if (Math.abs(next / untrack(() => drawn) - 1) > DRIFT) drawn = next;
    const timer = setTimeout(() => (drawn = next), SETTLE);
    return () => clearTimeout(timer);
  });
</script>

<div class="artifact" class:inline>
  {#if page}
    <div class="page" bind:clientWidth={across} bind:clientHeight={down}>
      {#key `${page}#${reloads}`}
        <iframe
          bind:this={frame}
          src={paired ? undefined : page}
          {@attach paired ? loadShell : undefined}
          title={detail?.title}
          sandbox="allow-scripts allow-forms allow-popups allow-popups-to-escape-sandbox allow-modals allow-downloads allow-pointer-lock"
          allow="fullscreen; clipboard-write"
          referrerpolicy="no-referrer"
          class:resting
          class:loaded
          class:zoomed={!inline}
          style:width={inline ? null : `${across}px`}
          style:height={inline ? (height ? `${height}px` : null) : `${down}px`}
          style:zoom={inline ? null : drawn}
          style:transform={inline ? null : `scale(${1 / drawn})`}
          onload={paired ? undefined : started}
        ></iframe>
      {/key}
    </div>
    {#if !loaded}<p class="state">
        <span aria-hidden="true">(・ω・)ﾉ</span> opening the page…
      </p>{/if}
  {:else if problem}
    <p class="state"><span aria-hidden="true">(・_・;)</span> {problem}</p>
  {:else}
    <p class="state">
      <span aria-hidden="true">(・ω・)ﾉ</span> opening the page…
    </p>
  {/if}

  {#if host.failures.length}
    <aside class="failures" aria-live="polite">
      <span class="what" title={host.failures.join('\n')}>
        {host.failures.at(-1)}{#if host.failures.length > 1}<span class="more">
            and {host.failures.length - 1} more</span
          >{/if}
      </span>
      {#if session}<button onclick={askToFix} disabled={asked}
          >{asked ? 'asked' : 'ask albedo to fix it'}</button
        >{/if}
    </aside>
  {/if}

  {#if host.held.length}
    <aside class="held" aria-live="polite">
      <span class="what" title={host.held.join('\n\n')}>
        this page wants to send {host.held.length === 1
          ? 'a message'
          : `${host.held.length} messages`} by itself
      </span>
      <button class="quiet" onclick={() => host.discard()}>discard</button>
      <button onclick={() => host.release()}
        >send {host.held.length === 1 ? 'it' : 'them'}</button
      >
    </aside>
  {/if}
</div>

<style>
  .artifact {
    position: relative;
    display: flex;
    flex: 1;
    flex-direction: column;
    min-height: 0;
    background: var(--well);
  }
  iframe {
    flex: 1;
    width: 100%;
    min-height: 0;
    border: 0;
    background: var(--surface);
    opacity: 0;
    transition: opacity 160ms ease;
  }
  iframe.loaded {
    opacity: 1;
  }
  .page {
    position: relative;
    display: flex;
    flex: 1;
    flex-direction: column;
    min-height: 0;
  }
  .inline .page {
    flex: none;
  }
  .inline iframe {
    flex: none;
    height: 320px;
  }
  iframe.zoomed {
    position: absolute;
    top: 0;
    left: 0;
    flex: none;
    transform-origin: 0 0;
  }
  iframe.resting,
  :global(.canvas:is(.hand, .panning, .carrying, .alt, .resizing)) iframe,
  :global(.svelte-flow:has(.svelte-flow__node.dragging)) iframe {
    /* D3 listens in the parent window: an iframe must not swallow a resize's
       mousemove or mouseup, even when it belongs to a different window. */
    pointer-events: none;
  }
  .state {
    position: absolute;
    inset: 0;
    display: grid;
    place-content: center;
    margin: 0;
    color: var(--muted);
    font-size: calc(var(--type-md) * var(--canvas-scale));
    pointer-events: none;
  }
  aside {
    display: flex;
    flex: none;
    align-items: center;
    gap: 8px;
    min-height: 40px;
    padding: 4px 8px 4px 16px;
    font-size: calc(var(--type-sm) * var(--canvas-scale));
    background: var(--title-bar);
  }
  .what {
    flex: 1;
    min-width: 0;
    overflow: hidden;
    color: var(--muted);
    white-space: nowrap;
    text-overflow: ellipsis;
  }
  .failures .what {
    color: var(--danger);
  }
  .more {
    color: var(--muted);
  }
  aside button {
    flex: none;
    height: 26px;
    padding: 0 12px;
    color: var(--surface);
    font: inherit;
    background: var(--accent);
    border: 0;
    border-radius: 8px;
    cursor: pointer;
    transition:
      transform 120ms ease-out,
      opacity 120ms ease;
  }
  aside button:active {
    transform: scale(0.97);
  }
  aside button:disabled {
    opacity: 0.5;
    cursor: default;
  }
  aside button.quiet {
    color: var(--muted);
    background: none;
  }
  aside button.quiet:hover {
    color: var(--text);
    background: var(--hover);
  }
</style>

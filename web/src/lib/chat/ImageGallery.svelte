<script lang="ts">
  import { onDestroy, tick, type Snippet } from 'svelte';
  import {
    DOUBLE_TAP_MS,
    LightboxEngine,
    type LightboxState,
    type Size,
  } from './lightbox';

  let {
    pictures,
    label = 'Image',
    children,
  }: {
    pictures: { src: string; width?: number; height?: number }[];
    label?: string;
    children: Snippet<[(event: MouseEvent, index: number) => void]>;
  } = $props();

  /** Controls and menus that take their own presses instead of gestures. */
  const PASSTHROUGH = 'button, a, [role="menu"]';
  /** How far a press may wander and still count as a tap. */
  const TAP_SLOP = 6;
  const CLOSE_MS = 200;
  /** Past this many images the pager shows a count instead of dots. */
  const MAX_DOTS = 12;

  let open = $state(false);
  let closing = $state(false);
  let view = $state<LightboxState>();
  let chrome = $state(true);
  let menu = $state(false);
  let notice = $state('');
  let loads = $state<('loading' | 'loaded' | 'failed')[]>([]);
  let dialog = $state<HTMLDialogElement>();
  let viewport = $state<HTMLDivElement>();
  let engine: LightboxEngine | undefined;
  let trigger: HTMLElement | undefined;
  let natural: (Size | undefined)[] = [];
  let size: Size = { width: 0, height: 0 };
  let toggleTimer: ReturnType<typeof setTimeout> | undefined;
  let noticeTimer: ReturnType<typeof setTimeout> | undefined;
  let closeTimer: ReturnType<typeof setTimeout> | undefined;

  const index = $derived(view?.index ?? 0);
  const picture = $derived(pictures[index]);
  const canShare = typeof navigator !== 'undefined' && 'share' in navigator;
  const still = () => matchMedia('(prefers-reduced-motion: reduce)').matches;

  async function show(event: MouseEvent, at: number) {
    if (
      event.button ||
      event.metaKey ||
      event.ctrlKey ||
      event.shiftKey ||
      event.altKey
    )
      return;
    event.preventDefault();
    event.stopPropagation();
    if (open) return;
    trigger = event.currentTarget as HTMLElement;
    natural = pictures.map(({ width, height }) =>
      width && height ? { width, height } : undefined,
    );
    loads = pictures.map(() => 'loading');
    chrome = true;
    menu = false;
    engine = new LightboxEngine(at, close);
    engine.subscribe((state) => (view = state));
    open = true;
    await tick();
    dialog?.showModal();
    viewport?.focus({ preventScroll: true });
  }

  /** Fades the viewer out, then closes it and hands focus back to the preview. */
  function close() {
    if (!open || closing) return;
    closing = true;
    menu = false;
    closeTimer = setTimeout(finish, still() ? 0 : CLOSE_MS);
  }

  function finish() {
    clearTimeout(closeTimer);
    clearTimeout(toggleTimer);
    toggleTimer = undefined;
    dialog?.close();
    engine?.destroy();
    engine = undefined;
    view = undefined;
    open = closing = false;
    trigger?.focus({ preventScroll: true });
    trigger = undefined;
  }

  onDestroy(() => {
    clearTimeout(noticeTimer);
    if (open) finish();
  });

  function sync() {
    engine?.setGeometry(size, natural);
  }

  function loaded(at: number, image: HTMLImageElement) {
    natural[at] = { width: image.naturalWidth, height: image.naturalHeight };
    loads[at] = 'loaded';
    sync();
  }

  function page(delta: number) {
    engine?.goTo(index + delta, !still());
  }

  function say(text: string) {
    notice = text;
    clearTimeout(noticeTimer);
    noticeTimer = setTimeout(() => (notice = ''), 2000);
  }

  async function share() {
    menu = false;
    const url = new URL(picture.src, location.href).href;
    if (canShare) {
      // A cancelled share sheet rejects; there is nothing to report.
      await navigator.share({ url }).catch(() => {});
      return;
    }
    try {
      await navigator.clipboard.writeText(url);
      say('Link copied');
    } catch {
      say('Could not copy the link');
    }
  }

  async function download() {
    menu = false;
    try {
      const response = await fetch(picture.src);
      if (!response.ok) throw new Error(response.statusText);
      const blob = await response.blob();
      const url = URL.createObjectURL(blob);
      const link = document.createElement('a');
      const extension = blob.type.split('/')[1]?.split('+')[0] || 'png';
      link.href = url;
      link.download = `${label.toLowerCase().replaceAll(' ', '-')}-${index + 1}.${extension}`;
      link.click();
      setTimeout(() => URL.revokeObjectURL(url), 1000);
      say('Image saved');
    } catch {
      say('Could not save the image');
    }
  }

  // Pointer input, following the gesture surface of @oomfware/lightbox.
  let press:
    { onImage: boolean; pointerType: string; x: number; y: number } | undefined;
  const pressed = new Set<number>();
  let multiTouch = false;
  let origin = { left: 0, top: 0 };

  function local(event: PointerEvent): [number, number] {
    return [event.clientX - origin.left, event.clientY - origin.top];
  }

  function pointerDown(event: PointerEvent) {
    const target = event.target as Element;
    if (target.closest(PASSTHROUGH)) {
      press = undefined;
      return;
    }
    if (menu) {
      menu = false;
      press = undefined;
      return;
    }
    pressed.add(event.pointerId);
    if (pressed.size > 1) {
      multiTouch = true;
      press = undefined;
    } else
      press = {
        onImage: !!target.closest('img'),
        pointerType: event.pointerType,
        x: event.clientX,
        y: event.clientY,
      };
    try {
      viewport?.setPointerCapture(event.pointerId);
    } catch {
      // A pointer that already went away cannot be captured; track it uncaptured.
    }
    origin = viewport!.getBoundingClientRect();
    engine?.pointerDown(event.pointerId, ...local(event));
  }

  function pointerMove(event: PointerEvent) {
    // A mouse released outside the window never sends its pointerup.
    if (
      event.pointerType === 'mouse' &&
      event.buttons === 0 &&
      pressed.has(event.pointerId)
    ) {
      releaseAll();
      return;
    }
    engine?.pointerMove(event.pointerId, ...local(event));
  }

  function pointerUp(event: PointerEvent) {
    if (!engine || !view) return;
    const before = view;
    const wasMulti = multiTouch;
    engine.pointerUp(event.pointerId, ...local(event));
    pressed.delete(event.pointerId);
    if (pressed.size === 0) multiTouch = false;
    const tap = press;
    press = undefined;
    if (!tap || before.moved || wasMulti) return;
    if (Math.hypot(event.clientX - tap.x, event.clientY - tap.y) > TAP_SLOP)
      return;
    if (tap.pointerType !== 'touch' && !tap.onImage) {
      if (!before.zoomed) close();
      return;
    }
    // The first tap of a double tap zooms; only a lone tap toggles the controls.
    if (toggleTimer !== undefined) {
      clearTimeout(toggleTimer);
      toggleTimer = undefined;
      return;
    }
    toggleTimer = setTimeout(() => {
      toggleTimer = undefined;
      chrome = !chrome;
    }, DOUBLE_TAP_MS);
  }

  function pointerCancel(event: PointerEvent) {
    press = undefined;
    pressed.delete(event.pointerId);
    if (pressed.size === 0) multiTouch = false;
    engine?.pointerUp(event.pointerId);
  }

  function releaseAll() {
    for (const id of pressed)
      if (viewport?.hasPointerCapture(id)) viewport.releasePointerCapture(id);
    pressed.clear();
    multiTouch = false;
    press = undefined;
    engine?.release();
  }

  /** Measures the viewport and takes over its wheel and touch scrolling. */
  function surface(node: HTMLDivElement) {
    const observer = new ResizeObserver(([entry]) => {
      size = {
        width: entry.contentRect.width,
        height: entry.contentRect.height,
      };
      sync();
    });
    observer.observe(node);
    // A trackpad pinch arrives as a wheel with ctrlKey.
    const wheel = (event: WheelEvent) => {
      if (!event.ctrlKey) return;
      event.preventDefault();
      const box = node.getBoundingClientRect();
      engine?.wheel(
        event.clientX - box.left,
        event.clientY - box.top,
        event.deltaY,
      );
    };
    const touchMove = (event: TouchEvent) => {
      if (event.cancelable && !(event.target as Element).closest(PASSTHROUGH))
        event.preventDefault();
    };
    node.addEventListener('wheel', wheel, { passive: false });
    node.addEventListener('touchmove', touchMove, { passive: false });
    return () => {
      observer.disconnect();
      node.removeEventListener('wheel', wheel);
      node.removeEventListener('touchmove', touchMove);
    };
  }
</script>

{@render children(show)}
{#if open && view}
  <dialog
    bind:this={dialog}
    {@attach (node) => {
      // Canvas chats have CSS zoom; top-layer dialogs still inherit it.
      document.body.append(node);
      return () => node.remove();
    }}
    class="nowheel holds-wheel"
    class:closing
    aria-label="Image viewer"
    oncancel={(event) => {
      event.preventDefault();
      if (menu) menu = false;
      else close();
    }}
    onkeydown={(event) => {
      const inMenu = (event.target as Element).closest('[role="menu"]');
      if (!inMenu && event.key === 'ArrowLeft') page(-1);
      if (!inMenu && event.key === 'ArrowRight') page(1);
      event.stopPropagation();
    }}
    onfocusout={(event) => {
      // Keep the arrow keys working when a hidden or removed control drops focus.
      if (event.relatedTarget === null && document.hasFocus())
        viewport?.focus({ preventScroll: true });
    }}
  >
    <div class="scrim" style:opacity={view.backdropOpacity}></div>
    <!-- svelte-ignore a11y_no_static_element_interactions (pointer gestures; the keyboard pages from the dialog) -->
    <div
      class="viewport"
      tabindex="-1"
      bind:this={viewport}
      {@attach surface}
      class:zoomed={view.zoomed}
      class:dragging={view.dragging}
      onpointerdown={pointerDown}
      onpointermove={pointerMove}
      onpointerup={pointerUp}
      onpointercancel={pointerCancel}
      oncontextmenu={releaseAll}
    >
      <ul
        class="track"
        aria-roledescription="carousel"
        style:transform="translate3d({view.trackX}px, 0, 0)"
      >
        {#each pictures as item, at (at)}
          {@const fit = view.fitted[at]}
          {@const t = view.transforms[at]}
          <li
            aria-hidden={at !== index}
            style:transform={at === index
              ? `translate3d(0, ${view.dismissY}px, 0)`
              : undefined}
          >
            <img
              src={item.src}
              alt="{label} {at + 1}"
              draggable="false"
              style:width="{fit?.width ?? 0}px"
              style:height="{fit?.height ?? 0}px"
              style:transform={t
                ? `translate3d(${t.x}px, ${t.y}px, 0) scale(${t.scale})`
                : undefined}
              onload={(event) =>
                loaded(at, event.currentTarget as HTMLImageElement)}
              onerror={() => (loads[at] = 'failed')}
            />
            {#if loads[at] === 'loading'}
              <span class="spinner" role="status" aria-label="Loading image"
              ></span>
            {:else if loads[at] === 'failed'}
              <p role="status">Image unavailable. Try opening the original.</p>
            {/if}
          </li>
        {/each}
      </ul>
      <div class="chrome" class:hidden={!chrome}>
        <button
          type="button"
          class="nav left"
          aria-label="Previous image"
          tabindex="-1"
          disabled={index === 0}
          onclick={() => page(-1)}
        >
          <svg viewBox="0 0 24 24" aria-hidden="true"
            ><path d="M19 12H5m0 0 6-6m-6 6 6 6" /></svg
          >
        </button>
        <button
          type="button"
          class="nav right"
          aria-label="Next image"
          tabindex="-1"
          disabled={index === pictures.length - 1}
          onclick={() => page(1)}
        >
          <svg viewBox="0 0 24 24" aria-hidden="true"
            ><path d="M5 12h14m0 0-6-6m6 6-6 6" /></svg
          >
        </button>
        <div class="corner left">
          <button
            type="button"
            class="circle"
            aria-label="Image options"
            aria-haspopup="menu"
            aria-expanded={menu}
            onclick={() => (menu = !menu)}
          >
            <svg viewBox="0 0 24 24" aria-hidden="true"
              ><circle cx="12" cy="5.5" r="1.4" /><circle
                cx="12"
                cy="12"
                r="1.4"
              /><circle cx="12" cy="18.5" r="1.4" /></svg
            >
          </button>
          {#if menu}
            <!-- svelte-ignore a11y_click_events_have_key_events, a11y_no_noninteractive_element_interactions (the entries are buttons and a link) -->
            <div
              class="menu"
              role="menu"
              tabindex="-1"
              aria-label="Image options"
              {@attach (node) => {
                node.querySelector<HTMLElement>('[role="menuitem"]')?.focus();
              }}
              onkeydown={(event) => {
                if (event.key !== 'ArrowDown' && event.key !== 'ArrowUp')
                  return;
                event.preventDefault();
                const items = [
                  ...event.currentTarget.querySelectorAll<HTMLElement>(
                    '[role="menuitem"]',
                  ),
                ];
                const at = items.indexOf(document.activeElement as HTMLElement);
                const step = event.key === 'ArrowDown' ? 1 : -1;
                items[(at + step + items.length) % items.length]?.focus();
              }}
            >
              <a
                role="menuitem"
                href={picture.src}
                target="_blank"
                rel="noopener noreferrer"
                onclick={() => (menu = false)}
                >Open original<svg viewBox="0 0 24 24" aria-hidden="true"
                  ><path
                    d="M14 4h6v6m0-6-9 9M18 14v5a1 1 0 0 1-1 1H5a1 1 0 0 1-1-1V7a1 1 0 0 1 1-1h5"
                  /></svg
                ></a
              >
              <button type="button" role="menuitem" onclick={share}
                >{canShare ? 'Share image' : 'Copy image link'}<svg
                  viewBox="0 0 24 24"
                  aria-hidden="true"
                  ><path
                    d="M12 15V4m0 0L8 8m4-4 4 4M5 13v5a2 2 0 0 0 2 2h10a2 2 0 0 0 2-2v-5"
                  /></svg
                ></button
              >
              <button type="button" role="menuitem" onclick={download}
                >Download image<svg viewBox="0 0 24 24" aria-hidden="true"
                  ><path
                    d="M12 4v11m0 0-4-4m4 4 4-4M5 13v5a2 2 0 0 0 2 2h10a2 2 0 0 0 2-2v-5"
                  /></svg
                ></button
              >
            </div>
          {/if}
        </div>
        <button
          type="button"
          class="circle corner right"
          aria-label="Close image viewer"
          onclick={close}
        >
          <svg viewBox="0 0 24 24" aria-hidden="true"
            ><path d="M6 6l12 12M18 6 6 18" /></svg
          >
        </button>
        {#if pictures.length > 1}
          <div class="pager" aria-hidden="true">
            {#if pictures.length <= MAX_DOTS}
              {#each pictures as _, at (at)}
                <span class:active={at === index}></span>
              {/each}
            {:else}
              {index + 1} / {pictures.length}
            {/if}
          </div>
        {/if}
      </div>
      <p class="sr-only" aria-live="polite" aria-atomic="true">
        {label}
        {index + 1} of {pictures.length}
      </p>
      {#if notice}<p class="notice" role="status">{notice}</p>{/if}
    </div>
  </dialog>
{/if}

<style>
  dialog {
    position: fixed;
    inset: 0;
    width: 100vw;
    height: 100dvh;
    max-width: none;
    max-height: none;
    margin: 0;
    padding: 0;
    border: 0;
    color: #fff;
    background: transparent;
    overflow: hidden;
  }
  dialog::backdrop {
    background: transparent;
  }
  .scrim {
    position: absolute;
    inset: 0;
    background: rgba(0, 0, 0, 0.92);
    animation: fade 200ms ease backwards;
  }
  .viewport {
    position: absolute;
    inset: 0;
    overflow: hidden;
    outline: none;
    touch-action: none;
    user-select: none;
    -webkit-user-select: none;
    animation: rise 200ms ease backwards;
  }
  .closing .scrim {
    opacity: 0 !important;
    transition: opacity 200ms ease;
  }
  .closing .viewport {
    opacity: 0;
    transform: scale(0.96);
    transition:
      opacity 200ms ease,
      transform 200ms ease;
  }
  .track {
    display: flex;
    width: 100%;
    height: 100%;
    margin: 0;
    padding: 0;
    list-style: none;
  }
  li {
    position: relative;
    display: grid;
    flex: 0 0 100%;
    place-items: center;
    width: 100%;
    height: 100%;
  }
  img {
    display: block;
    transform-origin: center;
    will-change: transform;
    -webkit-user-drag: none;
  }
  .zoomed img {
    cursor: grab;
  }
  .zoomed.dragging img {
    cursor: grabbing;
  }
  li p {
    position: absolute;
    margin: 0;
    padding: 12px 16px;
    color: #fff;
    background: rgba(0, 0, 0, 0.75);
    border-radius: 8px;
  }
  .spinner {
    position: absolute;
    width: 32px;
    height: 32px;
    border: 3px solid rgba(255, 255, 255, 0.25);
    border-top-color: #fff;
    border-radius: 50%;
    animation: spin 0.8s linear infinite;
  }
  .chrome {
    position: absolute;
    inset: 0;
    z-index: 1;
    pointer-events: none;
    transition:
      opacity 200ms ease,
      visibility 200ms ease;
  }
  .chrome.hidden {
    visibility: hidden;
    opacity: 0;
  }
  button {
    font: inherit;
  }
  svg {
    width: 20px;
    height: 20px;
    fill: none;
    stroke: currentColor;
    stroke-width: 2;
    stroke-linecap: round;
    stroke-linejoin: round;
  }
  circle {
    fill: currentColor;
    stroke: none;
  }
  .circle,
  .nav {
    display: flex;
    align-items: center;
    justify-content: center;
    padding: 0;
    color: #fff;
    border: 0;
    cursor: pointer;
    pointer-events: auto;
    -webkit-backdrop-filter: blur(8px);
    backdrop-filter: blur(8px);
    animation: fade 200ms ease 200ms backwards;
  }
  .circle {
    width: 32px;
    height: 32px;
    background: rgba(0, 0, 0, 0.75);
    border-radius: 50%;
  }
  .circle:hover {
    background: rgba(0, 0, 0, 0.85);
  }
  .corner {
    position: absolute;
    top: max(20px, calc(env(safe-area-inset-top) + 8px));
  }
  .corner.left {
    left: 20px;
  }
  .corner.right {
    right: 20px;
  }
  .nav {
    position: absolute;
    top: 50%;
    width: 42px;
    height: 42px;
    background: rgba(0, 0, 0, 0.47);
    border-radius: 21px;
    transform: translateY(-50%);
  }
  .nav svg {
    stroke-width: 1.75;
  }
  .nav:hover {
    background: rgba(0, 0, 0, 0.53);
  }
  .nav:disabled {
    opacity: 0;
    pointer-events: none;
    animation: none;
  }
  .nav.left {
    left: 20px;
  }
  .nav.right {
    right: 20px;
  }
  .menu {
    position: absolute;
    top: 40px;
    left: 0;
    display: flex;
    flex-direction: column;
    min-width: 200px;
    padding: 4px;
    color: var(--text);
    background: var(--surface);
    border: 1px solid var(--field);
    border-radius: 10px;
    box-shadow: 0 8px 24px rgba(0, 0, 0, 0.35);
    pointer-events: auto;
  }
  .menu [role='menuitem'] {
    display: flex;
    gap: 16px;
    align-items: center;
    justify-content: space-between;
    padding: 9px 10px;
    color: inherit;
    font-size: 14px;
    text-align: left;
    text-decoration: none;
    background: none;
    border: 0;
    border-radius: 6px;
    cursor: pointer;
  }
  .menu svg {
    flex: none;
    width: 18px;
    height: 18px;
    color: var(--muted);
    stroke-width: 1.75;
  }
  .menu [role='menuitem']:hover,
  .menu [role='menuitem']:focus-visible {
    background: var(--well);
    outline: none;
  }
  .pager {
    position: absolute;
    top: max(20px, calc(env(safe-area-inset-top) + 8px));
    left: 50%;
    display: flex;
    gap: 5px;
    align-items: center;
    padding: 6px 10px;
    font-size: 12px;
    font-variant-numeric: tabular-nums;
    background: rgba(0, 0, 0, 0.75);
    border-radius: 999px;
    transform: translateX(-50%);
    -webkit-backdrop-filter: blur(8px);
    backdrop-filter: blur(8px);
    animation: fade 200ms ease 200ms backwards;
  }
  .pager span {
    width: 4px;
    height: 4px;
    background: rgba(255, 255, 255, 0.4);
    border-radius: 50%;
  }
  .pager span.active {
    width: 6px;
    height: 6px;
    background: #fff;
  }
  .notice {
    position: absolute;
    bottom: max(20px, calc(env(safe-area-inset-bottom) + 8px));
    left: 50%;
    z-index: 1;
    margin: 0;
    padding: 8px 14px;
    font-size: 13px;
    background: rgba(0, 0, 0, 0.75);
    border-radius: 999px;
    transform: translateX(-50%);
    -webkit-backdrop-filter: blur(8px);
    backdrop-filter: blur(8px);
  }
  .sr-only {
    position: absolute;
    width: 1px;
    height: 1px;
    overflow: hidden;
    clip-path: inset(50%);
  }
  @media (max-width: 800px) {
    .nav {
      width: 34px;
      height: 34px;
    }
  }
  @media (pointer: coarse) {
    .circle {
      width: 40px;
      height: 40px;
    }
    .menu {
      top: 48px;
    }
  }
  @media (prefers-reduced-motion: reduce) {
    .scrim,
    .viewport,
    .circle,
    .nav,
    .pager {
      animation: none;
    }
    .closing .scrim,
    .closing .viewport,
    .chrome {
      transition: none;
    }
  }
  @keyframes fade {
    from {
      opacity: 0;
    }
  }
  @keyframes rise {
    from {
      opacity: 0;
      transform: scale(0.96);
    }
  }
  @keyframes spin {
    to {
      transform: rotate(360deg);
    }
  }
</style>

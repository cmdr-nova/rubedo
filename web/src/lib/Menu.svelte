<script lang="ts" module>
  // a menu opened from the keyboard appears without animating
  let lastKeyed = false;
  if (typeof window !== 'undefined') {
    addEventListener('keydown', () => (lastKeyed = true), true);
    addEventListener('pointerdown', () => (lastKeyed = false), true);
  }
</script>

<script lang="ts">
  import type { Snippet } from 'svelte';
  import { dismissal, fit, fitted, floating } from './ui/popover';

  // float puts the pane in the top layer, out of reach of a window's clipping.
  // the pane styles the rows its children draw: `.item`, or a button in an `li`
  let {
    open = $bindable(false),
    host,
    label,
    as = 'div',
    role = 'menu',
    up = false,
    start = false,
    float = false,
    wide = false,
    grow = false,
    onclick,
    children,
  }: {
    open?: boolean;
    host: HTMLElement | undefined;
    label?: string;
    as?: 'div' | 'ul';
    role?: string;
    up?: boolean;
    start?: boolean;
    float?: boolean;
    /** for a pane that holds its own content, like a search, rather than rows */
    wide?: boolean;
    /** for rows several lines tall: grows to the room the window gives, not to 260px */
    grow?: boolean;
    onclick?: (event: MouseEvent) => void;
    children: Snippet;
  } = $props();
  let pane = $state<HTMLElement>();
  const openedByKey = $derived(open && lastKeyed);

  // only a keyboard close hands focus back, a click would leave a ring on the trigger
  let keyed = false;
  $effect(() => {
    if (!open) return;
    keyed = false;
    const key = () => (keyed = true);
    const press = () => (keyed = false);
    addEventListener('keydown', key, true);
    addEventListener('pointerdown', press, true);
    return () => {
      removeEventListener('keydown', key, true);
      removeEventListener('pointerdown', press, true);
      if (!keyed) return;
      queueMicrotask(() => {
        const now = document.activeElement;
        if (now && now !== document.body && now.isConnected) return;
        const trigger = host?.matches('[aria-haspopup]')
          ? host
          : host?.querySelector<HTMLElement>('[aria-haspopup]');
        trigger?.focus({ preventScroll: true });
      });
    };
  });
  $effect(() =>
    open
      ? dismissal(
          (target) => !!(host?.contains(target) || pane?.contains(target)),
          () => (open = false),
        )
      : undefined,
  );

  const ROWS = ':is([role^="menuitem"], .item, li > button):not(:disabled)';

  // rows that load after the pane opens (tabs, jobs) resize it, so it fits
  // again: fit() caps its width to what it measured
  function refit(node: HTMLElement) {
    const again = () => fit(node, up);
    const resized = new ResizeObserver(again);
    const changed = new MutationObserver(again);
    resized.observe(node);
    changed.observe(node, {
      childList: true,
      subtree: true,
      characterData: true,
    });
    return () => {
      resized.disconnect();
      changed.disconnect();
    };
  }

  // focus the pane, not a row, which would show a ring after a click
  function focusPane(node: HTMLElement) {
    queueMicrotask(() => {
      if (!node.contains(document.activeElement))
        node.focus({ preventScroll: true });
    });
  }

  function keys(event: KeyboardEvent) {
    if (!['ArrowDown', 'ArrowUp', 'Home', 'End'].includes(event.key)) return;
    const rows = [...(pane?.querySelectorAll<HTMLElement>(ROWS) ?? [])];
    if (!rows.length) return;
    event.preventDefault();
    event.stopPropagation();
    const at = rows.indexOf(document.activeElement as HTMLElement);
    const checked = rows.findIndex(
      (row) => row.getAttribute('aria-checked') === 'true',
    );
    const down = event.key === 'ArrowDown';
    let next = (at + (down ? 1 : -1) + rows.length) % rows.length;
    if (event.key === 'Home') next = 0;
    else if (event.key === 'End') next = rows.length - 1;
    else if (at < 0) next = checked >= 0 ? checked : down ? 0 : rows.length - 1;
    rows[next]?.focus();
  }
</script>

{#if open}
  <svelte:element
    this={as}
    bind:this={pane}
    class="menu-pane nodrag nowheel holds-wheel"
    class:instant={openedByKey}
    class:up
    class:start
    class:float
    class:wide
    class:grow
    {role}
    tabindex="-1"
    aria-label={label}
    popover={float ? 'manual' : undefined}
    {@attach float ? floating(host) : fitted(up)}
    {@attach float ? undefined : refit}
    {@attach focusPane}
    onkeydown={keys}
    {onclick}
  >
    {@render children()}
  </svelte:element>
{/if}

<style>
  .menu-pane {
    position: absolute;
    top: calc(100% + 6px);
    right: var(--menu-edge, 0);
    z-index: 30;
    display: grid;
    gap: 1px;
    width: max-content;
    min-width: 180px;
    max-width: min(360px, calc(100vw - 16px));
    max-height: min(360px, calc(100dvh - 16px));
    margin: 0;
    padding: var(--space-2);
    overflow-y: auto;
    overscroll-behavior: contain;
    color: var(--text);
    font-size: calc(var(--type-md) * var(--ui-scale));
    list-style: none;
    background: var(--raised);
    border: 0;
    border-radius: var(--r-lg);
    box-shadow: var(--float);
    cursor: auto;
    pointer-events: auto;
    transform-origin: top right;
    animation: pane-in var(--dur-base) var(--ease-out);
  }
  .menu-pane.instant {
    animation: none;
  }
  .menu-pane.start {
    right: auto;
    left: var(--menu-edge, 0);
    transform-origin: top left;
  }
  .menu-pane.up {
    top: auto;
    bottom: calc(100% + 6px);
    transform-origin: bottom right;
  }
  .menu-pane.up.start {
    transform-origin: bottom left;
  }
  .menu-pane.grow {
    max-height: none;
  }
  .menu-pane.wide {
    width: min(400px, calc(100vw - 24px));
    max-width: none;
    max-height: none;
    padding: 0;
    overflow: visible;
  }
  .menu-pane.float {
    position: fixed;
    inset: auto;
    max-height: none;
  }
  .menu-pane:focus {
    outline: none;
  }
  /* `scale`, not `transform`: fit() moves the pane back inside its box with a transform */
  @keyframes pane-in {
    from {
      opacity: 0;
      scale: 0.96;
    }
  }
  .menu-pane :global(:is(.item, li > button)) {
    display: flex;
    align-items: center;
    gap: var(--space-5);
    width: 100%;
    min-height: var(--h-md);
    padding: 6px var(--space-4);
    color: var(--text);
    font: inherit;
    text-align: start;
    text-decoration: none;
    background: none;
    border: 0;
    border-radius: var(--r-md);
    cursor: pointer;
    transition:
      background-color var(--dur-quick) ease,
      color var(--dur-quick) ease;
  }
  @media (hover: hover) {
    .menu-pane :global(:is(.item, li > button):hover:not(:disabled)) {
      background: var(--hover);
    }
  }
  .menu-pane :global(:is(.item, li > button):focus-visible) {
    background: var(--hover);
    outline: var(--ring);
    outline-offset: -2px;
  }
  .menu-pane :global(:is(.item, li > button)[aria-checked='true']) {
    color: var(--accent);
    background: var(--accent-soft);
  }
  .menu-pane :global(:is(.item, li > button):disabled) {
    opacity: 0.5;
    cursor: default;
  }
  .menu-pane :global(:is(.item, li > button) > svg) {
    flex: none;
    color: var(--muted);
  }
  .menu-pane :global(:is(.item, li > button)[aria-checked='true'] > svg) {
    color: var(--accent);
  }
  .menu-pane :global(.item kbd) {
    margin-inline-start: auto;
  }
  .menu-pane :global(.note) {
    margin-inline-start: auto;
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--ui-scale));
    font-variant-numeric: tabular-nums;
    white-space: nowrap;
  }
  .menu-pane > :global(hr) {
    height: 1px;
    margin: var(--space-2) var(--space-3);
    background: var(--line);
    border: 0;
  }
  .menu-pane :global(.heading) {
    padding: var(--space-3) var(--space-4) var(--space-2);
    color: var(--muted);
    font-size: calc(var(--type-xs) * var(--ui-scale));
    font-weight: var(--weight-medium);
  }
  @media (prefers-reduced-motion: reduce) {
    @keyframes pane-in {
      from {
        opacity: 0;
      }
    }
  }
  @media (max-width: 760px) {
    .menu-pane.float {
      inset: auto 12px 12px;
      width: auto;
      max-width: none;
      padding: var(--space-5);
      border-radius: var(--r-xl);
      z-index: 50;
      transform-origin: bottom center;
    }
    .menu-pane.float :global(:is(.item, li > button)) {
      min-height: 48px;
      font-size: var(--type-xl);
    }
  }
</style>

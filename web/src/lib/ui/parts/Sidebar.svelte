<!--
  The rail: a header with the fold toggle, a nav that scrolls and an optional
  footer. Folding is remembered per `name`. The toggle never moves: its icon
  is centred 26px from the rail's top and left, open or folded. fold="icons"
  leaves a 52px rail of icons; fold="away" leaves nothing, so the consumer
  shows a SidebarToggle (controls = this `id`) at that same point: first in a
  36px top row that starts 8px from the body's top and left, its box 6px in.
  With `overlay` it floats over its positioned container and closes on Esc, a
  press outside or `open` set false. Rows are the consumer's: mark what hides
  when folded with class="fold-hide", pad rows inline by var(--sidebar-row-px)
  so icons sit on the toggle's line, and name a folded row from its text
  (snippets get `folded`).
-->
<script lang="ts">
  import type { Snippet } from 'svelte';
  import { tick, untrack } from 'svelte';
  import SidebarToggle from './SidebarToggle.svelte';
  import { overlays, sidebarFolded } from './sidebar-state.svelte';

  type Slot = Snippet<[{ folded: boolean }]>;
  let {
    name,
    label,
    id: givenId,
    width = 248,
    fold = 'icons',
    noun = 'sidebar',
    overlay = false,
    open = $bindable(false),
    header,
    children,
    footer,
  }: {
    name: string;
    label: string;
    /** The aside's id, for a SidebarToggle's `controls` elsewhere. */
    id?: string;
    width?: number;
    fold?: 'icons' | 'away';
    /** What the toggle shows and hides: "show sidebar", "hide files". */
    noun?: string;
    overlay?: boolean;
    open?: boolean;
    header?: Slot;
    children: Slot;
    footer?: Slot;
  } = $props();

  const fallbackId = $props.id();
  const id = $derived(givenId ?? `${fallbackId}-sidebar`);
  let aside = $state<HTMLElement>();
  let opener: HTMLElement | null = null;

  // The overlay's open state lives in the shared record under this aside's
  // id, so a SidebarToggle whose `controls` is that id opens it; `open`
  // mirrors it both ways.
  $effect(() => {
    if (!overlay) return;
    const key = id;
    overlays[key] = { open: untrack(() => open) };
    return () => delete overlays[key];
  });
  $effect(() => {
    const value = open;
    untrack(() => {
      if (overlays[id]) overlays[id].open = value;
    });
  });
  $effect(() => {
    const value = overlays[id]?.open;
    if (value !== undefined) untrack(() => (open = value));
  });

  const folded = $derived(!overlay && sidebarFolded(name));

  // Focus moves into an opened overlay and back to what opened it.
  $effect(() => {
    if (!overlay) return;
    if (open) {
      opener = document.activeElement as HTMLElement | null;
      void tick().then(() =>
        aside
          ?.querySelector<HTMLElement>(
            'nav a[href], nav button:not(:disabled), nav [tabindex="0"], button:not(:disabled), input',
          )
          ?.focus(),
      );
    } else if (opener) {
      opener.focus();
      opener = null;
    }
  });

  function keydown(event: KeyboardEvent) {
    if (overlay && open && event.key === 'Escape') {
      event.stopPropagation();
      open = false;
    }
  }
</script>

{#if overlay && open}
  <!-- svelte-ignore a11y_click_events_have_key_events, a11y_no_static_element_interactions (Esc closes from the sidebar; the scrim is a pointer target only) -->
  <div class="scrim" onclick={() => (open = false)}></div>
{/if}
<!-- svelte-ignore a11y_no_noninteractive_element_interactions (Esc closes the floating sidebar) -->
<aside
  bind:this={aside}
  {id}
  class="sidebar"
  aria-label={label}
  data-fold={fold}
  data-folded={folded || undefined}
  data-overlay={overlay || undefined}
  hidden={overlay && !open}
  style:--sidebar-width="{width}px"
  onkeydown={keydown}
>
  {#if !(folded && fold === 'away')}
    <header>
      <SidebarToggle {name} {noun} controls={id} />
      {#if header && !folded}{@render header({ folded })}{/if}
    </header>
    <div class="nav">{@render children({ folded })}</div>
    {#if footer}<footer>{@render footer({ folded })}</footer>{/if}
  {/if}
</aside>

<style>
  .sidebar {
    --sidebar-row-px: 10px;
    display: flex;
    flex: none;
    flex-direction: column;
    gap: var(--space-2);
    width: var(--sidebar-width);
    min-height: 0;
    padding: var(--space-4);
    overflow: hidden;
    background: var(--rail);
    transition: width var(--dur-slow) var(--ease-out);
  }
  /* Every icon sits on one line 26px from the rail's edge, the centre of
     the folded 52px rail: 8px padding, a row's 10px inset and half a 16px
     icon; the 24px toggle 6px in. So folding moves nothing. */
  header {
    display: flex;
    flex: none;
    align-items: center;
    gap: var(--space-3);
    height: 36px;
    padding: 0 var(--space-3);
  }
  .nav {
    display: grid;
    flex: 1;
    align-content: start;
    gap: var(--space-5);
    min-height: 0;
    overflow: auto;
    scrollbar-color: var(--edge) transparent;
    scrollbar-width: thin;
  }
  footer {
    display: flex;
    flex: none;
    align-items: center;
    gap: var(--space-3);
    padding-top: var(--space-4);
    border-top: 1px solid var(--line);
  }
  .sidebar[data-folded][data-fold='icons'] {
    width: 52px;
  }
  .sidebar[data-folded] :global(.fold-hide) {
    display: none;
  }
  .sidebar[data-folded][data-fold='away'] {
    width: 0;
    padding: 0;
  }
  /* Floating over the content of a narrow surface. */
  .sidebar[data-overlay] {
    position: absolute;
    inset-block: 0;
    inset-inline-start: 0;
    z-index: 3;
    width: min(var(--sidebar-width), 85%);
    box-shadow: var(--overlay);
    transition: none;
  }
  .sidebar[hidden] {
    display: none;
  }
  .scrim {
    position: absolute;
    inset: 0;
    z-index: 3;
    background: var(--scrim);
  }
  @media (prefers-reduced-motion: reduce) {
    .sidebar {
      transition: none;
    }
  }
</style>

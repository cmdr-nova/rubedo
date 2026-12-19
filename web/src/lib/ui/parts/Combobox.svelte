<!--
  A field that suggests: type to narrow, ↑↓ to move, Enter to pick, Esc to
  close and then clear. Focus never leaves the field. Rows come in labelled
  groups the consumer filters by `query` (what was typed since it opened) and
  draws with the `row` snippet. With `free` the typed text stands on its own.
  Rows `removable` says yes to end in an x, and Shift+Delete removes the
  highlighted one. A `preview` snippet draws the highlighted row (or the
  selected one) in a pane beside the list, or above it where there is no room.
-->
<script lang="ts" generics="T">
  import type { Snippet } from 'svelte';
  import { tick, untrack } from 'svelte';
  import Icon from '../foundation/Icon.svelte';
  import type { IconName } from '../foundation/icons';
  import { dismissal, fitted } from '../popover';
  import Button from './Button.svelte';
  import InputGroup from './InputGroup.svelte';

  type Group = {
    id: string;
    label: string;
    items: T[];
    /** Shown as a quiet row while the group's items are on their way. */
    loading?: string;
    /** A quiet line under the rows: why there are none, or what failed. */
    note?: string;
  };
  let {
    value = $bindable(''),
    query = $bindable(''),
    groups,
    key,
    text,
    row,
    preview,
    previewWidth = 340,
    selected = () => false,
    onpick,
    removable = () => false,
    onremove,
    onactive,
    onopen,
    free = false,
    none = 'nothing matches',
    label,
    placeholder,
    icon,
    mono = false,
    id,
    describedby,
    invalid = false,
  }: {
    value?: string;
    query?: string;
    groups: Group[];
    key: (item: T) => string;
    /** What a pick writes into the field; leave it out to keep the field as it is. */
    text?: (item: T) => string;
    row: Snippet<[T]>;
    /** Draws the highlighted row, or the selected one, beside the list; the flag says whether it sits beside (true) or above it. */
    preview?: Snippet<[T | undefined, boolean]>;
    previewWidth?: number;
    selected?: (item: T) => boolean;
    /** Return false to keep the list open, as an action row that loads more does. */
    onpick?: (item: T) => boolean | void;
    removable?: (item: T) => boolean;
    onremove?: (item: T) => void;
    /** Hears which row is highlighted, as the arrows and the pointer move. */
    onactive?: (item: T | undefined) => void;
    onopen?: () => void;
    free?: boolean;
    none?: string;
    label?: string;
    placeholder?: string;
    icon?: IconName;
    mono?: boolean;
    id?: string;
    describedby?: string;
    invalid?: boolean;
  } = $props();

  const listId = $props.id();
  let open = $state(false);
  let active = $state(-1);
  let wrap = $state<HTMLElement>();
  let list = $state<HTMLElement>();

  const shown = $derived(
    groups.filter((group) => group.items.length || group.loading || group.note),
  );
  const options = $derived(shown.flatMap((group) => group.items));
  /** The highlighted row; none when the list shrank under it. */
  const current = $derived(
    active >= 0 && active < options.length ? options[active] : undefined,
  );
  const previewed = $derived(current ?? options.find((item) => selected(item)));
  /** Whether the preview fits beside the list, else it sits above it. */
  let side = $state(true);
  let fieldWidth = $state(0);
  const optionId = (item: T) =>
    `${listId}-${key(item).replace(/[^\w-]/g, '_')}`;

  function show() {
    if (open) return;
    if (wrap && preview) {
      const field = wrap.getBoundingClientRect();
      fieldWidth = wrap.offsetWidth;
      const box = (
        wrap.closest('.window > .body') ?? document.documentElement
      ).getBoundingClientRect();
      const right = Math.min(box.right, document.documentElement.clientWidth);
      side = right - field.left >= field.width + 8 + previewWidth + 8;
    }
    query = '';
    active = -1;
    open = true;
    onopen?.();
  }
  function close() {
    open = false;
    active = -1;
  }
  async function move(to: number) {
    show();
    active = Math.max(-1, Math.min(to, options.length - 1));
    await tick();
    if (current !== undefined)
      list
        ?.querySelector(`#${CSS.escape(optionId(current))}`)
        ?.scrollIntoView({ block: 'nearest' });
  }
  function pick(item: T) {
    if (text) value = text(item);
    if (onpick?.(item) === false) return;
    close();
  }
  function keydown(event: KeyboardEvent) {
    if (event.key === 'ArrowDown') {
      event.preventDefault();
      void move(active + 1);
    } else if (event.key === 'ArrowUp') {
      event.preventDefault();
      void move(active < 0 ? options.length - 1 : active - 1);
    } else if (event.key === 'Enter' && open) {
      event.preventDefault();
      if (current !== undefined) pick(current);
      else if (free) close();
    } else if (event.key === 'Escape' && (open || value)) {
      // A native dialog cancels on Escape unless it is prevented.
      event.preventDefault();
      event.stopPropagation();
      if (open) close();
      else value = query = '';
    } else if (
      event.key === 'Delete' &&
      event.shiftKey &&
      open &&
      current !== undefined &&
      removable(current)
    ) {
      event.preventDefault();
      onremove?.(current);
    } else if (event.key === 'Tab') close();
  }

  $effect(() => {
    if (!open) return;
    return dismissal((target) => !!wrap?.contains(target), close);
  });
  let lastActive: string | undefined;
  $effect(() => {
    const item = current;
    const now = item === undefined ? undefined : key(item);
    if (now === lastActive) return;
    lastActive = now;
    untrack(() => onactive?.(item));
  });
</script>

<div class="combobox" bind:this={wrap}>
  <InputGroup invalid={invalid || undefined}>
    {#if icon}<Icon name={icon} />{/if}
    <input
      {id}
      role="combobox"
      aria-label={label}
      aria-describedby={describedby}
      aria-invalid={invalid || undefined}
      aria-autocomplete="list"
      aria-expanded={open}
      aria-controls={listId}
      aria-activedescendant={open && current !== undefined
        ? optionId(current)
        : undefined}
      class:mono
      autocomplete="off"
      spellcheck="false"
      {placeholder}
      bind:value
      onclick={show}
      oninput={() => {
        show();
        query = value;
        active = query.trim() ? 0 : -1;
      }}
      onkeydown={keydown}
      onblur={close}
    />
    <Icon name="chevrons-up-down" size={14} />
  </InputGroup>
  {#if open}
    <!-- svelte-ignore a11y_no_static_element_interactions (keeps the field's focus while pressing in the panes) -->
    <div
      class="panes"
      class:side={side && !!preview}
      style:--field-width="{fieldWidth}px"
      onpointerdown={(event) => event.preventDefault()}
      {@attach fitted(false)}
    >
      <div
        class="pane list"
        id={listId}
        role="listbox"
        tabindex="-1"
        aria-label={label}
        bind:this={list}
      >
        {#if preview && !side}<div class="preview above">
            {@render preview(previewed, false)}
          </div>{/if}
        {#each shown as group (group.id)}
          <div role="group" aria-labelledby="{listId}-{group.id}">
            <div class="heading" id="{listId}-{group.id}">{group.label}</div>
            {#each group.items as item (key(item))}
              {@const index = options.indexOf(item)}
              <!-- svelte-ignore a11y_click_events_have_key_events (the field's keys move and pick; focus stays there) -->
              <div
                class="item"
                role="option"
                id={optionId(item)}
                aria-selected={selected(item)}
                data-active={index === active || undefined}
                tabindex="-1"
                onpointermove={() => (active = index)}
                onclick={() => pick(item)}
              >
                {@render row(item)}
                {#if removable(item)}<Button
                    variant="ghost"
                    size="sm"
                    icon="x"
                    label="remove {text
                      ? text(item)
                      : key(item)} (Shift+Delete)"
                    tabindex={-1}
                    onclick={(event) => {
                      event.stopPropagation();
                      onremove?.(item);
                    }}
                  />{/if}
              </div>
            {/each}
            {#if group.loading}<div class="item loading" aria-disabled="true">
                <span class="spinner" aria-hidden="true"></span>{group.loading}
              </div>{:else if group.note}<div
                class="item loading"
                aria-disabled="true"
              >
                {group.note}
              </div>{/if}
          </div>
        {:else}
          <p class="none">{none}</p>
        {/each}
      </div>
      {#if preview && side}<div
          class="pane preview"
          style:width="{previewWidth}px"
          aria-live="polite"
        >
          {@render preview(previewed, true)}
        </div>{/if}
    </div>
  {/if}
</div>

<style>
  .combobox {
    position: relative;
    min-width: 0;
  }
  .combobox :global(.input-group) {
    padding-inline-end: 10px;
  }
  input.mono {
    font-family: var(--mono);
    font-size: calc(var(--type-sm) * var(--ui-scale));
  }
  /* The artifact's floating pane, anchored under the field; a preview
     pane sits 8px to its right, as tall as the list. */
  .panes {
    position: absolute;
    top: calc(100% + var(--space-2));
    left: 0;
    z-index: var(--z-float, 20);
    display: flex;
    gap: var(--space-4);
    min-width: 100%;
    max-height: min(360px, calc(100dvh - 16px));
    transform-origin: top left;
    animation: pane-in var(--dur-base) var(--ease-out);
  }
  .pane {
    flex: none;
    width: 100%;
    max-width: min(360px, calc(100vw - 16px));
    max-height: inherit;
    margin: 0;
    padding: var(--space-2);
    overflow: auto;
    overscroll-behavior: contain;
    scrollbar-width: thin;
    color: var(--text);
    background: var(--raised);
    border-radius: var(--r-lg);
    box-shadow: var(--float);
  }
  .panes.side .list {
    width: var(--field-width);
  }
  .pane.preview {
    max-width: none;
    padding: var(--space-6);
    overflow: hidden;
  }
  /* Above the list it stays in view while the list scrolls under it. */
  .preview.above {
    position: sticky;
    top: calc(-1 * var(--space-2));
    z-index: 1;
    margin: calc(-1 * var(--space-2)) calc(-1 * var(--space-2)) var(--space-2);
    padding: var(--space-5) calc(var(--space-2) + var(--space-4));
    background: var(--raised);
    border-bottom: 1px solid var(--line);
  }
  .heading {
    padding: var(--space-3) var(--space-4) var(--space-2);
    color: var(--muted);
    font-size: calc(var(--type-xs) * var(--ui-scale));
    font-weight: var(--weight-medium);
  }
  [role='group'] {
    display: grid;
    gap: 1px;
  }
  .item {
    display: flex;
    align-items: center;
    gap: var(--space-5);
    min-height: var(--h-md);
    padding: 6px var(--space-4);
    color: var(--text);
    border-radius: var(--r-md);
    cursor: pointer;
    transition:
      background-color var(--dur-quick) ease,
      color var(--dur-quick) ease;
  }
  /* A row's x hangs into the row's padding by its own inset. */
  .item > :global(.btn:last-child) {
    margin-inline: auto calc(-1 * var(--inset));
  }
  .item[data-active] {
    background: var(--hover);
  }
  .item[aria-selected='true'] {
    color: var(--accent);
    background: var(--accent-soft);
  }
  .item.loading {
    color: var(--muted);
    cursor: default;
  }
  .spinner {
    width: 14px;
    height: 14px;
    border: 1.75px solid color-mix(in oklab, currentColor 22%, transparent);
    border-top-color: currentColor;
    border-radius: 50%;
    animation: spin 0.7s linear infinite;
  }
  .none {
    margin: 0;
    padding: var(--space-6);
    color: var(--muted);
  }
  @keyframes pane-in {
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
  @media (prefers-reduced-motion: reduce) {
    .panes {
      animation: none;
    }
    .spinner {
      animation-duration: 2.4s;
    }
  }
</style>

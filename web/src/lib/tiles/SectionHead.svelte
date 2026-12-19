<script lang="ts">
  import Button from '../ui/parts/Button.svelte';
  import NameField from './NameField.svelte';

  // The header of a group of windows, on a canvas or in the tiles, or of a
  // canvas on a canvas: its name, which a double-click renames, a button that
  // lets it go (`onungroup`) or closes it (`onclose`), and where it can fill
  // the board (`onexpand`), one that does. The header itself is the handle
  // that carries it.
  let {
    pane,
    name,
    placeholder,
    renaming = $bindable(false),
    onrename,
    onungroup,
    onclose,
    expanded = false,
    onexpand,
    class: kind = '',
    ...rest
  }: {
    pane: string;
    name: string;
    placeholder: string;
    renaming?: boolean;
    onrename: (name: string) => void;
    onungroup?: () => void;
    onclose?: () => void;
    expanded?: boolean;
    onexpand?: () => void;
    class?: string;
    [attribute: `data-${string}`]: string;
  } = $props();
</script>

<header class={['section-head', kind]} data-pane={pane} {...rest}>
  {#if renaming}
    <NameField
      value={name}
      {placeholder}
      label="{placeholder} name"
      ondone={(next) => {
        renaming = false;
        if (next !== null) onrename(next);
      }}
    />
  {:else}
    <span
      class="name"
      class:unnamed={!name}
      title="Double-click to rename"
      role="presentation"
      ondblclick={() => (renaming = true)}
    >
      {name || placeholder}
    </span>
  {/if}
  {#if onexpand}
    <Button
      variant="ghost"
      size="sm"
      class="nodrag"
      icon={expanded ? 'minimize-corners' : 'maximize-corners'}
      label={`${expanded ? 'Unfocus' : 'Focus'} ${placeholder}`}
      pressed={expanded}
      title={expanded
        ? 'Back to the board (esc)'
        : 'Focus: fill the board with it'}
      onclick={onexpand}
    />
  {/if}
  {#if onungroup}
    <Button
      variant="ghost"
      size="sm"
      class="ungroup nodrag"
      icon="layers"
      label="Ungroup"
      title="Ungroup: the windows stay where they are"
      onclick={onungroup}
    />
  {/if}
  {#if onclose}
    <Button
      variant="ghost"
      size="sm"
      class="nodrag"
      icon="x"
      label="Close {placeholder}"
      title="Close {placeholder} and the windows in it"
      onclick={onclose}
    />
  {/if}
</header>

<style>
  .section-head {
    display: flex;
    flex: none;
    align-items: center;
    gap: var(--space-2);
    /* As tall as a compact title bar (nodes/WindowFrame.svelte). */
    height: 24px;
    padding: 0 0 0 var(--space-5);
    color: var(--text);
    font-size: calc(var(--type-sm) * var(--ui-scale));
    font-weight: var(--weight-strong);
    cursor: grab;
  }
  .name {
    flex: 1;
    min-width: 0;
    overflow: hidden;
    text-overflow: ellipsis;
    white-space: nowrap;
  }
  .unnamed {
    color: var(--muted);
    font-weight: var(--weight-regular);
  }
  /* Over a canvas child's resize corner, which zoomed out covers them. */
  .section-head > :global(.btn) {
    z-index: 1;
  }
</style>

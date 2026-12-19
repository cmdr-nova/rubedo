<!--
  A label, the control, a line of help and room for an error. The control
  snippet receives the ids to wire: give its input `id` and
  `aria-describedby`, and `aria-invalid` when there is an error. `inline`
  puts a switch or small control at the end of the label's line.
-->
<script lang="ts">
  import type { Snippet } from 'svelte';
  import Icon from '../foundation/Icon.svelte';

  let {
    label,
    help = '',
    error = '',
    inline = false,
    required = false,
    control,
  }: {
    label: string;
    help?: string;
    error?: string;
    inline?: boolean;
    required?: boolean;
    control: Snippet<
      [{ id: string; describedby: string | undefined; invalid: boolean }]
    >;
  } = $props();
  const id = $props.id();
  const describedby = $derived(
    [help && `${id}-help`, error && `${id}-error`].filter(Boolean).join(' ') ||
      undefined,
  );
</script>

<div class="field" class:inline>
  <label class="label" for={id}>
    {label}{#if required}<span class="req" aria-hidden="true">*</span>{/if}
  </label>
  {@render control({ id, describedby, invalid: !!error })}
  {#if help}<p class="help" id="{id}-help">{help}</p>{/if}
  {#if error}<p class="error" id="{id}-error">
      <Icon name="circle-alert" />{error}
    </p>{/if}
</div>

<style>
  .field {
    display: grid;
    gap: var(--space-3);
    min-width: 0;
  }
  .field.inline {
    grid-template-columns: 1fr auto;
    align-items: center;
    column-gap: var(--space-6);
  }
  .label {
    display: inline-flex;
    gap: var(--space-2);
    color: var(--text);
    font-size: calc(var(--type-sm) * var(--ui-scale));
    font-weight: var(--weight-medium);
  }
  .req {
    color: var(--danger);
  }
  .help,
  .error {
    grid-column: 1 / -1;
    margin: 0;
    font-size: calc(var(--type-sm) * var(--ui-scale));
  }
  .help {
    color: var(--muted);
  }
  .error {
    display: flex;
    gap: var(--space-2);
    color: var(--danger);
  }
  .error :global(.icon) {
    --icon: 14px;
    margin-top: 1px;
  }
</style>

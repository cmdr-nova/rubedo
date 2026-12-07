<script lang="ts">
  import SettingsPanel from './SettingsPanel.svelte';
  let {
    title,
    description,
    action,
    onclick,
    secondary,
  }: {
    title: string;
    description?: string;
    action?: string;
    onclick?: () => void;
    secondary?: { label: string; onclick: () => void };
  } = $props();
</script>

<SettingsPanel>
  <h3>{title}</h3>
  {#if description}<p>{description}</p>{/if}
  {#if action && onclick}<div class="actions">
      <button type="button" {onclick}>{action}</button>
      {#if secondary}<button
          class="secondary"
          type="button"
          onclick={secondary.onclick}
        >
          {secondary.label}
        </button>{/if}
    </div>{/if}
</SettingsPanel>

<style>
  h3,
  p {
    margin: 0;
  }
  h3 {
    color: var(--text);
    font-size: calc(var(--type-lg) * var(--ui-scale));
  }
  p {
    max-width: 62ch;
    color: var(--muted);
    line-height: 1.5;
  }
  button {
    justify-self: start;
    margin-top: 2px;
    padding: 7px 12px;
    font: inherit;
    font-weight: var(--weight-medium);
    color: var(--accent);
    background: var(--open-tint);
    border: 1px solid transparent;
    border-radius: 7px;
    cursor: pointer;
  }
  .actions {
    display: flex;
    flex-wrap: wrap;
    gap: 6px;
  }
  button.secondary {
    color: var(--text);
    background: var(--field);
  }
  button:hover {
    border-color: var(--accent);
  }
  button:focus-visible {
    outline: 2px solid var(--accent);
    outline-offset: 2px;
  }
</style>

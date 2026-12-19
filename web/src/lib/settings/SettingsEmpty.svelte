<!-- An empty settings page: albedo's face, what this place is for, and the way in. -->
<script lang="ts">
  import Button from '../ui/parts/Button.svelte';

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

<div class="empty">
  <span class="face" aria-hidden="true">(・ω・)</span>
  <h3>{title}</h3>
  {#if description}<p>{description}</p>{/if}
  {#if action && onclick}<div class="actions">
      <Button variant="primary" {onclick}>{action}</Button>
      {#if secondary}<Button onclick={secondary.onclick}>
          {secondary.label}
        </Button>{/if}
    </div>{/if}
</div>

<style>
  .empty {
    display: grid;
    justify-items: center;
    gap: var(--space-3);
    padding: var(--space-8) var(--space-6);
    text-align: center;
  }
  .face {
    margin-bottom: var(--space-3);
    color: var(--accent);
    font-size: 24px;
  }
  h3 {
    margin: 0;
    font-size: calc(var(--type-xl) * var(--ui-scale));
  }
  p {
    max-width: 42ch;
    margin: 0;
    color: var(--muted);
    text-wrap: pretty;
  }
  .actions {
    display: flex;
    flex-wrap: wrap;
    justify-content: center;
    gap: var(--space-4);
    margin-top: var(--space-5);
  }
</style>

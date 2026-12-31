<!--
  News that does not need you: one line at the bottom end of the window, an
  optional action and a close button. A second choice moves both buttons under
  the words, and `progress` draws a bar there for something long. It stays
  while pointed at or focused, and goes after `seconds` otherwise (0 keeps it
  until closed). A status region, so a screen reader hears it without losing
  its place, and a moving `progress` is not read out again and again.
-->
<script lang="ts">
  import Icon from '../foundation/Icon.svelte';
  import type { IconName } from '../foundation/icons';
  import Button from './Button.svelte';
  import ProgressBar from './ProgressBar.svelte';

  let {
    title,
    desc,
    icon,
    tone,
    action,
    other,
    progress,
    seconds = 0,
    ondismiss,
  }: {
    title: string;
    desc?: string;
    icon?: IconName;
    tone?: 'success' | 'danger';
    /** The one thing to do about it; the toast goes once it runs. */
    action?: { label: string; run: () => void };
    /** What to do instead of `action`; the toast goes once it runs. */
    other?: { label: string; run: () => void };
    /** How far it has got, from 0 to 1, or null when that is not known. */
    progress?: number | null;
    seconds?: number;
    ondismiss: () => void;
  } = $props();

  let held = $state(false);

  function take(choice: { run: () => void }) {
    choice.run();
    ondismiss();
  }

  $effect(() => {
    if (!seconds || held) return;
    const timer = setTimeout(ondismiss, seconds * 1000);
    return () => clearTimeout(timer);
  });
</script>

<div
  class="toast"
  data-tone={tone}
  role={tone === 'danger' ? 'alert' : 'status'}
  onpointerenter={() => (held = true)}
  onpointerleave={() => (held = false)}
  onfocusin={() => (held = true)}
  onfocusout={() => (held = false)}
>
  {#if icon}<Icon name={icon} />{/if}
  <div class="body">
    <p class="title">{title}</p>
    {#if desc}<p class="desc">{desc}</p>{/if}
    {#if progress !== undefined}
      <div class="progress">
        <ProgressBar value={progress} label={title} />
        {#if progress !== null}
          <span aria-hidden="true">{Math.round(progress * 100)}%</span>
        {/if}
      </div>
    {/if}
    {#if action && other}
      <div class="choices">
        {@render primary(action)}
        <Button size="sm" onclick={() => take(other)}>{other.label}</Button>
      </div>
    {/if}
  </div>
  {#if action && !other}{@render primary(action)}{/if}
  <Button
    variant="ghost"
    size="sm"
    icon="x"
    label="dismiss"
    onclick={ondismiss}
  />
</div>

{#snippet primary(choice: { label: string; run: () => void })}
  <Button size="sm" variant="primary" onclick={() => take(choice)}>
    {choice.label}
  </Button>
{/snippet}

<style>
  .toast {
    position: fixed;
    inset: auto max(16px, env(safe-area-inset-right))
      max(16px, env(safe-area-inset-bottom)) auto;
    z-index: var(--z-toast);
    display: flex;
    gap: var(--space-5);
    align-items: center;
    width: 360px;
    max-width: calc(100vw - 32px);
    padding: var(--space-5) var(--space-4) var(--space-5) var(--space-6);
    color: var(--text);
    font-size: calc(var(--type-md) * var(--ui-scale));
    background: var(--raised);
    border-radius: var(--r-lg);
    box-shadow: var(--float);
    animation: toast-in var(--dur-slow) var(--ease-out);
  }
  @keyframes toast-in {
    from {
      opacity: 0;
      transform: translateY(12px);
    }
  }
  .toast > :global(.icon) {
    flex: none;
    color: var(--accent);
  }
  .toast[data-tone='success'] > :global(.icon) {
    color: var(--success);
  }
  .toast[data-tone='danger'] > :global(.icon) {
    color: var(--danger);
  }
  .body {
    flex: 1;
    min-width: 0;
  }
  p {
    margin: 0;
  }
  .choices,
  .progress {
    display: flex;
    gap: var(--space-4);
    align-items: center;
    margin-top: var(--space-4);
  }
  .choices {
    flex-wrap: wrap;
  }
  .progress > span {
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--ui-scale));
    font-variant-numeric: tabular-nums;
  }
  .title {
    font-weight: var(--weight-medium);
  }
  .desc {
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--ui-scale));
  }
  @media (max-width: 600px) {
    .toast {
      inset-inline: 8px;
      bottom: max(8px, env(safe-area-inset-bottom));
      width: auto;
      max-width: none;
    }
  }
  @media (prefers-reduced-motion: reduce) {
    @keyframes toast-in {
      from {
        opacity: 0;
      }
    }
  }
</style>

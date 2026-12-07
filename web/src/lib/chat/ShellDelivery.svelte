<script lang="ts">
  import type { ShellCommand } from '../api';
  import Receipt from './Receipt.svelte';
  let { command }: { command: ShellCommand } = $props();
  const pending = $derived(command.delivery === 'pending');
  const label = $derived(pending ? 'Queued for agent' : 'Sent to agent');
</script>

{#if command.status !== 'running' && (pending || command.delivery === 'delivered')}
  <span class="delivery" role="status" aria-label={label} title={label}>
    <span aria-hidden="true">
      <Receipt state={pending ? 'sent' : 'seen'} />
    </span>
  </span>
{/if}

<style>
  .delivery {
    display: inline-flex;
    flex: none;
    align-items: center;
    height: 19px;
    color: var(--muted);
  }
  .delivery > span {
    display: inline-flex;
    pointer-events: none;
  }
  .delivery :global(.receipt) {
    margin-right: 0;
    color: inherit;
  }
</style>

<!-- Sessions one session started, as its chat lists them. -->
<script lang="ts">
  import StartedSessions from '../../src/lib/chat/StartedSessions.svelte';
  import { started } from '../fixtures/data';
</script>

<div class="window">
  <StartedSessions block="started" sessions={started.lead} onopen={() => {}} />
</div>

<style>
  .window {
    width: min(640px, 100%);
    padding: var(--space-6);
    background: var(--surface);
    border-radius: var(--r-xl);
    box-shadow: var(--window);
  }
</style>

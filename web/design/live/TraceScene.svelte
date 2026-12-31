<!-- The work of a running turn as its own line, as a chat shows it with traces open. -->
<script lang="ts">
  import { Transcript } from '../../src/lib/transcript/transcript.svelte';
  import WorkSteps from '../../src/lib/chat/WorkSteps.svelte';
  import { histories, sessions } from '../fixtures/data';

  const session = sessions.find((item) => item.id === 'working')!;
  const transcript = new Transcript(session.id);
  transcript.entries = histories.working;
  transcript.running = true;
</script>

<div class="window">
  {#each transcript.groups as group (group.key)}
    {#if group.kind === 'work'}
      <WorkSteps
        block={group.key}
        steps={group.steps}
        live
        {transcript}
        {session}
        onartifact={() => {}}
      />
    {/if}
  {/each}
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

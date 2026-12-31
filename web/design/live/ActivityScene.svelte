<!-- A running turn on the composer's edge, with traces collapsed. -->
<script lang="ts">
  import { callsIn } from '../../src/lib/transcript/thread/blocks';
  import { Transcript } from '../../src/lib/transcript/transcript.svelte';
  import ActivityLine from '../../src/lib/chat/ActivityLine.svelte';
  import Composer from '../../src/lib/chat/Composer.svelte';
  import { Draft } from '../../src/lib/chat/drafts';
  import { histories, sessions, started } from '../fixtures/data';

  const session = sessions.find((item) => item.id === 'working')!;
  const transcript = new Transcript(session.id, () => true);
  transcript.entries = histories.working;
  transcript.running = true;
  const first = Date.parse(
    callsIn(transcript.steps)[0]?.tool?.started_at ?? '',
  );
</script>

<div class="window">
  <ActivityLine
    {session}
    steps={transcript.steps}
    {transcript}
    since={first || null}
    agents={started.lead}
  />
  <Composer draft={new Draft()} busy onsend={() => {}} />
</div>

<style>
  .window {
    width: min(640px, 100%);
    padding: 220px var(--space-5) var(--space-5);
    background: var(--surface);
    border-radius: var(--r-xl);
    box-shadow: var(--window);
  }
</style>

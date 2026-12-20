<!-- The composer as a chat holds it: the session's context and model under
     the field, and send turning to stop while albedo works. -->
<script lang="ts">
  import ContextChip from '../../src/lib/chat/ContextChip.svelte';
  import Composer from '../../src/lib/chat/Composer.svelte';
  import { Draft } from '../../src/lib/chat/drafts';
  import ModelPicker from '../../src/lib/chat/ModelPicker.svelte';
  import { sessions } from '../fixtures/data';

  const session = sessions.find((item) => item.id === 'design')!;
  const draft = new Draft();
  let busy = $state(false);

  function send() {
    busy = true;
    setTimeout(() => (busy = false), 2500);
  }
</script>

{#snippet tools()}
  <ContextChip {session} usage={session.usage} />
  <ModelPicker {session} />
{/snippet}

<div class="window">
  <Composer
    {draft}
    {busy}
    {tools}
    onsend={send}
    onstop={async () => void (busy = false)}
    onpopout={() => {}}
  />
</div>

<style>
  .window {
    width: min(640px, 100%);
    padding: var(--space-5);
    background: var(--surface);
    border-radius: var(--r-xl);
    box-shadow: var(--window);
  }
</style>

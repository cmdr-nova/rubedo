<!-- A session's chat as the client draws it, reading the guide's fixture daemon. -->
<script lang="ts">
  import Chat from '../../src/lib/chat/Chat.svelte';
  import { sessions } from '../fixtures/data';

  let { session, height = 560 }: { session: string; height?: number } =
    $props();
</script>

<div class="window" style:height="{height}px">
  <Chat
    sessionId={session}
    session={sessions.find((item) => item.id === session)}
    windowId="guide-{session}"
    inline
  />
</div>

<style>
  .window {
    display: flex;
    width: min(680px, 100%);
    overflow: hidden;
    background: var(--surface);
    border-radius: var(--r-xl);
    box-shadow: var(--window);
  }
</style>

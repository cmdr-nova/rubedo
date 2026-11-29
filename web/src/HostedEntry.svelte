<script lang="ts">
  import App from './App.svelte';
  import Hosted from './lib/Hosted.svelte';

  let { invitation }: { invitation: string | null } = $props();
</script>

<Hosted {invitation}>
  {#snippet client()}
    <App />
  {/snippet}
</Hosted>

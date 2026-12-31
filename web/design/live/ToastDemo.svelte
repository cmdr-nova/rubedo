<script lang="ts">
  import Button from '../../src/lib/ui/parts/Button.svelte';
  import Toast from '../../src/lib/ui/parts/Toast.svelte';
  import Row from './Row.svelte';

  let shown = $state<'ready' | 'asks' | 'running' | 'copied' | 'failed' | null>(
    null,
  );
</script>

<Row>
  <Button icon="sparkles" onclick={() => (shown = 'ready')}>
    wrapped is ready
  </Button>
  <Button icon="archive" onclick={() => (shown = 'asks')}>two choices</Button>
  <Button icon="clock" onclick={() => (shown = 'running')}>progress</Button>
  <Button icon="copy" onclick={() => (shown = 'copied')}>copy a link</Button>
  <Button icon="circle-alert" onclick={() => (shown = 'failed')}>
    a failure
  </Button>
</Row>

{#if shown === 'ready'}
  <Toast
    icon="sparkles"
    title="your 2026 wrapped is ready ✧"
    desc="a little look back at the year, whenever you like"
    action={{ label: 'open', run: () => {} }}
    ondismiss={() => (shown = null)}
  />
{:else if shown === 'asks'}
  <Toast
    icon="archive"
    title="Compress 4.3 GB of old transcripts?"
    desc="It runs in the background."
    action={{ label: 'compress', run: () => {} }}
    other={{ label: 'keep as they are', run: () => {} }}
    ondismiss={() => (shown = null)}
  />
{:else if shown === 'running'}
  <Toast
    icon="archive"
    title="Compressing old transcripts"
    progress={0.42}
    ondismiss={() => (shown = null)}
  />
{:else if shown === 'copied'}
  <Toast
    icon="circle-check"
    tone="success"
    title="link copied"
    seconds={4}
    ondismiss={() => (shown = null)}
  />
{:else if shown === 'failed'}
  <Toast
    icon="circle-alert"
    tone="danger"
    title="could not reach valefar"
    desc="the daemon did not answer in 10 seconds. it will retry."
    ondismiss={() => (shown = null)}
  />
{/if}

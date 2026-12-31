<!--
  Asks whether to compress the transcripts saved before the daemon compressed
  them, then shows how far that has got. Closing the question means later: the
  next page load asks again.
-->
<script lang="ts">
  import { bytesText } from '../ui/format';
  import Toast from '../ui/parts/Toast.svelte';
  import {
    choose,
    offerCompression,
    oldTranscripts,
  } from './old-transcripts.svelte';

  let {
    online,
    quiet,
  }: {
    online: boolean;
    /** Another toast has the corner. */
    quiet: boolean;
  } = $props();

  let offered = false;
  $effect(() => {
    if (!online || offered) return;
    offered = true;
    void offerCompression();
  });

  const state = $derived(oldTranscripts.state);
  const ondismiss = () => (oldTranscripts.shown = null);
  const keep = { label: 'keep as they are', run: () => void choose('keep') };
</script>

{#if state && !quiet}
  {#if oldTranscripts.shown === 'ask'}
    <Toast
      icon="archive"
      title="Compress {bytesText(state.old_bytes)} of old transcripts?"
      desc="It runs in the background."
      action={{ label: 'compress', run: () => void choose('compress') }}
      other={keep}
      {ondismiss}
    />
  {:else if oldTranscripts.shown === 'running'}
    <Toast
      icon="archive"
      title="Compressing {bytesText(state.old_bytes)} of old transcripts"
      progress={state.percent / 100}
      {ondismiss}
    />
  {:else if oldTranscripts.shown === 'failed'}
    <Toast
      icon="triangle-alert"
      tone="danger"
      title="Compressing old transcripts stopped at {state.percent}%"
      desc={state.failure?.detail}
      action={{ label: 'try again', run: () => void choose('compress') }}
      other={keep}
      {ondismiss}
    />
  {:else if oldTranscripts.shown === 'finished'}
    <Toast
      icon="circle-check"
      tone="success"
      title="Old transcripts compressed"
      desc="They take {bytesText(state.saved_bytes)} less."
      seconds={10}
      {ondismiss}
    />
  {:else if oldTranscripts.shown === 'refused'}
    <Toast
      icon="triangle-alert"
      tone="danger"
      title="Your answer was not saved"
      desc="Old transcripts are as they were."
      action={{ label: 'try again', run: () => (oldTranscripts.shown = 'ask') }}
      ondismiss={() => {
        if (oldTranscripts.shown === 'refused') ondismiss();
      }}
    />
  {/if}
{/if}

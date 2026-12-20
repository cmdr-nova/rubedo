<script lang="ts">
  import {
    shareSpec,
    shareSummary,
    shareText,
  } from '../../src/lib/usage/recap';
  import ShareCard from '../../src/lib/ui/parts/ShareCard.svelte';
  import { wrapped } from '../fixtures/stats';

  const summary = shareSummary(wrapped)!;
</script>

<div class="frame">
  <ShareCard
    spec={shareSpec(summary)}
    label={summary.alt}
    filename="albedo-wrapped-2026.png"
    text={shareText(summary)}
  />
</div>

<style>
  .frame {
    width: min(720px, 100%);
  }
</style>

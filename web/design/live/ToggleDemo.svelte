<script lang="ts">
  import Button from '../../src/lib/ui/parts/Button.svelte';
  import Row from './Row.svelte';

  let pinned = $state(true);
  let follow = $state(false);
  let wrap = $state(false);
</script>

<Row>
  <Button icon="pin" pressed={pinned} onclick={() => (pinned = !pinned)}>
    pinned
  </Button>
  <Button icon="eye" pressed={follow} onclick={() => (follow = !follow)}>
    follow
  </Button>
  <Button
    variant="ghost"
    icon="wrap-text"
    label="wrap lines"
    pressed={wrap}
    onclick={() => (wrap = !wrap)}
  />
</Row>

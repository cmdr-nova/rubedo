<script lang="ts">
  import Icon from '../../src/lib/ui/foundation/Icon.svelte';
  import Badge from '../../src/lib/ui/parts/Badge.svelte';
  import Row from './Row.svelte';
</script>

<Row>
  <Badge>draft</Badge>
  <Badge tone="accent">new</Badge>
  <Badge tone="success"><Icon name="check" size={12} />merged</Badge>
  <Badge tone="warning">stale</Badge>
  <Badge tone="danger" dot>failed</Badge>
  <Badge>3</Badge>
  <span class="unread-dot" role="img" aria-label="unread"></span>
</Row>

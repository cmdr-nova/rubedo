<script lang="ts">
  import Button from '../../src/lib/ui/parts/Button.svelte';
  import Row from './Row.svelte';
</script>

<Row>
  <Button variant="primary" icon="plus">new session</Button>
  <Button>open <kbd>⌘K</kbd></Button>
  <Button variant="ghost">cancel</Button>
  <Button variant="danger" icon="archive">archive</Button>
  <Button icon="settings" label="settings" />
</Row>

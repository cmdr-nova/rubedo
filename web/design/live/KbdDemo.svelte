<!-- Keys as the client draws them: app.css styles every kbd. -->
<script lang="ts">
  import Button from '../../src/lib/ui/parts/Button.svelte';
  import Row from './Row.svelte';
</script>

<Row>
  <span><kbd>⌘</kbd> <kbd>K</kbd></span>
  <span><kbd>⇧</kbd> <kbd>↵</kbd></span>
  <kbd>esc</kbd>
  <kbd>/</kbd>
  <Button aria-keyshortcuts="Meta+K">search <kbd>⌘K</kbd></Button>
</Row>

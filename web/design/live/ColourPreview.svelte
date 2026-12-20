<!-- A few parts on the palette in use, to watch it as the seeds change. -->
<script lang="ts">
  import Icon from '../../src/lib/ui/foundation/Icon.svelte';
  import Badge from '../../src/lib/ui/parts/Badge.svelte';
  import Button from '../../src/lib/ui/parts/Button.svelte';
  import Checkbox from '../../src/lib/ui/parts/Checkbox.svelte';
  import InputGroup from '../../src/lib/ui/parts/InputGroup.svelte';
  import Switch from '../../src/lib/ui/parts/Switch.svelte';
</script>

<div class="preview">
  <div class="row">
    <Button variant="primary" icon="plus">new session</Button>
    <Button>open <kbd>⌘K</kbd></Button>
    <Badge tone="accent">new</Badge>
    <Badge tone="success"><Icon name="check" size={12} />passed</Badge>
    <Badge tone="danger">failed</Badge>
  </div>
  <InputGroup>
    <Icon name="search" />
    <input placeholder="filter sessions" aria-label="filter sessions" />
    <kbd>/</kbd>
  </InputGroup>
  <div class="row">
    <Checkbox checked>collapse traces</Checkbox>
    <Switch checked aria-label="animate faces" />
    <Switch aria-label="blink cursor" />
    <span class="kaomoji face">(・ω・)ノ</span>
    <span class="muted">muted words</span>
  </div>
</div>

<style>
  .preview {
    display: grid;
    gap: 14px;
    width: 100%;
  }
  .row {
    display: flex;
    flex-wrap: wrap;
    align-items: center;
    gap: var(--space-4);
  }
  .face {
    color: var(--agent);
  }
  .muted {
    color: var(--muted);
  }
</style>

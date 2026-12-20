<script lang="ts">
  import Icon from '../../src/lib/ui/foundation/Icon.svelte';
  import Button from '../../src/lib/ui/parts/Button.svelte';
  import InputGroup from '../../src/lib/ui/parts/InputGroup.svelte';
  import Row from './Row.svelte';

  let shown = $state(false);
</script>

<Row>
  <InputGroup style="width: 260px">
    <Icon name="search" />
    <input placeholder="filter sessions" aria-label="filter sessions" />
    <kbd>/</kbd>
  </InputGroup>
  <InputGroup style="width: 320px">
    <span class="addon">https://</span>
    <input value="albedo.example" aria-label="address" />
    <Button size="sm" icon="copy">copy</Button>
  </InputGroup>
  <InputGroup style="width: 220px">
    <Icon name="key-round" />
    <input
      type={shown ? 'text' : 'password'}
      value="sk-albedo"
      aria-label="api key"
    />
    <Button
      size="sm"
      variant="ghost"
      icon="eye"
      label="show the key"
      pressed={shown}
      onclick={() => (shown = !shown)}
    />
  </InputGroup>
</Row>

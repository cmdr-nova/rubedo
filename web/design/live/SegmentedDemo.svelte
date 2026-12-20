<script lang="ts">
  import Segmented from '../../src/lib/ui/parts/Segmented.svelte';
  import Row from './Row.svelte';

  let effort = $state('high');
  let mode = $state('light');
</script>

<Row>
  <Segmented
    label="reasoning"
    bind:value={effort}
    options={[
      { value: 'low', label: 'low' },
      { value: 'high', label: 'high' },
      { value: 'max', label: 'max' },
    ]}
  />
  <Segmented
    label="appearance"
    size="sm"
    bind:value={mode}
    options={[
      { value: 'light', label: 'light', icon: 'sun' },
      { value: 'dark', label: 'dark', icon: 'moon' },
    ]}
  />
</Row>

<script lang="ts">
  import Checkbox from '../../src/lib/ui/parts/Checkbox.svelte';
  import State from './State.svelte';
  import States from './States.svelte';
</script>

<States>
  <State label="off"><Checkbox aria-label="off" /></State>
  <State label="on"><Checkbox checked aria-label="on" /></State>
  <State label="some"><Checkbox indeterminate aria-label="some" /></State>
  <State label="disabled"><Checkbox disabled aria-label="disabled" /></State>
</States>

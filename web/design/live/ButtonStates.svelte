<script lang="ts">
  import Button from '../../src/lib/ui/parts/Button.svelte';
  import State from './State.svelte';
  import States from './States.svelte';
</script>

<States>
  <State label="small · 24"><Button size="sm" icon="copy">copy</Button></State>
  <State label="large · 40">
    <Button size="lg" variant="primary">sign in</Button>
  </State>
  <State label="busy"><Button variant="primary" busy>signing in</Button></State>
  <State label="disabled">
    <Button variant="primary" disabled>send</Button>
  </State>
  <State label="danger, solid">
    <Button variant="danger" solid>delete forever</Button>
  </State>
  <State label="a link that looks like one">
    <Button href="#/foundations/words">read the words</Button>
  </State>
</States>

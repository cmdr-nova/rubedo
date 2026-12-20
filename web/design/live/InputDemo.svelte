<script lang="ts">
  import Input from '../../src/lib/ui/parts/Input.svelte';
  import Row from './Row.svelte';
</script>

<Row>
  <Input
    style="width: 240px"
    placeholder="name this session"
    aria-label="session name"
  />
  <Input style="width: 200px" value="design system" aria-label="session name" />
  <Input
    style="width: 220px"
    mono
    value="~/Developer/albedo"
    aria-label="path"
  />
  <Input
    style="width: 160px"
    value="read only"
    readonly
    aria-label="read only"
  />
  <Input
    style="width: 160px"
    size="sm"
    placeholder="small · 24"
    aria-label="small"
  />
</Row>

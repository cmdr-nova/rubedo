<script lang="ts">
  import Combobox from '../../src/lib/ui/parts/Combobox.svelte';
  import Row from './Row.svelte';

  type Place = { name: string; path: string };
  const recent: Place[] = [
    { name: 'albedo', path: '~/Developer/albedo' },
    { name: 'llama-cpp-bonsai', path: '~/Developer/llama-cpp-bonsai' },
  ];
  const here: Place[] = [
    { name: 'wisp.place-monorepo', path: '~/Developer/wisp.place-monorepo' },
    { name: 'atproto', path: '~/Developer/atproto' },
    { name: 'fleet', path: '~/fleet' },
  ];
  let value = $state('');
  let query = $state('');
  const matches = (places: Place[]) =>
    places.filter((place) => place.name.includes(query.trim().toLowerCase()));
</script>

<Row column>
  <Combobox
    label="workspace"
    placeholder="pick a workspace"
    icon="folder"
    none="no workspace matches"
    bind:value
    bind:query
    key={(place) => place.path}
    text={(place) => place.name}
    groups={[
      { id: 'recent', label: 'recent', items: matches(recent) },
      { id: 'here', label: 'on this machine', items: matches(here) },
    ]}
  >
    {#snippet row(place)}
      <span class="title">{place.name}</span>
      <span class="path">{place.path}</span>
    {/snippet}
  </Combobox>
</Row>

<style>
  .title {
    display: block;
  }
  .path {
    display: block;
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--ui-scale));
  }
</style>

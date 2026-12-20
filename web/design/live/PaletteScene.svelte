<!-- The command palette, finding the guide daemon's sessions and a few commands. -->
<script lang="ts">
  import Palette, { type Item } from '../../src/lib/Palette.svelte';
  import { sessions } from '../../src/lib/sessions/sessions.svelte';
  import { ago } from '../../src/lib/ui/format';
  import Button from '../../src/lib/ui/parts/Button.svelte';

  let open = $state(false);

  const commands: Item[] = [
    ['session', 'new', 'S'],
    ['terminal', 'new', 'T'],
    ['board', 'new', 'B'],
    ['settings', 'open', '⌘,'],
    ['theme', 'dark', ''],
  ].map(([category, label, hint]) => ({
    key: `${category}:${label}`,
    kind: 'command',
    category,
    label,
    hint,
    run: () => {},
  }));

  function search(query: string): Item[] {
    const words = query.trim().toLowerCase();
    const found: Item[] = sessions.list.map((session) => ({
      key: session.id,
      kind: 'session',
      category: 'session',
      label: session.name,
      detail: `${session.workspace.split('/').pop()} · ${ago(session.activity_at)}`,
      run: () => {},
    }));
    return [...found, ...commands].filter((item) =>
      `${item.category} ${item.label}`.includes(words),
    );
  }
</script>

<Button onclick={() => (open = true)}>open the palette <kbd>⌘K</kbd></Button>
{#if open}
  <Palette
    placeholder="open a session or run a command…"
    {search}
    filterDefaults={sessions.defaults}
    onclose={() => (open = false)}
  />
{/if}

<!-- Code as a reply carries it: fenced blocks, highlighted, with copy. -->
<script lang="ts">
  import Markdown from '../../src/lib/chat/Markdown.svelte';

  const text = [
    'the ring is one rule now:',
    '',
    '```css',
    '/* one ring for everything that takes focus */',
    ':focus-visible {',
    '  outline: var(--ring);',
    '  outline-offset: var(--ring-offset);',
    '}',
    '```',
    '',
    'and the gate passes:',
    '',
    '```sh',
    '$ nix develop -c ./test.sh',
    'ok   apps/albedo      412 tests   3m 10s',
    'ok   web              188 tests     41s',
    'GATE: PASS',
    '```',
  ].join('\n');
</script>

<div class="window"><Markdown {text} /></div>

<style>
  .window {
    width: min(680px, 100%);
    padding: var(--space-6) var(--space-7);
    font-size: calc(var(--type-xl) * var(--canvas-scale));
    background: var(--surface);
    border-radius: var(--r-xl);
    box-shadow: var(--window);
  }
</style>

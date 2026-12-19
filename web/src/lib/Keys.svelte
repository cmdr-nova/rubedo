<script lang="ts">
  import Gesture, { drawn } from './Gesture.svelte';
  import {
    boardJumpKey,
    canvasKeys,
    command,
    commandsKey,
    option,
    redo,
    shortcut,
  } from './ui/keys';

  // Every key the board answers, grouped, for `?`: the palette lists the
  // commands with their keys too, the canvas's view bar its gestures. Keep
  // it in step with App.svelte's keydown.
  const groups: { name: string; keys: [string[], string][] }[] = [
    {
      name: 'panes',
      keys: [
        [['click'], 'a header selects its section, group or canvas'],
        [[option('←→↑↓'), 'HJKL'], 'select the window that way'],
        [['Ctrl', 'right-drag'], 'resize a tiled column or stacked window'],
        [['enter'], 'type in it'],
        [[option('⇧←→↑↓'), 'HJKL'], 'move it'],
        [[option('⌃←→↑↓'), 'HJKL'], 'swap a window'],
        [[option('/')], 'pick a window by letter'],
        [[option('P'), '←→↑↓'], 'preselect where the next one goes'],
        [['W'], 'close it, with everything in it'],
        [[option('+'), '−', '0'], 'a window’s text zoom'],
        [[option('⇧F')], 'focus it: it fills the board, or goes back'],
        [[option('esc')], 'leave a terminal'],
        [['esc'], 'let go of picks, preselection, focus'],
      ],
    },
    {
      name: 'columns',
      keys: [
        [[option('R'), '⇧R'], 'next, previous width: ⅓, ½, ⅔ of the view'],
        [[option('F')], 'maximize the column, or put its width back'],
        [[option('C'), '⌃C'], 'center the column, or every column in view'],
        [
          [option(','), '.'],
          'consume the window to the right, expel the bottom one',
        ],
        [
          [option('['), ']'],
          'the window out to its own column, or alone, into the next',
        ],
      ],
    },
    {
      name: 'new',
      keys: [
        [['S'], 'session'],
        [['T'], 'terminal, beside the selected window'],
        [['N'], 'note'],
        [['B'], 'board'],
      ],
    },
    {
      name: 'sections',
      keys: [
        [[command, 'click'], 'pick a title bar, header or canvas'],
        [[option('G')], 'make a section of the picked'],
      ],
    },
    {
      name: 'boards',
      keys: [
        [['{', '}'], 'previous, next board'],
        [[boardJumpKey('1'), '…', '9'], 'jump to that board'],
        [['F2'], 'rename it'],
        [['⇧W'], 'close its tab'],
        [[shortcut('Z'), redo], 'undo, redo a layout change'],
      ],
    },
    {
      name: 'canvas',
      keys: canvasKeys
        .filter(({ where }) => where !== 'bar')
        .map(({ keys, does }) => [keys, does]),
    },
    {
      name: 'everywhere',
      keys: [
        [[shortcut('K')], 'search: > commands, @ sessions'],
        [[commandsKey], 'commands'],
        [['['], 'sessions'],
        [['/'], 'filter sessions'],
        [['A'], 'artifacts'],
        [['R'], 'refresh sessions'],
        [[shortcut(',')], 'settings'],
        [['?'], 'these keys'],
      ],
    },
  ];
</script>

<div class="groups">
  {#each groups as group (group.name)}
    <section>
      <h3>{group.name}</h3>
      <dl>
        {#each group.keys as [keys, does] (does)}
          <dt>
            {#each keys as key, at (at)}
              <kbd>
                {#if drawn(key)}<Gesture kind={key} />{:else}{key}{/if}
              </kbd>
            {/each}
          </dt>
          <dd>{does}</dd>
        {/each}
      </dl>
    </section>
  {/each}
</div>

<style>
  .groups {
    columns: 2;
    column-gap: var(--space-7);
  }
  section {
    break-inside: avoid;
    margin-bottom: var(--space-6);
  }
  h3 {
    margin: 0 0 var(--space-3);
    color: var(--muted);
    font-size: calc(var(--type-sm) * var(--ui-scale));
    font-weight: var(--weight-strong);
  }
  dl {
    display: grid;
    grid-template-columns: 96px 1fr;
    align-items: center;
    gap: var(--space-3) var(--space-5);
    margin: 0;
  }
  dt {
    display: flex;
    gap: 2px;
    justify-content: flex-end;
  }
  dd {
    margin: 0;
    font-size: calc(var(--type-md) * var(--ui-scale));
    line-height: 1.3;
  }
  kbd {
    white-space: nowrap;
  }
  kbd :global(svg) {
    display: block;
  }
  @media (max-width: 760px) {
    .groups {
      columns: 1;
    }
  }
</style>

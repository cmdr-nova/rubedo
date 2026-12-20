<script lang="ts">
  import CountUp from '../../src/lib/ui/parts/CountUp.svelte';
  import Story from '../../src/lib/ui/parts/Story.svelte';
  import StoryCard from '../../src/lib/ui/parts/StoryCard.svelte';

  const cards = [
    {
      kicker: 'you said',
      count: 7207,
      unit: 'messages',
      line: 'and i answered with 15,424 turns.',
      kaomoji: '( ˘▽˘)っ♨',
    },
    {
      kicker: 'longest streak',
      count: 59,
      unit: 'days in a row',
      line: 'what happened on november 5?',
      kaomoji: '(⊙_⊙)',
    },
    {
      kicker: 'it takes a village',
      count: 914,
      unit: 'subagents spawned',
      line: 'a whole family tree of little helpers.',
      kaomoji: 'ʕ•ᴥ•ʔ',
    },
  ] as const;
  let index = $state(0);
</script>

<div class="frame">
  <Story
    count={cards.length}
    bind:index
    seconds={() => 6}
    label="a story of three cards"
  >
    {#snippet card(at)}
      {@const shown = cards[at]}
      <StoryCard
        kicker={shown.kicker}
        unit={shown.unit}
        kaomoji={shown.kaomoji}
        tone={at === 1 ? ['danger', 'warning'] : ['accent', 'you']}
      >
        {#snippet headline()}<CountUp value={shown.count} />{/snippet}
        <p>{shown.line}</p>
      </StoryCard>
    {/snippet}
  </Story>
</div>

<style>
  .frame {
    width: min(360px, 100%);
    height: 560px;
    background: var(--surface);
    border-radius: var(--r-xl);
    box-shadow: var(--window);
    overflow: hidden;
  }
</style>

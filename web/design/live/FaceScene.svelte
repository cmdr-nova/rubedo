<!-- albedo's face: what a busy session plays for its phase, and what a
     finished turn shows for how it went. -->
<script lang="ts">
  import LiveFace from '../../src/lib/LiveFace.svelte';
  import { face, type Mood } from '../../src/lib/transcript/moods';
  import { sessions } from '../fixtures/data';
  import State from './State.svelte';
  import States from './States.svelte';

  const busy = [
    'preparing',
    'thinking',
    'responding',
    'working-face',
    'compacting',
    'stopping',
  ].map((id) => sessions.find((session) => session.id === id));
  const ends: Mood[] = ['quick', 'done', 'long', 'tired', 'failed', 'stopped'];
</script>

<States>
  {#each busy as session (session?.id)}
    <State
      label={session?.id === 'working-face' ? 'working' : (session?.id ?? '')}
    >
      <span class="face"><LiveFace {session} /></span>
    </State>
  {/each}
  {#each ends as mood (mood)}
    <State label="a turn {mood}">
      <span class="face kaomoji">{face(mood, 7)}</span>
    </State>
  {/each}
</States>

<style>
  .face {
    color: var(--agent);
    font-size: 18px;
  }
</style>

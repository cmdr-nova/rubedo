<!-- A turn on the board: the session rail beside a chat that waits on a question. -->
<script lang="ts">
  import Rail from '../../src/lib/Rail.svelte';
  import ChatScene from './ChatScene.svelte';
</script>

<div class="frame">
  <div class="rail"><Rail onnew={() => {}} /></div>
  <div class="board"><ChatScene session="fields" height={620} /></div>
</div>

<style>
  .frame {
    display: flex;
    width: 100%;
    overflow: hidden;
    border-radius: var(--r-xl);
    box-shadow: inset 0 0 0 1px var(--line);
    container-type: inline-size;
  }
  .rail {
    display: flex;
    flex: none;
    flex-direction: column;
    width: 264px;
    background: var(--rail);
  }
  .board {
    display: flex;
    flex: 1;
    justify-content: center;
    min-width: 0;
    padding: var(--space-5);
    background: var(--ground);
  }
  @container (max-width: 640px) {
    .rail {
      display: none;
    }
    .board {
      padding: 0;
    }
  }
</style>

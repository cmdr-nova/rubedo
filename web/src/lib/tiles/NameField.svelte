<script lang="ts">
  import Input from '../ui/parts/Input.svelte';

  // A name typed in place: Enter or leaving it keeps what it says, Esc keeps
  // the old one, and an empty name clears it.
  let {
    value,
    placeholder,
    label,
    ondone,
  }: {
    value: string;
    placeholder: string;
    label: string;
    ondone: (name: string | null) => void;
  } = $props();

  let done = false;

  function finish(event: KeyboardEvent | FocusEvent) {
    if (
      event instanceof KeyboardEvent &&
      event.key !== 'Enter' &&
      event.key !== 'Escape'
    )
      return;
    if (done) return;
    done = true;
    ondone(
      event instanceof KeyboardEvent && event.key === 'Escape'
        ? null
        : (event.currentTarget as HTMLInputElement).value.trim(),
    );
  }
</script>

<span class="name-field">
  <Input
    size="sm"
    class="nodrag"
    {value}
    {placeholder}
    aria-label={label}
    onkeydown={finish}
    onblur={finish}
    {@attach (field: HTMLInputElement) => {
      field.focus();
      field.select();
    }}
  />
</span>

<style>
  /* The words stay where the name's were: the field hangs out by its padding. */
  .name-field {
    display: flex;
    flex: 1;
    min-width: 0;
    margin-inline-start: -8px;
  }
</style>

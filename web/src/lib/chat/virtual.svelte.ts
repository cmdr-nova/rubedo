import { untrack } from 'svelte';
import {
  Virtualizer,
  elementScroll,
  observeElementOffset,
  observeElementRect,
  type VirtualItem,
  type VirtualizerOptions,
} from '@tanstack/virtual-core';

type Options = Omit<
  VirtualizerOptions<HTMLElement, HTMLElement>,
  | 'getScrollElement'
  | 'scrollToFn'
  | 'observeElementRect'
  | 'observeElementOffset'
  | 'onChange'
> & { scroller: HTMLElement | undefined };

/**
 * A TanStack virtualizer read through runes. `options` is read again
 * whenever what it reads changes, before the DOM updates, so rows added
 * above keep the place of the rows drawn before them; `items` and `size`
 * change with the scroll position and measured heights.
 */
export class VirtualList {
  readonly virtualizer: Virtualizer<HTMLElement, HTMLElement>;
  #version = $state(0);

  constructor(options: () => Options) {
    const settings = (): VirtualizerOptions<HTMLElement, HTMLElement> => {
      const { scroller, ...rest } = options();
      return {
        ...rest,
        getScrollElement: () => scroller ?? null,
        scrollToFn: elementScroll,
        observeElementRect,
        observeElementOffset,
        onChange: () => this.#version++,
      };
    };
    this.virtualizer = new Virtualizer(untrack(settings));
    $effect.pre(() => {
      this.virtualizer.setOptions(settings());
      untrack(() => this.#version++);
    });
    $effect(() => this.virtualizer._didMount());
    // After the DOM updates: takes the scroll element and applies the scroll
    // a change of rows held back for it.
    $effect(() => {
      void this.#version;
      this.virtualizer._willUpdate();
    });
  }

  get items(): VirtualItem[] {
    void this.#version;
    return this.virtualizer.getVirtualItems();
  }

  get size(): number {
    void this.#version;
    return this.virtualizer.getTotalSize();
  }

  /** Attach to each row, which carries `data-index`, to measure it as it draws and resizes. */
  measure = (row: HTMLElement) => {
    this.virtualizer.measureElement(row);
    // tanstack skips measuring a new row while the reader scrolls and waits for
    // its resize observer. a row dropped before that fires keeps its estimate,
    // which can flip the drawn range back and forth every frame.
    if (row.isConnected)
      this.virtualizer.resizeItem(Number(row.dataset.index), row.offsetHeight);
  };
}

/** How far the chat's top edge is into the row at its top. */
export interface Place {
  /** The fraction of the row above the edge. */
  share: number;
  /** The thread pixels of the row above the edge. */
  offset: number;
  /** The thread's width when the place was read. */
  width: number;
}

/** The place of a row whose box starts at `top` and is `height` tall, under an edge at `edge`. */
export function placeOf(
  row: { top: number; height: number },
  edge: number,
  zoom: number,
  width: number,
): Place {
  return {
    share: (edge - row.top) / row.height,
    offset: (edge - row.top) / zoom,
    width,
  };
}

/**
 * The scroll, in thread pixels, that puts the edge back at `place` in a row
 * now at `row`. A row that grew or shrank keeps the edge as many pixels in,
 * so only what follows it moves. A thread of another width rewraps, so the
 * edge stays as far through the row instead.
 */
export function holdBy(
  place: Place,
  row: { top: number; height: number },
  edge: number,
  zoom: number,
  width: number,
): number {
  if (width !== place.width)
    return (row.top + place.share * row.height - edge) / zoom;
  return (row.top - edge) / zoom + place.offset;
}

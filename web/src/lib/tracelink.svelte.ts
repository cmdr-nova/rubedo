// The tool call a trace and its chat point at together, by its transcript
// entry. Hovering a call in either lights it in both and the canvas ties
// them with a line; picking one in the trace opens it in the chat.
export const traceLink = $state<{
  entry: string | null;
  reveal: string | null;
}>({ entry: null, reveal: null });

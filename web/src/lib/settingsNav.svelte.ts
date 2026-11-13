// A one-shot request to open Settings on a section (the palette's
// 'MCP servers', an extension page's [open extensions] from elsewhere).
// Settings consumes it in an effect and clears it.
export const settingsNav = $state<{ request: string | null }>({
  request: null,
});

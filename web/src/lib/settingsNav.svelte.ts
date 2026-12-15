// A one-shot request to open Settings on a section (the palette's
// 'MCP servers', an extension page's [open extensions] from elsewhere).
// `board` names the board whose settings window consumes it; null targets the
// standalone settings dialog (the phone sheet). Settings consumes it in an
// effect and clears it.
export const settingsNav = $state<{
  request: { section: string; board: string | null } | null;
}>({
  request: null,
});

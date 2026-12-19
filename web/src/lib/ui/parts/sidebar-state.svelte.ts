// The folded state of each surface's sidebar, shared by Sidebar and
// SidebarToggle. Folding is a preference kept per surface name and survives
// reloads; an overlay's open state belongs to one sidebar, keyed by its id.
import { prefs } from '../prefs.svelte';

/** Sidebars that float over their content right now, by the aside's id. */
export const overlays = $state<Record<string, { open: boolean }>>({});

export function sidebarFolded(name: string): boolean {
  return prefs.folded[name] === true;
}

/** Whether the sidebar `id` shows: an overlay when open, otherwise when `name` is not folded. */
export function sidebarShown(name: string, id: string): boolean {
  const overlay = overlays[id];
  return overlay ? overlay.open : !sidebarFolded(name);
}

/** Opens or closes the overlay `id`, or folds and unfolds the surface `name`. */
export function toggleSidebar(name: string, id: string) {
  const overlay = overlays[id];
  if (overlay) overlay.open = !overlay.open;
  else prefs.folded = { ...prefs.folded, [name]: !sidebarFolded(name) };
}

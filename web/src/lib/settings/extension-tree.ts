import type { GlobalExtension } from '../api';

export type ExtensionBranch = {
  item: GlobalExtension;
  children: ExtensionBranch[];
  additional: string[];
  context: boolean;
};

/** Each extension appears once, below its deepest installed requirement, so
 * a requirement that itself needs another (files needs run, which needs
 * python) shows as a further thread level rather than a note. `additional`
 * keeps only requirements the thread above does not already show; a visited
 * set terminates cycles. */
export function extensionTree(items: GlobalExtension[], query: string): { roots: ExtensionBranch[]; matches: number } {
  const byId = new Map(items.map((item) => [item.id, item]));
  const installed = (item: GlobalExtension) => (item.requires ?? []).filter((id) => id !== item.id && byId.has(id));
  // Longest requirement chain below each extension; an edge back into the
  // chain being measured (a cycle) counts as nothing.
  const depths = new Map<string, number>();
  const measuring = new Set<string>();
  function depth(item: GlobalExtension): number {
    const known = depths.get(item.id);
    if (known !== undefined) return known;
    if (measuring.has(item.id)) return -1;
    measuring.add(item.id);
    const value = Math.max(-1, ...installed(item).map((id) => depth(byId.get(id)!))) + 1;
    measuring.delete(item.id);
    depths.set(item.id, value);
    return value;
  }
  const children = new Map<string, GlobalExtension[]>();
  const roots: GlobalExtension[] = [];
  for (const item of items) {
    let parent: string | undefined;
    for (const id of installed(item)) if (parent === undefined || depth(byId.get(id)!) > depth(byId.get(parent)!)) parent = id;
    if (parent) {
      const siblings = children.get(parent) ?? [];
      siblings.push(item);
      children.set(parent, siblings);
    } else roots.push(item);
  }
  const visited = new Set<string>();
  const needle = query.trim().toLowerCase();
  let matches = 0;
  function visit(item: GlobalExtension, above: string[]): ExtensionBranch | null {
    if (visited.has(item.id)) return null;
    visited.add(item.id);
    const descendants = (children.get(item.id) ?? []).map((child) => visit(child, [...above, item.id])).filter((child) => child !== null);
    const match = `${item.id} ${item.description}`.toLowerCase().includes(needle);
    if (match) matches++;
    if (!match && !descendants.length) return null;
    return { item, children: descendants, additional: (item.requires ?? []).filter((id) => !above.includes(id)), context: !match };
  }
  const result = roots.map((item) => visit(item, [])).filter((branch) => branch !== null);
  for (const item of items) {
    if (!visited.has(item.id)) {
      const branch = visit(item, []);
      if (branch) result.push(branch);
    }
  }
  return { roots: result, matches };
}

import type { Session } from './api';

// The agents of a family as a list below one session and as a tree, with
// nothing but the sessions themselves to go on, and the two things that go
// with a tree in a window: how often to read it and how big its window may grow.

const oldestFirst = (a: Session, b: Session) => (a.created_at ?? '').localeCompare(b.created_at ?? '') || a.id.localeCompare(b.id);

function childrenOf(family: Session[]): Map<string, Session[]> {
  const children = new Map<string, Session[]>();
  for (const session of [...family].sort(oldestFirst)) {
    if (!session.parent_id) continue;
    children.set(session.parent_id, [...(children.get(session.parent_id) ?? []), session]);
  }
  return children;
}

/** Every agent below a session, depth first, oldest first. */
export function descendants(family: Session[], id: string): Session[] {
  const children = childrenOf(family);
  const found: Session[] = [];
  const walk = (parent: string) => {
    for (const child of children.get(parent) ?? []) {
      found.push(child);
      walk(child.id);
    }
  };
  walk(id);
  return found;
}

/**
 * How soon a family is read again, in ms: closely while an agent works or its
 * root has a turn in hand (that is when agents are started), and rarely at
 * rest. The events socket follows only roots, so a family is polled.
 */
export const FAMILY_MS = { working: 2000, turn: 3000, agents: 6000, none: 30_000, retry: 6000 };

export function familyDelay(family: Session[], rootId: string, working: (session: Session) => boolean, rootWorking: boolean): number {
  // The family holds its root, whose turn is the `turn` pace and not an agent working.
  const agents = family.filter((session) => session.id !== rootId);
  if (agents.some(working)) return FAMILY_MS.working;
  if (rootWorking) return FAMILY_MS.turn;
  return agents.length ? FAMILY_MS.agents : FAMILY_MS.none;
}

/**
 * The family without the agents that are not working: the ones with no turn
 * running and none working below them. The root stays, and an agent that is
 * not working but has one working below it stays too, so each shown agent
 * still hangs from its parent.
 */
export function withoutInactive(family: Session[], rootId: string, working: (session: Session) => boolean): Session[] {
  const children = childrenOf(family);
  const kept = new Set<string>();
  const visit = (session: Session): boolean => {
    let keep = session.id === rootId || working(session);
    for (const child of children.get(session.id) ?? []) if (visit(child)) keep = true;
    if (keep) kept.add(session.id);
    return keep;
  };
  const root = family.find((session) => session.id === rootId);
  if (root) visit(root);
  return family.filter((session) => kept.has(session.id));
}

/** A card is as wide as its text wants, between these, and every card in a column is as wide as the widest. */
export const CARD = { minWidth: 176, maxWidth: 340, height: 74, gapX: 56, gapY: 14 };

export type Placed = { session: Session; x: number; y: number; width: number };
export type Link = { id: string; to: string; d: string };

/**
 * Which agents a tree has and where they sit, as text: it changes when an
 * agent starts, goes or moves, and not when one only does something else, so
 * a view that keeps the tree in sight can move on it alone.
 */
export const shapeOf = (nodes: Placed[]): string => nodes.map((node) => `${node.session.id}@${node.x},${node.y},${node.width}`).join(' ');

/**
 * The family as a tree growing right: a column per generation, each parent
 * level with the middle of its children, leaves one row apart. The cards
 * start at the origin and `width` by `height` just holds them, so the view
 * decides the room around. `wanted` says how wide a session's card would
 * like to be, which only the view can measure.
 */
export function layoutTree(
  family: Session[],
  rootId: string,
  wanted: (session: Session) => number = () => CARD.minWidth,
): { nodes: Placed[]; links: Link[]; width: number; height: number } {
  const root = family.find((session) => session.id === rootId);
  if (!root) return { nodes: [], links: [], width: 0, height: 0 };
  const children = childrenOf(family);
  const rows = new Map<string, number>();
  const depths = new Map<string, number>();
  const columns: number[] = [];
  let next = 0;
  const place = (session: Session, depth: number): number => {
    depths.set(session.id, depth);
    columns[depth] = Math.max(columns[depth] ?? CARD.minWidth, Math.min(CARD.maxWidth, Math.max(CARD.minWidth, Math.ceil(wanted(session)))));
    const below = children.get(session.id) ?? [];
    let row: number;
    if (below.length) {
      const placed = below.map((child) => place(child, depth + 1));
      row = (placed[0] + placed[placed.length - 1]) / 2;
    } else row = next++;
    rows.set(session.id, row);
    return row;
  };
  place(root, 0);

  const starts = columns.map((_, depth) => columns.slice(0, depth).reduce((total, width) => total + width + CARD.gapX, 0));
  const at = (session: Session): Placed => {
    const depth = depths.get(session.id)!;
    return { session, x: starts[depth], y: rows.get(session.id)! * (CARD.height + CARD.gapY), width: columns[depth] };
  };
  const nodes: Placed[] = [];
  const links: Link[] = [];
  const walk = (session: Session) => {
    const from = at(session);
    nodes.push(from);
    for (const child of children.get(session.id) ?? []) {
      const to = at(child);
      const start = { x: from.x + from.width, y: from.y + CARD.height / 2 };
      const end = { x: to.x, y: to.y + CARD.height / 2 };
      const middle = (start.x + end.x) / 2;
      links.push({ id: `${session.id}->${child.id}`, to: child.id, d: `M${start.x},${start.y} C${middle},${start.y} ${middle},${end.y} ${end.x},${end.y}` });
      walk(child);
    }
  };
  walk(root);
  return {
    nodes,
    links,
    width: Math.max(...nodes.map((node) => node.x + node.width)),
    height: Math.max(...nodes.map((node) => node.y)) + CARD.height,
  };
}

export interface Size {
  width: number;
  height: number;
}

export interface Box extends Size {
  x: number;
  y: number;
}

/** What the controls along a tree window's bottom edge take: 12 px from the edge and about 36 px tall. */
export const BAR = 48;

export interface View {
  x: number;
  y: number;
  k: number;
}

/**
 * Where a tree goes in a window of size `box` and how far it is scaled (between
 * `min` and `max`): centred, with `pad` around it and the controls' `bar` kept
 * clear along the bottom, so a card in the last row does not meet them.
 */
export function fitView(box: Size, tree: Size, pad: number, bar: number, min: number, max: number): View {
  const room = { width: box.width - pad * 2, height: box.height - pad * 2 - bar };
  const k = Math.max(min, Math.min(max, room.width / tree.width, room.height / tree.height));
  return { k, x: (box.width - tree.width * k) / 2, y: pad + (room.height - tree.height * k) / 2 };
}

/**
 * The size an agents window should be fitted to, or null to leave it. A window
 * is fitted only while it still has the size it was last fitted to (`fit`, kept
 * with the window); any other size is the person's, through a reload as much as
 * in the same sitting.
 */
export function refit(size: Size, fit: Size | undefined, want: Size): Size | null {
  if (!fit || size.width !== fit.width || size.height !== fit.height) return null;
  return want.width === fit.width && want.height === fit.height ? null : want;
}

/**
 * How far a window may grow from `box` toward `want`: into free room, stopping
 * `gap` short of a window beside it or below it, so a tree that grows does not
 * cover the chats opened from it. It never shrinks for a neighbour.
 */
export function growInto(box: Box, others: Box[], want: Size, gap: number): Size {
  let width = want.width;
  let height = want.height;
  for (const other of others) {
    const beside = other.x >= box.x + box.width && other.y < box.y + want.height && other.y + other.height > box.y;
    const below = other.y >= box.y + box.height && other.x < box.x + want.width && other.x + other.width > box.x;
    if (beside) width = Math.min(width, Math.max(box.width, other.x - gap - box.x));
    if (below) height = Math.min(height, Math.max(box.height, other.y - gap - box.y));
  }
  return { width, height };
}

// The agents tree is drawn from the family alone, so its order, rows and
// links are checked here: a card in the wrong row or a link to the wrong
// card is only visible in a browser with agents running.
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { stripTypeScriptTypes } from 'node:module';
import test from 'node:test';

const source = stripTypeScriptTypes(await readFile(new URL('../src/lib/agentTree.ts', import.meta.url), 'utf8'));
const { BAR, CARD, FAMILY_MS, descendants, familyDelay, fitView, growInto, hoverLineage, layoutTree, refit, shapeOf, withoutInactive } = await import(`data:text/javascript;base64,${Buffer.from(source).toString('base64')}`);

const agent = (id, parent_id, created_at) => ({ id, parent_id, created_at, name: id });
const family = [
  agent('root', null, '2026-10-23T10:00:00Z'),
  agent('b', 'root', '2026-10-23T10:02:00Z'),
  agent('a', 'root', '2026-10-23T10:01:00Z'),
  agent('a1', 'a', '2026-10-23T10:03:00Z'),
  agent('a2', 'a', '2026-10-23T10:04:00Z'),
];
const card = (placed, id) => placed.nodes.find((node) => node.session.id === id);
const row = (placed, id) => card(placed, id).y / (CARD.height + CARD.gapY);
const column = (placed, id) => card(placed, id).x / (CARD.minWidth + CARD.gapX);

test('lists the agents below a session depth first, oldest first, and no one else', () => {
  assert.deepEqual(descendants(family, 'root').map((session) => session.id), ['a', 'a1', 'a2', 'b']);
  assert.deepEqual(descendants(family, 'a').map((session) => session.id), ['a1', 'a2']);
  assert.deepEqual(descendants(family, 'b'), []);
});

test('puts each generation in a column and a parent level with the middle of its agents', () => {
  const placed = layoutTree(family, 'root');
  assert.deepEqual(['root', 'a', 'b', 'a1', 'a2'].map((id) => column(placed, id)), [0, 1, 1, 2, 2]);
  // Leaves a1, a2 and b take rows 0, 1 and 2; a sits between its two agents, root between a and b.
  assert.deepEqual(['a1', 'a2', 'b', 'a', 'root'].map((id) => row(placed, id)), [0, 1, 2, 0.5, 1.25]);
  assert.equal(placed.nodes.length, 5);
});

test('draws one link from each parent to each agent, joining the middles of their cards', () => {
  const placed = layoutTree(family, 'root');
  assert.deepEqual(placed.links.map((link) => link.id).sort(), ['a->a1', 'a->a2', 'root->a', 'root->b']);
  const link = placed.links.find((candidate) => candidate.id === 'root->b');
  const root = card(placed, 'root');
  const b = card(placed, 'b');
  assert.equal(link.to, 'b');
  assert.ok(link.d.startsWith(`M${root.x + root.width},${root.y + CARD.height / 2} `));
  assert.ok(link.d.endsWith(` ${b.x},${b.y + CARD.height / 2}`));
});

test('sizes the tree to just hold every card, and has nothing to draw without its root', () => {
  const placed = layoutTree(family, 'root');
  assert.equal(placed.width, 3 * CARD.minWidth + 2 * CARD.gapX);
  assert.equal(placed.height, CARD.height + 2 * (CARD.height + CARD.gapY));
  assert.deepEqual([card(placed, 'root').x, card(placed, 'a1').y], [0, 0]);
  assert.deepEqual(layoutTree(family.slice(1), 'root'), { nodes: [], links: [], width: 0, height: 0, fitBox: { x: 0, y: 0, width: 0, height: 0 } });
  assert.deepEqual(layoutTree([agent('solo', null, '2026-10-23T10:00:00Z')], 'solo').links, []);
});

test('leaves out an agent whose parent is not in the family', () => {
  const placed = layoutTree([...family, agent('lost', 'gone', '2026-10-23T10:05:00Z')], 'root');
  assert.equal(placed.nodes.some((node) => node.session.id === 'lost'), false);
});

test('makes every card in a column as wide as the widest wants, within the limits, and joins the links at their edges', () => {
  const wants = { root: 500, a: 260, b: 120, a1: 200, a2: 190 };
  const placed = layoutTree(family, 'root', (session) => wants[session.id]);
  assert.deepEqual(['root', 'a', 'b', 'a1', 'a2'].map((id) => card(placed, id).width), [CARD.maxWidth, 260, 260, 200, 200]);
  assert.deepEqual(['root', 'a', 'a1'].map((id) => card(placed, id).x), [0, CARD.maxWidth + CARD.gapX, CARD.maxWidth + CARD.gapX + 260 + CARD.gapX]);
  assert.equal(placed.width, CARD.maxWidth + 260 + 200 + 2 * CARD.gapX);
  const link = placed.links.find((candidate) => candidate.id === 'root->a');
  assert.ok(link.d.startsWith(`M${CARD.maxWidth},`));
  assert.ok(link.d.includes(` ${CARD.maxWidth + CARD.gapX},`));
  // A card that wants less than the minimum still gets the minimum.
  assert.equal(card(layoutTree(family, 'root', () => 10), 'a1').width, CARD.minWidth);
});

test('leaves out the agents that are not working, and keeps a path to every working one', () => {
  const working = (...ids) => (session) => ids.includes(session.id);
  // b and a2 are idle leaves; a is idle too, but a1 below it is working.
  assert.deepEqual(withoutInactive(family, 'root', working('a1')).map((session) => session.id), ['root', 'a', 'a1']);
  assert.deepEqual(layoutTree(withoutInactive(family, 'root', working('a1')), 'root').links.map((link) => link.id).sort(), ['a->a1', 'root->a']);
  // With nothing working only the root is left, and it stays whatever it is doing.
  assert.deepEqual(withoutInactive(family, 'root', working()).map((session) => session.id), ['root']);
  // With every agent working nothing goes.
  assert.equal(withoutInactive(family, 'root', () => true).length, family.length);
});

test('an agents window is fitted only while it has the size it was last fitted to', () => {
  const fit = { width: 600, height: 700 };
  const want = { width: 800, height: 700 };
  // Untouched since the last fit: follow the tree.
  assert.deepEqual(refit({ width: 600, height: 700 }, fit, want), want);
  // Resized by the person, in this sitting or before a reload: leave it, whatever the tree has become.
  assert.equal(refit({ width: 500, height: 420 }, fit, want), null);
  assert.equal(refit({ width: 600, height: 701 }, fit, want), null);
  // A window with no fit recorded has no way to tell, so it is left alone.
  assert.equal(refit({ width: 600, height: 700 }, undefined, want), null);
  // Already the size the tree wants: nothing to do.
  assert.equal(refit({ width: 600, height: 700 }, fit, fit), null);
});

test('a family is read closely while an agent works or the root has a turn, and rarely at rest', () => {
  const working = (...ids) => (session) => ids.includes(session.id);
  assert.equal(familyDelay(family, 'root', working('a1'), false), FAMILY_MS.working);
  assert.equal(familyDelay(family, 'root', working(), true), FAMILY_MS.turn);
  assert.equal(familyDelay(family, 'root', working(), false), FAMILY_MS.agents);
  assert.equal(familyDelay([family[0]], 'root', working(), false), FAMILY_MS.none);
  // The root is in the family it is read with: its own turn is not an agent working.
  assert.equal(familyDelay(family, 'root', working('root'), false), FAMILY_MS.agents);
  assert.equal(familyDelay([family[0]], 'root', working('root'), true), FAMILY_MS.turn);
});

test('a tree window grows into free room and stops short of the windows beside and below it', () => {
  const box = { x: 0, y: 0, width: 600, height: 400 };
  const want = { width: 1200, height: 900 };
  assert.deepEqual(growInto(box, [], want, 32), want);
  // A chat opened to its right, level with it, stops its width 32 short.
  assert.deepEqual(growInto(box, [{ x: 700, y: 50, width: 500, height: 600 }], want, 32), { width: 668, height: 900 });
  // One below it stops its height; one that is off to the side of the wanted size does neither.
  assert.deepEqual(growInto(box, [{ x: 100, y: 500, width: 500, height: 300 }], want, 32), { width: 1200, height: 468 });
  assert.deepEqual(growInto(box, [{ x: 2000, y: 0, width: 500, height: 300 }, { x: 0, y: 3000, width: 500, height: 300 }], want, 32), want);
  // It never shrinks for a neighbour that is already close.
  assert.deepEqual(growInto(box, [{ x: 620, y: 0, width: 500, height: 400 }], want, 32), { width: 600, height: 900 });
});

test('the shape of a tree changes when an agent starts or goes, and not when one only does something else', () => {
  const shape = (agents) => shapeOf(layoutTree(agents, 'root').nodes);
  const before = shape(family);
  assert.equal(shape(family.map((session) => ({ ...session, activity_at: '2026-10-23T11:00:00Z', status: { phase: 'running' } }))), before);
  assert.notEqual(shape(family.slice(0, 4)), before);
  assert.notEqual(shape([...family, agent('c', 'root', '2026-10-23T10:05:00Z')]), before);
});

test('a fitted tree is centred with room around it and stays above the controls along the bottom', () => {
  const tree = { width: 600, height: 300 };
  const box = { width: 1000, height: 500 };
  const view = fitView(box, tree, 48, BAR, 0.25, 1.5);
  // Height is what limits it: 500 less 48 above, 48 below and the controls' bar, over the tree's 300.
  assert.equal(view.k, (500 - 96 - BAR) / 300);
  const bottom = view.y + tree.height * view.k;
  assert.equal(view.y, 48 + (500 - 96 - BAR - tree.height * view.k) / 2);
  // Its last row ends the same room above the controls as its first begins below the top edge.
  assert.equal(box.height - BAR - bottom, view.y);
  assert.equal(view.x, (1000 - tree.width * view.k) / 2);
  // With room to spare it is centred in what is left above the bar, not enlarged past `max`.
  const roomy = fitView({ width: 3000, height: 2000 }, tree, 48, BAR, 0.25, 1.5);
  assert.equal(roomy.k, 1.5);
  assert.equal(roomy.y, 48 + (2000 - 96 - BAR - 300 * 1.5) / 2);
  // It is never scaled below `min`, however small the window.
  assert.equal(fitView({ width: 100, height: 100 }, tree, 48, BAR, 0.25, 1.5).k, 0.25);
});

test('folds two or more closed leaf agents per parent into a branch node and unfolds only the requested parent', () => {
  const closed = (id, parent_id, created_at) => ({ id, parent_id, created_at, name: id, closed: true, model: 'claude-opus-4-6' });
  const mixed = [
    agent('root', null, '2026-10-23T10:00:00Z'),
    agent('lead1', 'root', '2026-10-23T10:01:00Z'),
    closed('c1', 'lead1', '2026-10-23T10:02:00Z'),
    closed('c2', 'lead1', '2026-10-23T10:03:00Z'),
    agent('lead2', 'root', '2026-10-23T10:04:00Z'),
    closed('c3', 'lead2', '2026-10-23T10:05:00Z'),
    closed('c4', 'lead2', '2026-10-23T10:06:00Z'),
  ];
  const folded = layoutTree(mixed, 'root');
  assert.deepEqual(folded.nodes.map((node) => node.id), ['root', 'lead1', 'fold:lead1', 'lead2', 'fold:lead2']);
  // Unfolding lead1 expands only lead1's closed leaves and leaves lead2's fold closed.
  const oneOpen = layoutTree(mixed, 'root', undefined, new Set(['lead1']));
  assert.deepEqual(oneOpen.nodes.map((node) => node.id), ['root', 'lead1', 'fold:lead1', 'c1', 'c2', 'lead2', 'fold:lead2']);
  // fitBox and shapeOf ignore unfolded closed pills so unfolding a fold never shrinks the fitted zoom.
  assert.deepEqual({ width: oneOpen.fitBox.width, height: oneOpen.fitBox.height }, { width: folded.fitBox.width, height: folded.fitBox.height });
  assert.equal(shapeOf(oneOpen.nodes), shapeOf(folded.nodes));
});

test('places active branches to the right of the root and finished folds to the left, and staggers large leaf fans without overlap', () => {
  const swarm = [
    agent('root', null, '2026-10-23T10:00:00Z'),
    ...Array.from({ length: 8 }, (_, i) => agent(`w${i}`, 'root', `2026-10-23T10:${String(i + 1).padStart(2, '0')}:00Z`)),
    ...Array.from({ length: 6 }, (_, i) => ({
      id: `d${i}`,
      parent_id: 'root',
      created_at: `2026-10-23T11:${String(i + 1).padStart(2, '0')}:00Z`,
      name: `d${i}`,
      closed: true,
    })),
  ];
  const placed = layoutTree(swarm, 'root');
  const root = card(placed, 'root');
  const fold = placed.nodes.find((node) => node.id === 'fold:root');
  const w0 = card(placed, 'w0');
  const w5 = card(placed, 'w5');
  assert.ok(fold.x + fold.width < root.x);
  assert.ok(w0.x > root.x + root.width);
  assert.ok(w5.x > w0.x + w0.width);
  assert.equal(w0.subCol, 0);
  assert.equal(w5.subCol, 1);
});

test('hoverLineage lights the ancestor chain up to the root and steps hop counts down across descendants and staggered sub-columns', () => {
  const swarm = [
    agent('root', null, '2026-10-23T10:00:00Z'),
    agent('lead', 'root', '2026-10-23T10:01:00Z'),
    ...Array.from({ length: 8 }, (_, i) => agent(`w${i}`, 'lead', `2026-10-23T10:${String(i + 2).padStart(2, '0')}:00Z`)),
  ];
  const placed = layoutTree(swarm, 'root');
  const fromLead = hoverLineage(placed.nodes, 'lead');
  assert.deepEqual([...fromLead.ancestors], ['root']);
  assert.deepEqual([...fromLead.upEdges], ['root->lead']);
  // First sub-column is hop 1, second staggered sub-column is hop 2.
  assert.equal(fromLead.downEdgeHop.get('lead->w0'), 1);
  assert.equal(fromLead.downEdgeHop.get('lead->w5'), 2);
});

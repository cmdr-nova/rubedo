// The Discord edit form's draft: a save sends only the fields typed in it,
// with the ETag of the bot the draft is on. A configuration write elsewhere
// moves untouched fields and the ETag under the draft; one that also changed
// a typed field is refused, and the form that saved then keeps what was
// typed, names the field, and saves again with the newer ETag. Reads that
// started before the newest one shown are dropped.
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { stripTypeScriptTypes } from 'node:module';
import test from 'node:test';
import { check, fc } from '../../property.mjs';

const source = stripTypeScriptTypes(
  await readFile(
    new URL('../../../src/lib/settings/discord-edit.ts', import.meta.url),
    'utf8',
  ),
);
const { followEdit, openEdit, refuse, sequence, submission } = await import(
  `data:text/javascript;base64,${Buffer.from(source).toString('base64')}`
);

const bot = {
  id: 'b1',
  name: 'albedo',
  owner_id: '80351110224678912',
  etag: '"r1"',
};
const ownerB = '80351110224678913';
const ownerC = '80351110224678914';

// The daemon: refuses an older ETag, applies the fields sent.
function server(start) {
  let current = { ...start };
  const sent = [];
  return {
    set: (next) => (current = { ...next }),
    sent,
    patch(etag, patch) {
      sent.push({ etag, patch });
      if (etag !== current.etag) return null;
      current = {
        ...current,
        ...(patch.name !== undefined ? { name: patch.name } : {}),
        ...(patch.owner_id !== undefined ? { owner_id: patch.owner_id } : {}),
        etag: `${current.etag}+`,
      };
      return current;
    },
  };
}

const field = { name: 'name', owner: 'owner_id' };

test('a draft sends only its edits, against the newest ETag it may', () => {
  check(
    fc.property(
      fc.option(fc.constantFrom('scribe', 'gardener'), { nil: undefined }),
      fc.option(fc.constantFrom(ownerB, ownerC), { nil: undefined }),
      fc.option(
        fc.record({
          name: fc.constantFrom('albedo', 'scribe', 'warden'),
          owner_id: fc.constantFrom(bot.owner_id, ownerB),
        }),
        { nil: undefined },
      ),
      fc.constantFrom('', 'MTEw.Gx.abc'),
      (name, owner, elsewhere, token) => {
        const daemon = server(bot);
        let edit = openEdit(bot);
        const typed = {};
        if (name !== undefined) typed.name = name;
        if (owner !== undefined) typed.owner = owner;
        edit = { ...edit, ...typed, token };

        const fresh = elsewhere ? { ...bot, ...elsewhere, etag: '"r2"' } : bot;
        daemon.set(fresh);
        edit = followEdit(edit, [fresh]);

        const was = { name: bot.name, owner: bot.owner_id };
        const now = { name: fresh.name, owner: fresh.owner_id };
        const collided = ['name', 'owner'].filter(
          (key) =>
            key in typed && now[key] !== was[key] && now[key] !== typed[key],
        );
        if (token && fresh.etag !== bot.etag) collided.push('token');
        assert.equal(edit.etag, collided.length ? bot.etag : fresh.etag);
        for (const key of ['name', 'owner']) {
          const want =
            key in typed ? typed[key] : collided.length ? was[key] : now[key];
          assert.equal(edit[key], want);
        }

        let sent = submission(edit);
        let saved = sent && daemon.patch(sent.etag, sent.patch);
        if (collided.length) {
          // Refused: the reload moves this form onto the bot.
          assert.equal(saved, null);
          edit = followEdit(refuse(edit, edit.form), [fresh]);
          assert.equal(edit.etag, fresh.etag);
          assert.deepEqual(edit.conflicts, collided);
          for (const key of Object.keys(typed))
            assert.equal(edit[key], typed[key]);
          sent = submission(edit);
          saved = sent && daemon.patch(sent.etag, sent.patch);
        }

        const want = {};
        for (const [key, value] of Object.entries(typed))
          if (value !== now[key]) want[field[key]] = value;
        if (token) want.token = token;
        if (!Object.keys(want).length) {
          assert.equal(sent, null);
          return;
        }
        assert.deepEqual(sent, { etag: fresh.etag, patch: want });
        assert.notEqual(saved, null);
        assert.equal(followEdit(edit, []), null);
      },
    ),
  );
});

test('a read older than what is shown is dropped', () => {
  check(
    fc.property(
      fc.array(fc.constantFrom('start', 'land', 'apply'), { maxLength: 30 }),
      fc.array(fc.nat(), { maxLength: 30 }),
      (steps, picks) => {
        const reads = sequence();
        const pending = [];
        let shown = 0;
        let order = 0;
        steps.forEach((step, i) => {
          if (step === 'start')
            pending.push({ id: reads.start(), at: ++order });
          else if (step === 'apply') {
            reads.applied();
            shown = ++order;
          } else if (pending.length) {
            const [read] = pending.splice(picks[i] % pending.length, 1);
            const taken = reads.take(read.id);
            assert.equal(taken, read.at >= shown);
            if (taken) shown = read.at;
          }
        });
      },
    ),
  );
});

// Regression: a refusal marked the screen rather than the form that saved,
// so a form opened after that one was cancelled moved onto a later change to
// a field it edited, and its save replaced that change unseen.
test('a refusal moves only the form that saved', () => {
  const first = openEdit(bot);
  const second = { ...openEdit(bot), name: 'keeper' };
  const marked = refuse(second, first.form);
  const later = { ...bot, name: 'gardener', etag: '"r3"' };
  const next = followEdit(marked, [later]);
  assert.equal(next.etag, bot.etag);
  assert.equal(next.name, 'keeper');
  assert.equal(
    followEdit(refuse(second, second.form), [later]).etag,
    later.etag,
  );
});

import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import test from 'node:test';
import { usesWideLayout } from '../entry/src/main/ets/pages/WindowLayout.ts';

test('the same window switches layouts only when it has room for side navigation and two columns', () => {
  assert.equal(usesWideLayout(390, 844), false);
  assert.equal(usesWideLayout(840, 1200), false);
  assert.equal(usesWideLayout(840, 840), false);
  assert.equal(usesWideLayout(839, 620), false);
  assert.equal(usesWideLayout(840, 620), true);
  assert.equal(usesWideLayout(1200, 800), true);
  assert.equal(usesWideLayout(1200, 0), false);
  assert.equal(usesWideLayout(Number.NaN, 800), false);
});

test('phone, tablet and computer share the same entry ability and page profile', async () => {
  const module = JSON.parse(await readFile(new URL('../entry/src/main/module.json5', import.meta.url), 'utf8')).module;
  assert.deepEqual(module.deviceTypes, ['phone', 'tablet', '2in1']);
  assert.equal(module.type, 'entry');
  assert.equal(module.pages, '$profile:main_pages');
  assert.deepEqual(module.abilities.map(ability => ability.name), ['EntryAbility']);
});

test('backup controls do not depend on accessors omitted from compiled ArkUI structs', async () => {
  const source = await readFile(new URL('../entry/src/main/ets/pages/BackupComponents.ets', import.meta.url), 'utf8');
  // The release compiler keeps the reads but omits user-defined getters on @Component structs.
  // The first transfer then tries to render undefined.stage on both peers.
  const getters = [...source.matchAll(/^\s*(?:private\s+)?get\s+(\w+)\s*\(/gm)].map(match => match[1]);
  assert.deepEqual(getters, []);
});

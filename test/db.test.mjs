import test from 'node:test';
import assert from 'node:assert/strict';
import { openDb } from '../tools/db.mjs';

const db = await openDb({ start: '2026-12-15' });
const one = async (sql, args = []) => Object.values((await db.query(sql, args)).rows[0])[0];
let clock = Date.parse('2026-12-15T10:00:00Z'), n = 0;
const at = async ms => { clock = ms; await db.query(`select set_config('herd.now', $1, false)`, [new Date(clock).toISOString()]); };
const uuid = () => `00000000-0000-4000-8000-${String(++n).padStart(12, '0')}`;
const next = p => one('select public.herd_next($1)', [p]);
const answer = (p, d, i, t) => one('select public.herd_answer($1,$2,$3,$4)', [p, d, i, t]);
const state = p => one('select public.herd_state($1)', [p]);
const play = async (p, t) => { const q = await next(p); return answer(p, q.day, q.idx, t); };
const key = s => one('select herd.key($1)', [s]);
const fresh = async () => { await db.exec('truncate herd.plays, herd.tally, herd.asked, herd.stats, herd.merges, herd.schedule, herd.fresh'); await at(Date.parse('2026-12-15T10:00:00Z')); };
test.beforeEach(fresh);

test('Fragenkatalog', async () => {
  assert.equal(await one('select count(*)::int from herd.questions'), 50);
  assert.ok(await one('select min(c)::int >= 8 from (select count(*) c from herd.labels group by pos) x'));
});
test('Schreibweisen fallen zusammen', async () => {
  for (const s of ['Nagel', 'einen Nagel', 'NÄGEL!', ' nagel ', 'Naegel']) assert.equal(await key(s), 'nagel', s);
  assert.equal(await key('Zähne putzen'), await key('Zaehneputzen'));
  assert.equal(await key('Straße'), await key('Strasse'));
  assert.notEqual(await key('Ball'), await key('Nagel'));
});
test('Beleidigungen zählen nicht, harmlose Wörter schon', async () => {
  for (const s of ['du Hurensohn', 'F i c k']) assert.ok(await one('select herd.is_blocked($1)', [s]), s);
  for (const s of ['Marsch', 'Minuten', 'Barsch', 'Zigarette', 'Niagara']) assert.ok(!(await one('select herd.is_blocked($1)', [s])), s);
});
test('Zähler und Punkte laufen mit, die eigene Stimme zählt', async () => {
  const [a, b, c, d] = [uuid(), uuid(), uuid(), uuid()];
  assert.equal((await next(a)).asked, 0);
  assert.equal((await answer(a, 1, 0, 'Nagel')).points, 100);
  assert.equal((await next(b)).asked, 1);
  await answer(b, 1, 0, 'Ball'); await play(c, 'einen Ball');
  assert.equal((await next(d)).asked, 3);
  assert.equal((await state(a)).results[0].points, 50);
  assert.equal((await state(b)).results[0].points, 100);
});
test('Tippfehler landen bei der bekannten Antwort', async () => {
  assert.equal((await play(uuid(), 'Tepich')).answer, 'Teppich');
  assert.equal((await play(uuid(), 'Schlagzeuk')).answer, 'Trommel');
});
test('Gesperrtes zählt nicht', async () => {
  assert.equal((await play(uuid(), 'meine Frau')).outcome, 'blocked');
  assert.equal((await next(uuid())).asked, 0);
});
test('Doppelt senden: erste Antwort gilt', async () => {
  const a = uuid(), q = await next(a);
  await answer(a, q.day, q.idx, 'Nagel');
  const r = await answer(a, q.day, q.idx, 'Ball');
  assert.equal(r.answer, 'Nagel'); assert.equal(r.asked, 1);
});
test('Uhr läuft auf dem Server weiter', async () => {
  const a = uuid(), q = await next(a);
  await at(clock + 8000); assert.equal(Math.round((await next(a)).left), 12);
  await at(clock + 30000);
  assert.equal((await answer(a, q.day, q.idx, 'Nagel')).outcome, 'empty');
  assert.equal((await next(a)).idx, 1);
});
test('Nicht gezeigte Frage kann man nicht beantworten', async () => {
  await assert.rejects(answer(uuid(), 1, 0, 'Nagel'), /not-shown/);
});
test('Unbekannte Antworten erst ab drei Stimmen sichtbar', async () => {
  const seen = async () => (await play(uuid(), 'Ball')).board.some(r => r.label === 'Purzelbaum');
  assert.ok((await play(uuid(), 'Purzelbaum')).board.some(r => r.mine)); await play(uuid(), 'purzelbaum');
  assert.equal(await seen(), false); await play(uuid(), 'Purzelbaum'); assert.equal(await seen(), true);
});
test('Eigene Antwort außerhalb der Tafel erscheint mit Platz', async () => {
  for (const w of ['Nagel', 'Ball', 'Sahne', 'Ei', 'Trommel', 'Teppich', 'Holz']) { await play(uuid(), w); await play(uuid(), w); }
  const b = (await play(uuid(), 'Purzelbaum')).board;
  assert.equal(b.length, 7); assert.equal(b[6].mine, true); assert.equal(b[6].rank, 8);
});
test('Tageswechsel um Mitternacht Berlin, gestern endgültig, Serie', async () => {
  const a = uuid();
  for (let i = 0; i < 5; i++) await play(a, 'Wasser');
  let s = await state(a); assert.ok(s.done); assert.equal(s.streak, 1); assert.equal(s.sum, 500);
  await assert.rejects(next(a), /done/);
  await at(Date.parse('2026-12-15T22:59:59Z')); assert.equal(await one('select herd.today()'), 1);
  await at(Date.parse('2026-12-15T23:00:01Z')); assert.equal(await one('select herd.today()'), 2);
  await assert.rejects(answer(a, 1, 0, 'x'), /new-day/);
  s = await state(a); assert.equal(s.yesterday.sum, 500); assert.equal(s.started, false);
  for (let i = 0; i < 5; i++) await play(a, 'Wasser');
  assert.equal((await state(a)).streak, 2);
});
test('Zusammenlegen verschiebt Stimmen und gilt künftig', async () => {
  const a = uuid();
  await play(a, 'Purzelbaum'); await play(uuid(), 'Ball');
  await one(`select herd.merge(1, 1, 'Purzelbaum', 'Ball')`);
  assert.equal((await play(uuid(), 'purzelbaum')).answer, 'Ball');
  assert.equal((await state(a)).results[0].votes, 3);
});
test('Vergleich mit anderen ab zehn Spielern', async () => {
  const ps = Array.from({ length: 12 }, uuid);
  for (const [k, p] of ps.entries()) for (let i = 0; i < 5; i++) await play(p, k < 11 ? 'Wasser' : '');
  assert.equal((await state(ps[0])).betterThan, 8); assert.equal((await state(ps[11])).betterThan, 0);
});
test('Neue Spieler pro Anschluss begrenzt, auch ohne festgesetzte Uhr', async () => {
  await db.query(`select set_config('herd.now', '', false)`);
  await db.query(`select set_config('request.headers', '{"x-forwarded-for":"1.2.3.4, 9.9.9.9"}', false)`);
  for (let i = 0; i < 60; i++) await next(uuid());
  await assert.rejects(next(uuid()), /too-many/);
  await db.query(`select set_config('request.headers', '', false)`);
});
test('Schnittstelle: nur drei Funktionen für Besucher', async () => {
  const fns = (await db.query(`select p.oid::regprocedure::text f from pg_proc p join pg_namespace n on n.oid = p.pronamespace
    where n.nspname in ('public', 'herd') and has_function_privilege('anon', p.oid, 'execute')`)).rows.map(r => r.f).sort();
  assert.deepEqual(fns, ['herd_answer(uuid,integer,integer,text)', 'herd_next(uuid)', 'herd_state(uuid)']);
  assert.equal(await one(`select has_schema_privilege('anon', 'herd', 'usage')`), false);
});

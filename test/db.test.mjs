import test from 'node:test';
import { readFileSync } from 'node:fs';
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
const survey = p => one('select public.herd_survey_next($1)', [p]);
const sAnswer = (p, pos, t) => one('select public.herd_survey_answer($1,$2,$3)', [p, pos, t]);
const fresh = async () => { await db.exec('truncate herd.plays, herd.tally, herd.asked, herd.stats, herd.merges, herd.schedule, herd.fresh, herd.survey, herd.survey_done, herd.ai_checked, herd.ai_runs, herd.practice_done, herd.day_size'); await at(Date.parse('2026-12-15T10:00:00Z')); };
test.beforeEach(fresh);

test('Fragenkatalog', async () => {
  assert.equal(await one('select count(*)::int from herd.questions'), 207);
  assert.ok(await one('select min(c)::int >= 8 from (select count(*) c from herd.labels group by pos) x'));
});
test('Schreibweisen fallen zusammen', async () => {
  for (const s of ['Nail', 'a nail', 'NAILS!', ' the nails ', 'nail']) assert.equal(await key(s), 'nail', s);
  assert.equal(await key('Brush teeth'), await key('brushteeth'));
  assert.equal(await key('Shepherd\'s pie'), await key('shepherds pie'));
  assert.equal(await key('Fish & chips'), await key('fish and chips'));
  for (const [a, b] of [['egg', 'eggs'], ['cake', 'cakes'], ['bee', 'bees'], ['tree', 'trees'], ['shoe', 'shoes']]) assert.equal(await key(a), await key(b), a);
  assert.notEqual(await key('Ball'), await key('Nail'));
});
test('Beleidigungen zählen nicht, harmlose Wörter schon', async () => {
  for (const s of ['you cunt', 'c u n t', 'Faggot', 'fag', 'k y s']) assert.ok(await one('select herd.is_blocked($1)', [s]), s);
  for (const s of ['Spice', 'Cumin', 'Scunthorpe', 'Grape', 'Niagara', 'Cocoon', 'Pakistan', 'Fagottino']) assert.ok(!(await one('select herd.is_blocked($1)', [s])), s);
});
test('Zähler und Punkte laufen mit, die eigene Stimme zählt', async () => {
  const [a, b, c, d] = [uuid(), uuid(), uuid(), uuid()];
  assert.equal((await next(a)).asked, 0);
  assert.equal((await answer(a, 1, 0, 'Nail')).points, 100);
  assert.equal((await next(b)).asked, 1);
  await answer(b, 1, 0, 'Ball'); await play(c, 'a ball');
  assert.equal((await next(d)).asked, 3);
  assert.equal((await state(a)).results[0].points, 50);
  assert.equal((await state(b)).results[0].points, 100);
});
test('Tippfehler landen bei der bekannten Antwort', async () => {
  assert.equal((await play(uuid(), 'Politcs')).answer, 'Politics');
  assert.equal((await play(uuid(), 'footbal')).answer, 'Football');
  assert.equal((await play(uuid(), 'the stockmarket')).answer, 'Stocks');
  assert.equal((await play(uuid(), 'wines')).answer, 'Wine');
  assert.equal((await play(uuid(), 'Arts')).answer, 'Art');
});
test('Gesperrtes zählt nicht', async () => {
  assert.equal((await play(uuid(), 'k y s')).outcome, 'blocked');
  assert.equal((await next(uuid())).asked, 0);
});
test('Doppelt senden: erste Antwort gilt', async () => {
  const a = uuid(), q = await next(a);
  await answer(a, q.day, q.idx, 'Nail');
  const r = await answer(a, q.day, q.idx, 'Ball');
  assert.equal(r.answer, 'Nail'); assert.equal(r.asked, 1);
});
test('Uhr läuft auf dem Server weiter', async () => {
  const a = uuid(), q = await next(a);
  await at(clock + 8000); assert.equal(Math.round((await next(a)).left), 12);
  await at(clock + 30000);
  assert.equal((await answer(a, q.day, q.idx, 'Nail')).outcome, 'empty');
  assert.equal((await next(a)).idx, 1);
});
test('Nicht gezeigte Frage kann man nicht beantworten', async () => {
  await assert.rejects(answer(uuid(), 1, 0, 'Nail'), /not-shown/);
});
test('Unbekannte Antworten erst ab drei Stimmen sichtbar', async () => {
  const seen = async () => (await play(uuid(), 'Ball')).board.some(r => r.label === 'Cartwheel');
  assert.ok((await play(uuid(), 'Cartwheel')).board.some(r => r.mine)); await play(uuid(), 'cartwheel');
  assert.equal(await seen(), false); await play(uuid(), 'Cartwheel'); assert.equal(await seen(), true);
});
test('Eigene Antwort außerhalb der Tafel erscheint mit Platz', async () => {
  for (const w of ['Wine', 'Politics', 'Cars', 'Football', 'Art', 'Music', 'Stocks']) { await play(uuid(), w); await play(uuid(), w); }
  const b = (await play(uuid(), 'Cartwheel')).board;
  assert.equal(b.length, 7); assert.equal(b[6].mine, true); assert.equal(b[6].rank, 8);
});
test('Tageswechsel um Mitternacht Berlin, gestern endgültig, Serie', async () => {
  const a = uuid();
  for (let i = 0; i < 5; i++) await play(a, 'Water');
  let s = await state(a); assert.ok(s.done); assert.equal(s.streak, 1); assert.equal(s.sum, 500);
  await assert.rejects(next(a), /done/);
  await at(Date.parse('2026-12-15T22:59:59Z')); assert.equal(await one('select herd.today()'), 1);
  await at(Date.parse('2026-12-15T23:00:01Z')); assert.equal(await one('select herd.today()'), 2);
  await assert.rejects(answer(a, 1, 0, 'x'), /new-day/);
  s = await state(a); assert.equal(s.yesterday.sum, 500); assert.equal(s.started, false);
  for (let i = 0; i < 5; i++) await play(a, 'Water');
  assert.equal((await state(a)).streak, 2);
});
test('Zusammenlegen verschiebt Stimmen und gilt künftig', async () => {
  const a = uuid();
  await play(a, 'Cartwheel'); await play(uuid(), 'Ball');
  await one(`select herd.merge(1, 1, 'Cartwheel', 'Ball')`);
  assert.equal((await play(uuid(), 'cartwheel')).answer, 'Ball');
  assert.equal((await state(a)).results[0].votes, 3);
});
test('Vergleich mit anderen ab zehn Spielern', async () => {
  const ps = Array.from({ length: 12 }, uuid);
  for (const [k, p] of ps.entries()) for (let i = 0; i < 5; i++) await play(p, k < 11 ? 'Water' : '');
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
  assert.deepEqual(fns, ['herd_answer(uuid,integer,integer,text)', 'herd_next(uuid)', 'herd_practice_answer(uuid,integer,integer,text)', 'herd_practice_next(uuid)', 'herd_reset(uuid)', 'herd_state(uuid)', 'herd_survey_answer(uuid,integer,text)', 'herd_survey_next(uuid)']);
  assert.equal(await one(`select has_schema_privilege('anon', 'herd', 'usage')`), false);
});

test('Tippfehler unter neuen, nicht hinterlegten Antworten', async () => {
  await play(uuid(), 'Philosophy'); await play(uuid(), 'Philosophy');
  assert.equal((await play(uuid(), 'philosphy')).answer, 'Philosophy');
  assert.equal((await play(uuid(), 'Phylosophie')).votes, 1);   // zwei Buchstaben anders: eigene Antwort
});
test('Umfrage: kommende Fragen bekommen einen Startbestand', async () => {
  const s0 = await survey(uuid());
  assert.equal(s0.questions.length, 10); assert.equal(s0.questions[0].pos, 0);
  for (let n = 0; n < 4; n++) await sAnswer(uuid(), 5, n < 3 ? "you've grown" : 'Eat more');   // Frage 1 von Tag 2
  await at(Date.parse('2026-12-16T10:00:00Z'));
  const p = uuid(), q = await next(p);
  assert.equal(q.question, 'Name something grandparents always say.'); assert.equal(q.asked, 4);
  const r = await answer(p, q.day, q.idx, 'look how big you are');
  assert.equal(r.votes, 4); assert.equal(r.points, 100); assert.equal(r.asked, 5);
});
test('Umfrage: Frage, die heute läuft, zählt direkt', async () => {
  await next(uuid());                                                    // Frage 1 von heute ist im Spiel
  const r = await sAnswer(uuid(), 0, 'Wine'); assert.equal(r.status, 'counted');
  assert.equal((await next(uuid())).asked, 1);
});
test('Umfrage: keine doppelte Stimme, schon beantwortete Fragen verschwinden', async () => {
  const a = uuid();
  await sAnswer(a, 0, 'Wine');
  assert.equal((await sAnswer(a, 0, 'Cars')).status, 'duplicate');
  const s1 = await survey(a); assert.equal(s1.answered, 1); assert.ok(!s1.questions.some(q => q.pos === 0));
  await next(uuid()); await answer(a, 1, 0, 'Wine').catch(() => {});      // a hat die Frage nicht im Spiel gesehen: abgelehnt
  const q = await next(a); const r = await answer(a, q.day, q.idx, 'Wine');
  assert.equal(r.votes, 1);                                               // Umfrage-Stimme + Spiel = eine Stimme
});

test('Stichwörter: gleiche Bedeutung, andere Wörter', async () => {
  await at(Date.parse('2026-12-16T10:00:00Z'));                         // Tag 2, Frage 1: grandparents
  const go = async t => (await play(uuid(), t)).answer;
  for (const t of ['you grew', 'how tall you got', 'look how big you are!', "you've gotten so tall", 'my, you have grown']) assert.equal(await go(t), "You've grown", t);
  assert.equal(await go('are you seeing anyone special'), 'When are you getting married');
  assert.equal(await go('eat something, you look thin'), 'Eat more');
  assert.equal(await go('Brexit was a mistake'), 'Brexit was a mistake');   // kein Stichwort: eigene Antwort
});
test('Stichwörter: bei Gleichstand keine Zuordnung, Wortanfang erst ab vier Zeichen', async () => {
  assert.equal(await one('select herd.keyword_match(1, $1)', ['sneezing loudly']), await key('Sneeze'));
  assert.equal(await one('select herd.keyword_match(0, $1)', ['wine and art']), null);
  assert.equal(await one('select herd.keyword_match(1, $1)', ['crystal']), null);   // "cry" darf nicht "crystal" treffen
});
test('Stichwörter ziehen keine hinterlegte Antwort in eine fremde Gruppe', async () => {
  const bad = (await db.query(`select q.text, a.name, herd.key(f.name) as own, herd.keyword_match(a.pos, a.name) as hit
    from herd.alias_raw a join herd.alias_raw f on f.pos = a.pos and f.grp = a.grp and f.ord = 0 join herd.questions q on q.pos = a.pos
    where herd.keyword_match(a.pos, a.name) is distinct from herd.key(f.name) and herd.keyword_match(a.pos, a.name) is not null`)).rows;
  assert.deepEqual(bad, []);
});

test('Nachträglich neu zuordnen: alte Einträge wandern in die richtige Gruppe', async () => {
  const q = await next(uuid());                                          // Tag 1 im Plan
  await db.exec(`insert into herd.tally values (1, 0, 'iknowwin', 'I know wine', 3, false); insert into herd.asked values (1, 0, 3);
    insert into herd.survey values (5, 'yougrew', 'You grew', 2)`);
  assert.equal(await one('select herd.reclassify()'), 2);
  assert.equal(await one(`select n from herd.tally where day = 1 and idx = 0 and key = 'win'`), 3);
  assert.equal(await one(`select n from herd.survey where pos = 5 and key = herd.key('You''ve grown')`), 2);
});

test('KI-Abgleich: offene Antworten sammeln, Entscheidungen übernehmen, Kostenbremse', async () => {
  await at(Date.parse('2026-12-16T10:00:00Z'));                         // Tag 2, Frage 1: grandparents (pos 5)
  for (const t of ['Meine hübsche', 'Meine hübsche', 'Sweetheart', 'You smell nice', 'Wrap up warm']) await play(uuid(), t);
  await sAnswer(uuid(), 7, 'Thimbles');                                  // Umfrage, Frage von Tag 2 (pos 7)
  const job = await one('select herd.ai_pending()');
  assert.equal(job.model, 'claude-haiku-5-5');
  const g = job.questions.find(q => q.pos === 5);
  assert.deepEqual(g.new.map(n => n.answer).sort(), ['Meine hübsche', 'Sweetheart', 'You smell nice']);
  assert.ok(g.groups.includes("You've grown"));
  assert.equal(job.questions.find(q => q.pos === 7).new[0].answer, 'Thimbles');
  assert.equal(await one('select herd.ai_pending()'), null);              // Kostenbremse: zweiter Lauf zu früh
  const res = await one('select herd.ai_apply($1)', [JSON.stringify([
    { pos: 5, key: g.new.find(n => n.answer === 'Sweetheart').key, same_as: 'Meine hübsche', offensive: false },
    { pos: 5, key: g.new.find(n => n.answer === 'You smell nice').key, same_as: null, offensive: true },
    { pos: 5, key: g.new.find(n => n.answer === 'Meine hübsche').key, same_as: null, offensive: false },
    { pos: 7, key: 'thimbl', same_as: 'Stamps', offensive: false }])]);
  assert.deepEqual(res, { merged: 2, hidden: 1 });
  const p = uuid(), q = await next(p);
  assert.equal((await answer(p, q.day, q.idx, 'sweetheart')).votes, 4);  // gelernt: künftige "Sweetheart" zählen sofort mit
  assert.equal(await one(`select n from herd.survey where pos = 7 and key = herd.key('Stamps')`), 1);
  await db.exec("update herd.ai_runs set at = at - interval '10 minutes'");
  assert.equal(await one('select herd.ai_pending()'), null);              // alles geprüft: nichts mehr zu tun
});

test('Übungsmodus: vergangene Fragen gegen den Endstand, erste Antwort füttert die Umfrage', async () => {
  const pn = p => one('select public.herd_practice_next($1)', [p]);
  const pa = (p, d, i, t) => one('select public.herd_practice_answer($1,$2,$3,$4)', [p, d, i, t]);
  await assert.rejects(pn(uuid()), /no-practice/);                       // Tag 1: noch nichts Vergangenes
  for (const t of ['Wine', 'Wine', 'Politics']) await play(uuid(), t);
  await at(Date.parse('2026-12-16T10:00:00Z'));                         // Tag 2
  const a = uuid(), q = await pn(a);
  assert.equal(q.day, 1); assert.equal(q.idx, 0); assert.equal(q.asked, 3);
  let r = await pa(a, 1, 0, 'politcs');
  assert.equal(r.answer, 'Politics'); assert.equal(r.points, 50); assert.equal(r.votes, 1); assert.equal(r.asked, 3);
  assert.equal(await one('select n from herd.tally where day = 1 and idx = 0 and key = $1', [await key('Politics')]), 1);   // Tafel unverändert
  assert.equal(await one('select n from herd.survey where pos = 0 and key = $1', [await key('Politics')]), 1);              // Umfrage für den nächsten Durchlauf
  r = await pa(a, 1, 0, 'Politics');
  assert.equal(await one('select n from herd.survey where pos = 0 and key = $1', [await key('Politics')]), 1);              // zweiter Versuch zählt nicht
  assert.equal((await pa(uuid(), 1, 0, 'Underwater basket weaving')).points, 0);
  await assert.rejects(pa(a, 2, 0, 'x'), /not-shown/);                   // heutige Frage ist keine Übung
});

test('Geheimer Neustart: heutige Antworten raus aus der Zählung, dann neu spielen', async () => {
  const a = uuid();
  await play(uuid(), 'Wine'); await play(a, 'Wine'); await play(a, 'Sneeze');
  assert.deepEqual(await one('select public.herd_reset($1)', [a]), { removed: 2 });
  assert.equal(await one('select n from herd.tally where day = 1 and idx = 0 and key = $1', [await key('Wine')]), 1);
  assert.equal(await one('select count(*)::int from herd.tally where day = 1 and idx = 1'), 0);
  assert.equal(await one('select n from herd.asked where day = 1 and idx = 0'), 1);
  const s = await state(a); assert.equal(s.started, false); assert.equal(s.results.length, 0);
  assert.equal((await next(a)).idx, 0);
});
test('Mehr Fragen pro Tag ab einem Stichtag: Reihenfolge lückenlos, alte Tage bleiben bei fünf', async () => {
  await db.exec('update herd.config set per_day = 7, per_day_before = 5, per_day_from = 2');
  try {
    const a = uuid();
    for (let i = 0; i < 5; i++) await play(a, 'Water');
    let s = await state(a); assert.ok(s.done); assert.equal(s.perDay, 5); assert.equal(s.maxPoints, 500);
    await assert.rejects(next(a), /done/);
    await at(Date.parse('2026-12-15T23:00:01Z'));
    s = await state(a); assert.equal(s.perDay, 7); assert.equal(s.maxPoints, 700); assert.equal(s.yesterday.results.length, 5);
    const pos = [];
    for (let i = 0; i < 7; i++) { const q = await next(a); pos.push(await one('select herd.pos_of($1,$2)', [q.day, q.idx])); await answer(a, q.day, q.idx, 'Water'); }
    assert.deepEqual(pos, [5, 6, 7, 8, 9, 10, 11]);
    s = await state(a); assert.ok(s.done); assert.equal(s.streak, 2); assert.equal(s.results.length, 7);
    await at(Date.parse('2026-12-16T23:00:01Z'));
    assert.equal(await one('select herd.pos_calc(3, 0)'), 12);
    assert.equal((await state(a)).yesterday.results.length, 7);
  } finally { await db.exec('update herd.config set per_day = 5, per_day_before = 5, per_day_from = null'); }
});
test('Tag 4 nachträglich auf sieben Fragen: Spielstände bleiben, Feiertagsfragen bleiben an ihren Tagen', async () => {
  await db.exec('update herd.config set per_day = 7, per_day_before = 5, per_day_from = 5');   // wie live
  try {
    const day = d => Date.parse(`2026-12-${14 + d}T10:00:00Z`);
    const [a, b, c] = [uuid(), uuid(), uuid()];
    for (let d = 1; d <= 3; d++) { await at(day(d)); for (let i = 0; i < 5; i++) await play(a, 'Water'); }
    await at(day(4));
    for (let i = 0; i < 5; i++) { await play(a, 'Phone'); await play(c, 'Phone'); }
    for (let i = 0; i < 3; i++) await play(b, 'Phone');
    const before = await state(a);
    assert.ok(before.done); assert.equal(before.streak, 4); assert.equal(before.perDay, 5);

    await db.exec(readFileSync(new URL('../supabase/seven-today.sql', import.meta.url), 'utf8'));
    await assert.rejects(db.exec(readFileSync(new URL('../supabase/seven-today.sql', import.meta.url), 'utf8')), /schon umgestellt/);

    let s = await state(a);                                   // fertig mit 5: Antworten bleiben, 2 Fragen offen
    assert.equal(s.perDay, 7); assert.equal(s.maxPoints, 700); assert.equal(s.done, false); assert.ok(s.started);
    assert.deepEqual(s.results, before.results); assert.equal(s.sum, before.sum);
    let q = await next(a); assert.equal(q.idx, 5); assert.equal(q.question, 'Name something people put on toast.');
    await answer(a, 4, 5, 'Butter');
    q = await next(a); assert.equal(q.idx, 6); assert.equal(q.question, 'Name something people forget to charge.');
    await answer(a, 4, 6, 'Phone');
    s = await state(a); assert.ok(s.done); assert.equal(s.results.length, 7); assert.equal(s.streak, 4);
    await assert.rejects(next(a), /done/);

    const pos = [];                                           // mitten im Spiel: einfach weiter bis 7
    for (let i = 3; i < 7; i++) { q = await next(b); assert.equal(q.idx, i); pos.push(await one('select herd.pos_of(4, $1)', [i])); await answer(b, 4, i, 'Phone'); }
    assert.deepEqual(pos, [18, 19, 115, 116]);

    await at(day(5));                                         // c spielt die Zusatzfragen nie: Serie hält trotzdem
    s = await state(c); assert.equal(s.yesterday.results.length, 7); assert.equal(s.yesterday.results[5].outcome, 'empty');
    const p5 = [];
    for (let i = 0; i < 7; i++) { q = await next(c); p5.push(await one('select herd.pos_of(5, $1)', [i])); await answer(c, 5, i, 'Water'); }
    assert.deepEqual(p5, [20, 21, 22, 23, 24, 25, 26]);       // Tag 5 unverändert
    assert.equal((await state(c)).streak, 2);
    assert.equal(await one('select text from herd.questions where pos = herd.pos_calc(9, 4)'), await one('select text from herd.questions where pos = 52'));
    assert.match(await one('select text from herd.questions where pos = herd.pos_calc(9, 4)'), /Christmas/);   // 24.12. = live Tag 9
    assert.match(await one('select text from herd.questions where pos = herd.pos_calc(16, 1)'), /New Year's Eve/); // 31.12. = live Tag 16
  } finally { await db.exec('update herd.config set per_day = 5, per_day_before = 5, per_day_from = null; truncate herd.day_size'); }
});

test('Vorgezogene Zusatzfragen kommen nicht noch einmal', async () => {
  await db.exec('update herd.config set per_day = 7, per_day_before = 5, per_day_from = 5');
  const pc = (d, i) => one('select herd.pos_calc($1, $2)', [d, i]);
  assert.equal(await pc(5, 0), 20);
  assert.equal(await pc(9, 4), 52);   // Weihnachten 24.12.
  assert.equal(await pc(16, 1), 98);  // Silvester 31.12.
  assert.equal(await pc(17, 6), 110);
  assert.deepEqual(await Promise.all([0, 1, 2, 3, 4, 5, 6].map(i => pc(18, i))), [111, 112, 113, 114, 117, 118, 119]);
  await db.exec('update herd.config set per_day = 5, per_day_before = 5, per_day_from = null');
});

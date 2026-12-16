// Lokaler Testbetrieb: Seite plus nachgebaute Supabase-Schnittstelle auf lokaler Postgres-Datenbank.
//   npm run dev            -> http://localhost:4321
//   FAKE=300 npm run dev   -> mit 300 erfundenen Spielern, um die Herde zu sehen
import { createServer } from 'node:http';
import { readFileSync } from 'node:fs';
import { openDb } from './db.mjs';
const { PORT = 4321, FAKE = 0, START } = process.env;
const db = await openDb({ start: START ?? new Date().toISOString().slice(0, 10) });
let queue = Promise.resolve();
const ARGS = { herd_state: ['player'], herd_next: ['player'], herd_answer: ['player', 'day', 'idx', 'answer'], herd_survey_next: ['player'], herd_survey_answer: ['player', 'pos', 'answer'], herd_practice_next: ['player'], herd_practice_answer: ['player', 'day', 'idx', 'answer'], herd_reset: ['player'] };

// FAKE_DAYS_AGO=1: erfundene Spieler gestern spielen lassen (für den Übungsmodus); START dann auf gestern setzen
if (+process.env.FAKE_DAYS_AGO) await db.query(`select set_config('herd.now', $1, false)`, [new Date(Date.now() - process.env.FAKE_DAYS_AGO * 864e5).toISOString()]);
if (+FAKE) {
  const words = ['Nail', 'Ball', 'Snooze', 'Drum', 'Punching bag', 'Coffee', 'Wake up', 'Phone', 'Lion', 'Elephant', 'Monkey', 'Milk', 'Butter', 'Cheese', 'Traffic', 'Overslept', 'Train'];
  for (let p = 0; p < +FAKE; p++) for (let i = 0, id = crypto.randomUUID(); i < 5; i++) {
    const q = (await db.query('select public.herd_next($1) r', [id])).rows[0].r;
    await db.query('select public.herd_answer($1,$2,$3,$4)', [id, q.day, q.idx, Math.random() < .12 ? 'x' + p : words[Math.random() ** 1.6 * words.length | 0]]);
  }
  console.log(`${FAKE} erfundene Spieler eingetragen`);
}
await db.query(`select set_config('herd.now', '', false)`);

createServer(async (req, res) => {
  const path = req.url.split('?')[0];
  if (req.method === 'GET' && path === '/phone') {     // Handyrahmen zum Testen im Desktop-Browser
    res.writeHead(200, { 'content-type': 'text/html' });
    return res.end('<body style="margin:0;background:#222;display:grid;place-items:center;height:100vh"><iframe id="f" src="/" style="width:375px;height:700px;border:0"></iframe></body>');
  }
  if (req.method === 'GET' && path.startsWith('/fonts/')) {
    try { res.writeHead(200, { 'content-type': 'font/ttf' }); return res.end(readFileSync(new URL('../docs' + path.replace(/\.\./g, ''), import.meta.url))); } catch { res.writeHead(404); return res.end(); }
  }
  if (req.method === 'GET' && (path === '/' || path === '/index.html')) {
    res.writeHead(200, { 'content-type': 'text/html; charset=utf-8', 'cache-control': 'no-store' });
    return res.end(readFileSync(new URL('../docs/index.html', import.meta.url)));
  }
  const fn = path.match(/^\/rest\/v1\/rpc\/(\w+)$/)?.[1];
  if (req.method !== 'POST' || !ARGS[fn]) { res.writeHead(404); return res.end(); }
  let body = ''; for await (const c of req) body += c;
  const args = JSON.parse(body || '{}');
  try {
    const r = await (queue = queue.catch(() => {}).then(async () => {          // PGlite hat nur eine Verbindung: der Reihe nach
      await db.query(`select set_config('request.headers', $1, false)`, [JSON.stringify({ 'x-forwarded-for': req.socket.remoteAddress })]);
      return (await db.query(`select public.${fn}(${ARGS[fn].map((a, i) => `$${i + 1}`).join(', ')}) as r`, ARGS[fn].map(a => args[a] ?? null))).rows[0].r;
    }));
    res.writeHead(200, { 'content-type': 'application/json' }); res.end(JSON.stringify(r));
  } catch (e) {
    res.writeHead(400, { 'content-type': 'application/json' }); res.end(JSON.stringify({ code: e.code, message: e.message }));
  }
}).listen(+PORT, '127.0.0.1', () => console.log(`Herdentier lokal: http://localhost:${PORT}`));

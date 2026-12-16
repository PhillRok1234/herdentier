// Lokale Postgres-Datenbank (PGlite) mit Schema und Fragen, für Tests und den Entwicklungsserver.
import { readFileSync } from 'node:fs';
import { execFileSync } from 'node:child_process';
import { PGlite } from '@electric-sql/pglite';
import { unaccent } from '@electric-sql/pglite/contrib/unaccent';
import { fuzzystrmatch } from '@electric-sql/pglite/contrib/fuzzystrmatch';
const file = p => readFileSync(new URL('../' + p, import.meta.url), 'utf8');

export async function openDb({ start = '2026-12-14', dataDir } = {}) {
  const db = new PGlite({ dataDir, extensions: { unaccent, fuzzystrmatch } });
  const fresh = !(await db.query(`select 1 from pg_namespace where nspname = 'herd'`)).rows.length;
  await db.exec(`do $$ begin create role anon; exception when duplicate_object then null; end $$;
    do $$ begin create role authenticated; exception when duplicate_object then null; end $$;
    create schema if not exists extensions;`);
  await db.exec(file('supabase/schema.sql'));
  if (fresh) await db.query(`insert into herd.config(start_date) values ($1)`, [start]);
  await db.exec(execFileSync(process.execPath, [new URL('./seed.mjs', import.meta.url).pathname], { encoding: 'utf8' }));
  return db;
}

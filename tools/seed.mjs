// questions.txt -> SQL für den Fragenkatalog. Neue Fragen immer unten anhängen, sonst verrutschen gespielte Tage.
import { readFileSync } from 'node:fs';
const lit = s => `'${s.replace(/'/g, "''")}'`;
const qs = [];
for (const line of readFileSync(new URL('../questions.txt', import.meta.url), 'utf8').split('\n').map(l => l.trim())) {
  if (!line || line.startsWith('#')) continue;
  if (line.startsWith('=')) qs.at(-1).groups.push(...line.slice(1).split(';').map(g => g.split(',').map(s => s.trim()).filter(Boolean)).filter(g => g.length));
  else if (line.startsWith('!')) qs.at(-1).blocked.push(...line.slice(1).split(',').map(s => s.trim()).filter(Boolean));
  else qs.push({ text: line, groups: [], blocked: [] });
}
if (qs.length % 5) throw new Error(`${qs.length} Fragen, muss durch 5 teilbar sein`);
const out = ['begin;', 'delete from herd.alias_raw;', 'delete from herd.keyword_raw;'];
qs.forEach((q, pos) => {
  out.push(`insert into herd.questions(pos, text, blocked) values (${pos}, ${lit(q.text)}, array[${q.blocked.map(lit).join(',')}]::text[])
  on conflict (pos) do update set text = excluded.text, blocked = excluded.blocked;`);
  const names = q.groups.map(g => g.filter(n => !n.startsWith('~'))), kws = q.groups.map(g => g.filter(n => n.startsWith('~')).map(n => n.slice(1).trim()));
  out.push(`insert into herd.alias_raw values ${names.flatMap((g, grp) => g.map((n, ord) => `(${pos},${grp},${ord},${lit(n)})`)).join(',')};`);
  const kv = kws.flatMap((g, grp) => g.map(k => `(${pos},${grp},${lit(k)})`));
  if (kv.length) out.push(`insert into herd.keyword_raw values ${kv.join(',')} on conflict do nothing;`);
});
out.push('select herd.rebuild();', 'commit;');
console.log(out.join('\n'));

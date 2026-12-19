-- Herdentier: komplette Spiellogik in Postgres (Supabase).
-- Erreichbar sind nur public.herd_state, public.herd_next und public.herd_answer. Alles andere liegt im Schema "herd".
-- Mehrfach ausführbar.

create extension if not exists unaccent with schema extensions;
create extension if not exists fuzzystrmatch with schema extensions;
create schema if not exists herd;
revoke all on schema herd from public;

create table if not exists herd.config(
  id int primary key default 1 check (id = 1),
  start_date date not null,
  per_day int not null default 5,
  seconds int not null default 20,
  grace_seconds numeric not null default 4,
  show_from int not null default 3,          -- unbekannte Antworten erst ab so vielen Stimmen öffentlich
  max_new_per_ip int not null default 60     -- neue Spieler je Anschluss und Stunde
);
-- Fragen pro Tag umstellen: ab Tag per_day_from gilt per_day, davor per_day_before
alter table herd.config add column if not exists per_day_before int not null default 5;
alter table herd.config add column if not exists per_day_from int;
create table if not exists herd.questions(pos int primary key, text text not null, blocked text[] not null default '{}', blocked_keys text[] not null default '{}');
create table if not exists herd.alias_raw(pos int, grp int, ord int, name text, primary key(pos, grp, ord));
create table if not exists herd.aliases(pos int, key text, canon text not null, primary key(pos, key));
create table if not exists herd.labels(pos int, canon text, label text not null, primary key(pos, canon));
create table if not exists herd.merges(pos int, key text, canon text not null, primary key(pos, key));
-- Stichwörter je Antwortgruppe: "how tall you got" -> "You've grown" (Stichwort "tall")
create table if not exists herd.keyword_raw(pos int, grp int, kw text, primary key(pos, grp, kw));
create table if not exists herd.keywords(pos int, kw text, canon text not null, primary key(pos, kw, canon));
create table if not exists herd.schedule(day int, idx int, pos int not null, primary key(day, idx));
-- Einzelne Tage mit abweichender Fragenzahl (z. B. Tag 4: 7 statt 5). done_at = so viele Antworten reichen für die Serie.
create table if not exists herd.day_size(day int primary key, n int not null, done_at int);
-- Fragen, die vorgezogen schon gespielt wurden (Tag 4: 115, 116). pos_calc überspringt sie an ihrer regulären Stelle.
create table if not exists herd.early(pos int primary key);
insert into herd.early values (115), (116) on conflict do nothing;
create table if not exists herd.plays(player uuid, day int, idx int, pos int not null, shown_at timestamptz not null,
  status smallint not null default 0, key text, primary key(player, day, idx));
create index if not exists plays_day on herd.plays(day, idx, key);
create table if not exists herd.tally(day int, idx int, key text, label text not null, n int not null,
  hidden boolean not null default false, primary key(day, idx, key));
create index if not exists tally_rank on herd.tally(day, idx, n desc);
create table if not exists herd.asked(day int, idx int, n int not null, primary key(day, idx));
create table if not exists herd.stats(day int primary key, until timestamptz not null, hist int[] not null, players int not null);
create table if not exists herd.fresh(ip text, hour timestamptz, n int not null, primary key(ip, hour));
-- Umfrage vor dem Spieltag: Antworten je Frage (pos), werden beim ersten Spieltag der Frage zum Startbestand
create table if not exists herd.survey(pos int, key text, label text not null, n int not null, primary key(pos, key));
-- Übungsmodus: Fragen vergangener Tage gegen deren Endstand
create table if not exists herd.practice_done(player uuid, day int, idx int, at timestamptz not null default now(), primary key(player, day, idx));
-- KI-Abgleich
create table if not exists herd.ai_checked(pos int, key text, at timestamptz not null default now(), primary key(pos, key));
create table if not exists herd.ai_runs(id bigserial primary key, at timestamptz not null default now(), items int, merged int, hidden int, error text);
alter table herd.config add column if not exists ai_enabled boolean not null default true;
alter table herd.config add column if not exists ai_model text not null default 'claude-haiku-5-5';
alter table herd.config add column if not exists ai_every_seconds int not null default 300;
create table if not exists herd.survey_done(player uuid, pos int, status smallint not null, at timestamptz not null default now(), primary key(player, pos));
-- status: 0 gezeigt, 1 gezählt, 2 leer oder zu spät, 3 zählt nicht

-- Spielzeit. Tests können sie mit set_config('herd.now', ...) festsetzen. pg_catalog.now() ausdrücklich, sonst ruft sie sich selbst auf.
create or replace function herd.now() returns timestamptz language sql stable set search_path = pg_catalog as
$$ select coalesce(nullif(current_setting('herd.now', true), '')::timestamptz, pg_catalog.now()) $$;

create or replace function herd.cfg() returns herd.config language sql stable set search_path = herd as
$$ select * from herd.config $$;

-- "a nail", "Nails", "NAIL!" -> "nail"
create or replace function herd.key(t text) returns text language plpgsql stable set search_path = herd, extensions, pg_catalog as $$
declare s text; w text[];
begin
  s := extensions.unaccent(replace(replace(lower(coalesce(t, '')), 'ß', 'ss'), '&', ' and '));
  s := btrim(regexp_replace(replace(s, '''', ''), '[^[:alnum:]]+', ' ', 'g'));
  if s = '' then return ''; end if;
  w := string_to_array(s, ' ');
  while array_length(w, 1) > 1 and w[1] = any ('{a,an,the,my,your,his,her,their,our,some,to,go,going}'::text[]) loop
    w := w[2:];
  end loop;
  return regexp_replace(array_to_string(w, ''), '^(.{3,}?)(es|s|e)$', '\1');   -- plural roughly: nails -> nail, cakes -> cak, cake -> cak
end $$;

-- Wortanfänge, die nie zählen und nie angezeigt werden
create or replace function herd.is_blocked(t text) returns boolean language sql stable set search_path = herd, extensions, pg_catalog as $$
  with w as (select string_to_array(btrim(regexp_replace(replace(extensions.unaccent(lower(coalesce(t, ''))), '''', ''), '[^[:alnum:]]+', ' ', 'g')), ' ') a)
  select exists (select 1 from w, unnest(w.a || array_to_string(w.a, '')) x
    where exists (select 1 from unnest('{nigg,faggot,retard,cunt,tranny,whore,slut,nazi,hitler,pedophil,paedophil,molest,wetback,porn,rapist,kill yourself,killyourself,fick,fotz,hure,nutte,neger,kanak,schwuchtel,missgeburt,judensau,vergewalt}'::text[]) b where starts_with(x, b))
       or x = any ('{fag,fags,spic,chink,paki,coon,kike,cum,rape,kys,raping}'::text[]))
$$;

-- Tippfehler gegen bekannte Antworten: eindeutiger Treffer, gleicher Anfangsbuchstabe
create or replace function herd.fuzzy(p int, k text) returns text language plpgsql stable set search_path = herd, extensions, pg_catalog as $$
declare mx int := case when length(k) >= 9 then 2 else 1 end; hits text[];
begin
  if length(k) < 5 then return null; end if;
  with c as (select a.canon, extensions.levenshtein(k, a.key) d from herd.aliases a
      where a.pos = p and length(a.key) >= 4 and left(a.key, 1) = left(k, 1) and abs(length(a.key) - length(k)) <= mx),
    m as (select min(d) md from c)
  select array_agg(distinct c.canon) into hits from c, m where c.d = m.md and c.d <= mx;
  return case when array_length(hits, 1) = 1 then hits[1] end;
end $$;

-- Tippfehler gegen schon gegebene (nicht hinterlegte) Antworten: genau ein Buchstabe Abweichung, bei Gleichstand die häufigere.
-- Strenger als bei hinterlegten Antworten, sonst würden "astronomy" und "astrology" eins.
create or replace function herd.fuzzy_seen(keys text[], k text) returns text language plpgsql immutable set search_path = extensions, pg_catalog as $$
declare mx int := 1; best text; bd int := 99; c text; dd int;
begin
  if keys is null then return null; end if;
  if k = any (keys) then return k; end if;
  if length(k) < 5 then return null; end if;
  foreach c in array keys loop
    if length(c) >= 4 and left(c, 1) = left(k, 1) and abs(length(c) - length(k)) <= mx then
      dd := extensions.levenshtein(k, c);
      if dd <= mx and dd < bd then bd := dd; best := c; end if;
    end if;
  end loop;
  return best;
end $$;

-- Stichwörter: jedes Wort der Antwort (Mehrzahl gekürzt) gegen die Stichwörter der Frage.
-- Kurze Stichwörter (unter 4 Zeichen) nur als ganzes Wort, längere auch als Wortanfang ("sneez" -> "sneezing").
-- Gewinnt die Gruppe mit den meisten Treffern; bei Gleichstand keine Zuordnung.
create or replace function herd.keyword_match(p_pos int, t text) returns text language sql stable set search_path = herd, extensions, pg_catalog as $$
  with w as (
    select distinct regexp_replace(x, '^(.{3,}?)(es|s|e)$', '\1') as w
    from unnest(string_to_array(btrim(regexp_replace(replace(extensions.unaccent(lower(coalesce(t, ''))), '''', ''), '[^[:alnum:]]+', ' ', 'g')), ' ')) x
    where x <> ''),
  hits as (
    select k.canon, count(distinct w.w) n from w join herd.keywords k on k.pos = p_pos
      and (w.w = k.kw or (length(k.kw) >= 4 and starts_with(w.w, k.kw)))
    group by k.canon),
  ranked as (select canon, n, rank() over (order by n desc) rk from hits)
  select case when count(*) = 1 then min(canon) end from ranked where rk = 1
$$;

-- Antwort einordnen: 1 zählt, 2 leer, 3 zählt nicht. d/i = Spieltag, sonst Umfrage.
create or replace function herd.resolve(p_pos int, txt text, d int, i int, out st int, out canon text, out lbl text) language plpgsql set search_path = herd as $$
declare q questions; t text := left(coalesce(txt, ''), 40); k text; seen text[];
begin
  select * into q from questions where pos = p_pos;
  k := key(t);
  if k = '' then st := 2; return; end if;
  if is_blocked(t) or k = any (q.blocked_keys) then st := 3; return; end if;
  canon := coalesce((select a.canon from aliases a where a.pos = p_pos and a.key = k),
                    (select m.canon from merges m where m.pos = p_pos and m.key = k), keyword_match(p_pos, t), fuzzy(p_pos, k));
  if canon is null then
    select array_agg(x.key order by x.n desc) into seen from (
      select t2.key, t2.n from tally t2 where t2.day = d and t2.idx = i
      union all select s.key, s.n from survey s where s.pos = p_pos
      order by 2 desc limit 3000) x;
    canon := coalesce(fuzzy_seen(seen, k), k);
  end if;
  if canon = any (q.blocked_keys) then st := 3; canon := null; return; end if;
  st := 1;
  t := regexp_replace(btrim(t), '\s+', ' ', 'g');
  lbl := coalesce((select l.label from labels l where l.pos = p_pos and l.canon = resolve.canon), upper(left(t, 1)) || substr(t, 2));
end $$;

-- Fragenkatalog neu einlesen (nach dem Seed)
create or replace function herd.rebuild() returns void language plpgsql set search_path = herd as $$
declare r record; k text; c text; prev text;
begin
  delete from aliases; delete from labels;
  for r in select a.*, first_value(a.name) over (partition by a.pos, a.grp order by a.ord) first from alias_raw a order by pos, grp, ord loop
    k := key(r.name); c := key(r.first);
    select canon into prev from aliases where pos = r.pos and key = k;
    if prev is not null and prev <> c then
      raise exception 'Doppelte Antwort "%" bei Frage %', r.name, r.pos + 1;
    end if;
    insert into aliases values (r.pos, k, c) on conflict do nothing;
    if r.ord = 0 then insert into labels values (r.pos, c, r.name) on conflict do nothing; end if;
  end loop;
  update questions q set blocked_keys = array(select key(x) from unnest(q.blocked) x);
  delete from keywords;
  insert into keywords select k.pos, key(k.kw), key(a.name) from keyword_raw k join alias_raw a on a.pos = k.pos and a.grp = k.grp and a.ord = 0
    where key(k.kw) <> '' on conflict do nothing;
end $$;

create or replace function herd.today() returns int language sql stable set search_path = herd as
$$ select (herd.now() at time zone 'Europe/Berlin')::date - (select start_date from config) + 1 $$;

create or replace function herd.per_day(d int) returns int language sql stable set search_path = herd as
$$ select coalesce((select s.n from day_size s where s.day = d),
  (select case when c.per_day_from is null or d >= c.per_day_from then c.per_day else c.per_day_before end from config c)) $$;
-- letzte Frage, die für die Serie beantwortet sein muss
create or replace function herd.streak_idx(d int) returns int language sql stable set search_path = herd as
$$ select coalesce((select s.done_at from day_size s where s.day = d), per_day(d)) - 1 $$;

-- Fragenreihenfolge: Tage laufen lückenlos durch die Liste, auch wenn sich die Zahl pro Tag ändert
create or replace function herd.pos_calc(d int, i int) returns int language plpgsql stable set search_path = herd as $$
declare c int := (select count(*) from questions); f int; k int; e int; cf config := cfg();
begin
  f := coalesce(cf.per_day_from, 1);
  k := case when d < f then (d - 1) * cf.per_day_before + i else (f - 1) * cf.per_day_before + (d - f) * cf.per_day + i end;
  if k >= 0 then
    for e in select pos from early order by pos loop
      if e <= k then k := k + 1; end if;
    end loop;
  end if;
  return (k % c + c) % c;
end $$;

create or replace function herd.pos_of(d int, i int) returns int language plpgsql set search_path = herd as $$
declare p int; c int;
begin
  select pos into p from schedule where day = d and idx = i;
  if p is null then
    p := pos_calc(d, i);
    insert into schedule values (d, i, p) on conflict do nothing returning pos into p;
    if p is not null then          -- erster Zugriff auf diesen Spieltag: Umfrage-Antworten als Startbestand übernehmen
      insert into tally (day, idx, key, label, n) select d, i, s.key, s.label, s.n from survey s where s.pos = p
        on conflict (day, idx, key) do update set n = tally.n + excluded.n;
      insert into asked select d, i, sum(s.n)::int from survey s where s.pos = p having sum(s.n) > 0
        on conflict (day, idx) do update set n = asked.n + excluded.n;
    end if;
    select pos into p from schedule where day = d and idx = i;
  end if;
  return p;
end $$;

create or replace function herd.top(d int, i int) returns int language sql stable set search_path = herd as
$$ select coalesce(max(n), 0) from tally where day = d and idx = i $$;
create or replace function herd.asked_n(d int, i int) returns int language sql stable set search_path = herd as
$$ select coalesce((select n from asked where day = d and idx = i), 0) $$;
create or replace function herd.points(n int, mx int) returns int language sql immutable as
$$ select case when mx > 0 then round(100.0 * n / mx)::int else 0 end $$;

create or replace function herd.board(d int, i int, mine text) returns jsonb language plpgsql set search_path = herd as $$
declare p int := pos_of(d, i); mx int := top(d, i); ak int := greatest(asked_n(d, i), 1); res jsonb; o tally; rk int;
begin
  select coalesce(jsonb_agg(x.j order by x.n desc, x.key), '[]') into res from (
    select t.n, t.key, jsonb_build_object('label', t.label, 'n', t.n, 'percent', round(100.0 * t.n / ak), 'points', points(t.n, mx),
      'mine', coalesce(t.key = mine, false)) j
    from tally t where t.day = d and t.idx = i
      and (t.key = mine or (not t.hidden and (t.n >= (cfg()).show_from or exists (select 1 from labels l where l.pos = p and l.canon = t.key))))
    order by t.n desc, t.key limit 6) x;
  if mine is not null and not res @> '[{"mine": true}]' then        -- eigene Antwort außerhalb der Tafel: mit Platz anhängen
    select * into o from tally where day = d and idx = i and key = mine;
    if found then
      select count(*) + 1 into rk from tally where day = d and idx = i and n > o.n;
      res := res || jsonb_build_object('label', o.label, 'n', o.n, 'percent', round(100.0 * o.n / ak), 'points', points(o.n, mx), 'mine', true, 'rank', rk);
    end if;
  end if;
  return res;
end $$;

create or replace function herd.result(d int, i int, st int, k text) returns jsonb language plpgsql set search_path = herd as $$
declare lbl text; votes int;
begin
  if st = 1 then select label, n into lbl, votes from tally where day = d and idx = i and key = k; end if;
  return jsonb_build_object('idx', i, 'question', (select text from questions where pos = pos_of(d, i)), 'asked', asked_n(d, i),
    'outcome', (array['open', 'counted', 'empty', 'blocked'])[st + 1], 'answer', lbl, 'votes', coalesce(votes, 0),
    'points', case when votes is null then 0 else points(votes, top(d, i)) end, 'board', board(d, i, case when st = 1 then k end));
end $$;

create or replace function herd.expire(p uuid, d int) returns void language sql set search_path = herd as $$
  update plays set status = 2 where player = p and day = d and status = 0
    and shown_at < herd.now() - make_interval(secs => ((herd.cfg()).seconds + (herd.cfg()).grace_seconds)::double precision)
$$;

-- Neue Spieler je Anschluss und Stunde begrenzen. Gespeichert wird nur ein Hash, höchstens zwei Stunden.
create or replace function herd.admit() returns void language plpgsql set search_path = herd, extensions, pg_catalog as $$
declare h jsonb := nullif(current_setting('request.headers', true), '')::jsonb; v_ip text; c int;
begin
  v_ip := coalesce(h->>'cf-connecting-ip', btrim(split_part(h->>'x-forwarded-for', ',', 1)));
  if v_ip is null or v_ip = '' then return; end if;
  insert into fresh values (md5(v_ip), date_trunc('hour', now()), 1) on conflict (ip, hour) do update set n = fresh.n + 1 returning fresh.n into c;
  if random() < 0.01 then delete from fresh where hour < now() - interval '2 hours'; end if;
  if c > (cfg()).max_new_per_ip then raise exception 'too-many'; end if;
end $$;

create or replace function herd.next(p uuid) returns jsonb language plpgsql set search_path = herd as $$
declare d int := today(); r plays; c int;
begin
  if p is null then raise exception 'no-player'; end if;
  perform expire(p, d);
  select * into r from plays where player = p and day = d and status = 0;
  if not found then
    select count(*) into c from plays where player = p and day = d;
    if c >= per_day(d) then raise exception 'done'; end if;
    if c = 0 and not exists (select 1 from plays where player = p) then perform admit(); end if;
    insert into plays (player, day, idx, pos, shown_at) values (p, d, c, pos_of(d, c), herd.now()) on conflict do nothing;
    select * into r from plays where player = p and day = d and idx = c;
  end if;
  return jsonb_build_object('day', d, 'idx', r.idx, 'question', (select text from questions where pos = r.pos), 'asked', asked_n(d, r.idx),
    'left', greatest(0, (cfg()).seconds - extract(epoch from herd.now() - r.shown_at)));
end $$;

create or replace function herd.answer(p uuid, d int, i int, txt text) returns jsonb language plpgsql set search_path = herd as $$
declare r plays; res record; st int; dup boolean;
begin
  if d is distinct from today() then raise exception 'new-day'; end if;
  select * into r from plays where player = p and day = d and idx = i for update;
  if not found then raise exception 'not-shown'; end if;
  if r.status <> 0 then return result(d, i, r.status, r.key); end if;            -- doppelt gesendet: erstes Ergebnis gilt
  if herd.now() - r.shown_at > make_interval(secs => ((cfg()).seconds + (cfg()).grace_seconds)::double precision) then
    select 2 as st, null::text as canon, null::text as lbl into res;
  else
    select * into res from resolve(r.pos, txt, d, i);
  end if;
  st := res.st;
  update plays set status = st, key = case when st = 1 then res.canon end where player = p and day = d and idx = i;
  if st = 1 then
    -- wer die Frage schon in der Umfrage beantwortet hat, zählt nicht doppelt
    dup := exists (select 1 from survey_done sd where sd.player = p and sd.pos = r.pos and sd.status = 1)
       and exists (select 1 from tally t where t.day = d and t.idx = i and t.key = res.canon);
    if not dup then
      insert into tally (day, idx, key, label, n) values (d, i, res.canon, res.lbl, 1) on conflict (day, idx, key) do update set n = tally.n + 1;
      insert into asked values (d, i, 1) on conflict (day, idx) do update set n = asked.n + 1;
    end if;
  end if;
  return result(d, i, st, res.canon);
end $$;

-- Verteilung aller Tagespunkte, 30 Sekunden zwischengespeichert
create or replace function herd.distribution(d int) returns herd.stats language plpgsql set search_path = herd as $$
declare v stats;
begin
  select * into v from stats where day = d and until > now();
  if found then return v; end if;
  with m as (select idx, max(n) top from tally where day = d group by idx),
  sc as (select sum(case when p.status = 1 then points(t.n, m.top) else 0 end)::int s
    from plays p left join tally t on t.day = p.day and t.idx = p.idx and t.key = p.key left join m on m.idx = p.idx
    where p.day = d and p.status > 0 group by p.player having count(*) = per_day(d)),
  h as (select s, count(*)::int c from sc group by s)
  select d, now() + interval '30 seconds', array_agg(coalesce(h.c, 0) order by g), coalesce(sum(h.c), 0)
    into v from generate_series(0, per_day(d) * 100) g left join h on h.s = g;
  insert into stats values (v.*) on conflict (day) do update set until = excluded.until, hist = excluded.hist, players = excluded.players;
  return v;
end $$;

create or replace function herd.state(p uuid) returns jsonb language plpgsql set search_path = herd as $$
declare c config := cfg(); d int := today(); res jsonb; total int; n int; s jsonb; dist stats; streak int := 0; r record; y jsonb; played boolean;
begin
  if p is not null then perform expire(p, d); end if;
  select coalesce(jsonb_agg(result(d, idx, status, key) order by idx), '[]') into res from plays where player = p and day = d and status <> 0;
  select coalesce(sum((x->>'points')::int), 0), count(*) into total, n from jsonb_array_elements(res) x;
  s := jsonb_build_object('day', d, 'perDay', per_day(d), 'seconds', c.seconds, 'maxPoints', per_day(d) * 100, 'today', asked_n(d, 0),
    'started', exists (select 1 from plays where player = p and day = d), 'done', n = per_day(d), 'sum', total, 'results', res);
  if n = per_day(d) then
    dist := distribution(d);
    for r in select day from plays where player = p and idx = streak_idx(day) and status > 0 order by day desc limit 1000 loop
      exit when r.day <> d - streak; streak := streak + 1;
    end loop;
    s := s || jsonb_build_object('streak', streak, 'players', dist.players);
    if dist.players >= 10 then
      s := s || jsonb_build_object('betterThan', floor(100.0 * (select coalesce(sum(v), 0) from unnest(dist.hist[1:total]) v) / dist.players));
    end if;
  end if;
  if d > 1 then
    played := exists (select 1 from plays where player = p and day = d - 1);
    select jsonb_agg(result(d - 1, g, coalesce(pl.status, 2), pl.key) order by g) into y
      from generate_series(0, per_day(d - 1) - 1) g left join plays pl on pl.player = p and pl.day = d - 1 and pl.idx = g;
    if exists (select 1 from jsonb_array_elements(y) x where (x->>'asked')::int > 0) then
      s := s || jsonb_build_object('yesterday', jsonb_build_object('day', d - 1, 'played', played,
        'sum', (select sum((x->>'points')::int) from jsonb_array_elements(y) x), 'results', y));
    end if;
  end if;
  return s;
end $$;

-- Pflege (nur Admin): Gruppen zusammenlegen, Antwort verstecken. Frage = 1 bis 5, Antwort = angezeigter Text.
create or replace function herd.merge_keys(d int, i int, von text, nach text) returns void language plpgsql set search_path = herd as $$
declare p int := pos_of(d, i); a tally;
begin
  select * into a from tally where day = d and idx = i and key = von;
  if a.key is null or von = nach then return; end if;
  insert into tally (day, idx, key, label, n) values (d, i, nach, coalesce((select label from labels where pos = p and canon = nach), a.label), 0) on conflict do nothing;
  update tally set n = n + a.n where day = d and idx = i and key = nach;
  delete from tally where day = d and idx = i and key = von;
  update plays set key = nach where day = d and idx = i and key = von;
  update merges set canon = nach where pos = p and canon = von;
  insert into merges values (p, von, nach) on conflict (pos, key) do update set canon = excluded.canon;
  delete from stats where day = d;
end $$;
create or replace function herd.merge(d int, frage int, von text, nach text) returns text language plpgsql set search_path = herd as $$
declare i int := frage - 1; a tally; b tally;
begin
  select * into a from tally where day = d and idx = i and (lower(label) = lower(von) or key = key(von));
  select * into b from tally where day = d and idx = i and (lower(label) = lower(nach) or key = key(nach));
  if a.key is null or b.key is null or a.key = b.key then raise exception 'Antwort nicht gefunden'; end if;
  perform merge_keys(d, i, a.key, b.key);
  return format('"%s" zählt jetzt als "%s"', a.label, b.label);
end $$;

-- Bestehende Antworten (heute und Umfrage) nach den aktuellen Regeln neu zuordnen, z. B. nach neuen Stichwörtern
create or replace function herd.reclassify() returns int language plpgsql set search_path = herd as $$
declare r record; c text; n int := 0;
begin
  for r in select t.day, t.idx, t.key, t.label, s.pos from tally t join schedule s on s.day = t.day and s.idx = t.idx
           where t.day >= today() and not exists (select 1 from labels l where l.pos = s.pos and l.canon = t.key) loop
    c := coalesce((select a.canon from aliases a where a.pos = r.pos and a.key = key(r.label)), keyword_match(r.pos, r.label));
    if c is not null and c <> r.key then perform merge_keys(r.day, r.idx, r.key, c); n := n + 1; end if;
  end loop;
  for r in select sv.* from survey sv where not exists (select 1 from labels l where l.pos = sv.pos and l.canon = sv.key) loop
    c := coalesce((select a.canon from aliases a where a.pos = r.pos and a.key = key(r.label)), keyword_match(r.pos, r.label));
    if c is not null and c <> r.key then
      insert into survey values (r.pos, c, (select label from labels where pos = r.pos and canon = c), r.n)
        on conflict (pos, key) do update set n = survey.n + excluded.n;
      delete from survey where pos = r.pos and key = r.key;
      n := n + 1;
    end if;
  end loop;
  return n;
end $$;

create or replace function herd.hide(d int, frage int, antwort text) returns int language sql set search_path = herd as
$$ update herd.tally set hidden = true where day = d and idx = frage - 1 and (lower(label) = lower(antwort) or key = herd.key(antwort)) returning n $$;

-- Umfrage: nächste Fragen, in der Reihenfolge der kommenden Spieltage, ohne schon beantwortete
create or replace function herd.survey_next(p uuid, lim int default 10) returns jsonb language plpgsql set search_path = herd as $$
declare c int := (select count(*) from questions); first int; qs jsonb;
begin
  if p is null then raise exception 'no-player'; end if;
  first := pos_calc(today(), 0);
  select coalesce(jsonb_agg(jsonb_build_object('pos', q.pos, 'question', q.text) order by (q.pos - first + c) % c), '[]') into qs
    from (select * from questions q where not exists (select 1 from survey_done sd where sd.player = p and sd.pos = q.pos)
          order by (q.pos - first + c) % c limit greatest(1, least(lim, 50))) q;
  return jsonb_build_object('questions', qs, 'total', c,
    'answered', (select count(*) from survey_done where player = p),
    'people', (select count(distinct player) from survey_done));
end $$;

-- Umfrage-Antwort. Ist die Frage heute schon im Spiel, zählt sie direkt für heute.
create or replace function herd.survey_answer(p uuid, p_pos int, txt text) returns jsonb language plpgsql set search_path = herd as $$
declare d int := today(); i int; res record;
begin
  if p is null or not exists (select 1 from questions where pos = p_pos) then raise exception 'not-shown'; end if;
  if exists (select 1 from survey_done where player = p and pos = p_pos) then return jsonb_build_object('status', 'duplicate'); end if;
  if not exists (select 1 from survey_done where player = p) and not exists (select 1 from plays where player = p) then perform admit(); end if;
  select idx into i from schedule where day = d and pos = p_pos;
  select * into res from resolve(p_pos, txt, case when i is not null then d end, i);
  if res.st = 1 then
    if i is not null then
      insert into tally (day, idx, key, label, n) values (d, i, res.canon, res.lbl, 1) on conflict (day, idx, key) do update set n = tally.n + 1;
      insert into asked values (d, i, 1) on conflict (day, idx) do update set n = asked.n + 1;
    else
      insert into survey values (p_pos, res.canon, res.lbl, 1) on conflict (pos, key) do update set n = survey.n + 1;
    end if;
  end if;
  insert into survey_done (player, pos, status) values (p, p_pos, res.st);
  return jsonb_build_object('status', (array['open', 'counted', 'empty', 'blocked'])[res.st + 1], 'answer', res.lbl);
end $$;

-- KI-Abgleich, Teil 1: offene Antworten sammeln. null = nichts zu tun oder zu früh (Kostenbremse).
create or replace function herd.ai_pending(lim int default 80) returns jsonb language plpgsql set search_path = herd as $$
declare c config := cfg(); job jsonb;
begin
  if not c.ai_enabled then return null; end if;
  if exists (select 1 from ai_runs where at > now() - make_interval(secs => c.ai_every_seconds)) then return null; end if;
  with open as (
    select s.pos, t.key, t.label, sum(t.n)::int n from tally t join schedule s on s.day = t.day and s.idx = t.idx
      where t.day >= today() and not t.hidden group by s.pos, t.key, t.label
    union all select sv.pos, sv.key, sv.label, sv.n from survey sv),
  todo as (
    select o.pos, o.key, max(o.label) label, sum(o.n)::int n from open o
      where not exists (select 1 from labels l where l.pos = o.pos and l.canon = o.key)
        and not exists (select 1 from ai_checked a where a.pos = o.pos and a.key = o.key)
      group by o.pos, o.key order by sum(o.n) desc limit lim)
  select jsonb_agg(jsonb_build_object('pos', q.pos, 'question', q.text,
      'groups', (select jsonb_agg(l.label order by l.label) from labels l where l.pos = q.pos),
      'new', (select jsonb_agg(jsonb_build_object('key', t.key, 'answer', t.label, 'votes', t.n) order by t.n desc) from todo t where t.pos = q.pos))
    order by q.pos) into job
  from questions q where q.pos in (select pos from todo);
  if job is null then return null; end if;
  insert into ai_runs (items) values ((select count(*) from jsonb_array_elements(job) j, jsonb_array_elements(j->'new')));
  return jsonb_build_object('model', c.ai_model, 'questions', job);
end $$;

-- KI-Abgleich, Teil 2: Entscheidungen übernehmen. [{pos, key, same_as, offensive}]
-- same_as = Name einer Gruppe oder einer anderen neuen Antwort derselben Frage, sonst null.
create or replace function herd.ai_apply(decisions jsonb) returns jsonb language plpgsql set search_path = herd as $$
declare dd jsonb; p int; k text; tgt text; r record; n_merged int := 0; hid int := 0;
begin
  for dd in select * from jsonb_array_elements(coalesce(decisions, '[]')) loop
    p := (dd->>'pos')::int; k := dd->>'key';
    continue when p is null or k is null;
    if coalesce((dd->>'offensive')::boolean, false) then
      update tally t set hidden = true from schedule s where s.day = t.day and s.idx = t.idx and s.pos = p and t.key = k and t.day >= today();
      delete from survey where pos = p and key = k;
      hid := hid + 1;
    elsif nullif(dd->>'same_as', '') is not null then
      tgt := coalesce((select l.canon from labels l where l.pos = p and lower(l.label) = lower(dd->>'same_as')),
                      (select t.key from tally t join schedule s on s.day = t.day and s.idx = t.idx where s.pos = p and t.day >= today() and lower(t.label) = lower(dd->>'same_as') limit 1),
                      (select sv.key from survey sv where sv.pos = p and lower(sv.label) = lower(dd->>'same_as') limit 1));
      if tgt is not null and tgt <> k then
        for r in select t.day, t.idx from tally t join schedule s on s.day = t.day and s.idx = t.idx where s.pos = p and t.key = k and t.day >= today() loop
          perform merge_keys(r.day, r.idx, k, tgt);
        end loop;
        for r in select * from survey where pos = p and key = k loop
          insert into survey values (p, tgt, coalesce((select label from labels where pos = p and canon = tgt), (select label from survey where pos = p and key = tgt), r.label), r.n)
            on conflict (pos, key) do update set n = survey.n + excluded.n;
          delete from survey where pos = p and key = k;
        end loop;
        insert into merges values (p, k, tgt) on conflict (pos, key) do update set canon = excluded.canon;
        n_merged := n_merged + 1;
      end if;
    end if;
    insert into ai_checked (pos, key) values (p, k) on conflict do nothing;
  end loop;
  update ai_runs set merged = n_merged, hidden = hid where id = (select max(id) from ai_runs);
  return jsonb_build_object('merged', n_merged, 'hidden', hid);
end $$;

-- Übung: eine vergangene Frage, bevorzugt eine, die der Spieler noch nicht geübt (und nicht gespielt) hat
create or replace function herd.practice_next(p uuid) returns jsonb language plpgsql set search_path = herd as $$
declare r record;
begin
  if p is null then raise exception 'no-player'; end if;
  select s.day, s.idx, s.pos into r from schedule s
    where s.day < today() and exists (select 1 from asked a where a.day = s.day and a.idx = s.idx and a.n > 0)
    order by (exists (select 1 from practice_done d where d.player = p and d.day = s.day and d.idx = s.idx)
              or exists (select 1 from plays pl where pl.player = p and pl.day = s.day and pl.idx = s.idx)), random()
    limit 1;
  if not found then raise exception 'no-practice'; end if;
  return jsonb_build_object('day', r.day, 'idx', r.idx, 'question', (select text from questions where pos = r.pos), 'asked', asked_n(r.day, r.idx),
    'available', (select count(*) from schedule s where s.day < today()));
end $$;

-- Übung: Antwort gegen den Endstand werten. Die Tafel des Tages bleibt unverändert.
-- Die erste Antwort eines Spielers auf diese Frage zählt als Umfrage-Antwort für den nächsten Durchlauf der Frage.
create or replace function herd.practice_answer(p uuid, d int, i int, txt text) returns jsonb language plpgsql set search_path = herd as $$
declare ps int; res record; v int; mx int;
begin
  select pos into ps from schedule where day = d and idx = i;
  if ps is null or d >= today() or p is null then raise exception 'not-shown'; end if;
  select * into res from resolve(ps, txt, d, i);
  if res.st = 1 then select n into v from tally where day = d and idx = i and key = res.canon; end if;
  mx := top(d, i);
  if res.st = 1 and not exists (select 1 from survey_done where player = p and pos = ps)
     and not exists (select 1 from plays pl join schedule s on s.day = pl.day and s.idx = pl.idx where pl.player = p and s.pos = ps) then
    insert into survey values (ps, res.canon, res.lbl, 1) on conflict (pos, key) do update set n = survey.n + 1;
    insert into survey_done (player, pos, status) values (p, ps, 1);
  end if;
  insert into practice_done (player, day, idx) values (p, d, i) on conflict do nothing;
  return jsonb_build_object('practice', true, 'day', d, 'idx', i, 'question', (select text from questions where pos = ps), 'asked', asked_n(d, i),
    'outcome', (array['open', 'counted', 'empty', 'blocked'])[res.st + 1],
    'answer', coalesce((select label from tally where day = d and idx = i and key = res.canon), res.lbl),
    'votes', coalesce(v, 0), 'points', case when v is null then 0 else points(v, mx) end,
    'board', board(d, i, case when v is not null then res.canon end));
end $$;

-- Geheimer Neustart: heutige Antworten des Spielers aus der Zählung nehmen und löschen
create or replace function herd.reset_player(p uuid) returns jsonb language plpgsql set search_path = herd as $$
declare d int := today(); r plays; n int := 0;
begin
  for r in select * from plays where player = p and day = d for update loop
    if r.status = 1 then
      update tally set n = tally.n - 1 where day = d and idx = r.idx and key = r.key;
      delete from tally where day = d and idx = r.idx and key = r.key and tally.n <= 0;
      update asked set n = asked.n - 1 where day = d and idx = r.idx;
    end if;
    n := n + 1;
  end loop;
  delete from plays where player = p and day = d;
  delete from stats where day = d;
  return jsonb_build_object('removed', n);
end $$;

-- Öffentliche Schnittstelle
create or replace function public.herd_state(player uuid default null) returns jsonb language sql security definer set search_path = '' as
$$ select herd.state(player) $$;
create or replace function public.herd_next(player uuid) returns jsonb language sql security definer set search_path = '' as
$$ select herd.next(player) $$;
create or replace function public.herd_answer(player uuid, day int, idx int, answer text) returns jsonb language sql security definer set search_path = '' as
$$ select herd.answer(player, day, idx, answer) $$;
create or replace function public.herd_practice_next(player uuid) returns jsonb language sql security definer set search_path = '' as
$$ select herd.practice_next(player) $$;
create or replace function public.herd_practice_answer(player uuid, day int, idx int, answer text) returns jsonb language sql security definer set search_path = '' as
$$ select herd.practice_answer(player, day, idx, answer) $$;
create or replace function public.herd_reset(player uuid) returns jsonb language sql security definer set search_path = '' as
$$ select herd.reset_player(player) $$;
create or replace function public.herd_survey_next(player uuid) returns jsonb language sql security definer set search_path = '' as
$$ select herd.survey_next(player) $$;
create or replace function public.herd_survey_answer(player uuid, pos int, answer text) returns jsonb language sql security definer set search_path = '' as
$$ select herd.survey_answer(player, pos, answer) $$;

revoke all on all functions in schema herd from public;
revoke all on function public.herd_state(uuid), public.herd_next(uuid), public.herd_answer(uuid, int, int, text),
  public.herd_survey_next(uuid), public.herd_survey_answer(uuid, int, text),
  public.herd_practice_next(uuid), public.herd_practice_answer(uuid, int, int, text), public.herd_reset(uuid) from public;
grant execute on function public.herd_state(uuid), public.herd_next(uuid), public.herd_answer(uuid, int, int, text),
  public.herd_survey_next(uuid), public.herd_survey_answer(uuid, int, text),
  public.herd_practice_next(uuid), public.herd_practice_answer(uuid, int, int, text), public.herd_reset(uuid) to anon, authenticated;

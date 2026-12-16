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
create table if not exists herd.questions(pos int primary key, text text not null, blocked text[] not null default '{}', blocked_keys text[] not null default '{}');
create table if not exists herd.alias_raw(pos int, grp int, ord int, name text, primary key(pos, grp, ord));
create table if not exists herd.aliases(pos int, key text, canon text not null, primary key(pos, key));
create table if not exists herd.labels(pos int, canon text, label text not null, primary key(pos, canon));
create table if not exists herd.merges(pos int, key text, canon text not null, primary key(pos, key));
create table if not exists herd.schedule(day int, idx int, pos int not null, primary key(day, idx));
create table if not exists herd.plays(player uuid, day int, idx int, pos int not null, shown_at timestamptz not null,
  status smallint not null default 0, key text, primary key(player, day, idx));
create index if not exists plays_day on herd.plays(day, idx, key);
create table if not exists herd.tally(day int, idx int, key text, label text not null, n int not null,
  hidden boolean not null default false, primary key(day, idx, key));
create index if not exists tally_rank on herd.tally(day, idx, n desc);
create table if not exists herd.asked(day int, idx int, n int not null, primary key(day, idx));
create table if not exists herd.stats(day int primary key, until timestamptz not null, hist int[] not null, players int not null);
create table if not exists herd.fresh(ip text, hour timestamptz, n int not null, primary key(ip, hour));
-- status: 0 gezeigt, 1 gezählt, 2 leer oder zu spät, 3 zählt nicht

-- Spielzeit. Tests können sie mit set_config('herd.now', ...) festsetzen. pg_catalog.now() ausdrücklich, sonst ruft sie sich selbst auf.
create or replace function herd.now() returns timestamptz language sql stable set search_path = pg_catalog as
$$ select coalesce(nullif(current_setting('herd.now', true), '')::timestamptz, pg_catalog.now()) $$;

create or replace function herd.cfg() returns herd.config language sql stable set search_path = herd as
$$ select * from herd.config $$;

-- "einen Nagel", "Nägel", "NAGEL!" -> "nagel"
create or replace function herd.key(t text) returns text language plpgsql stable set search_path = herd, extensions, pg_catalog as $$
declare s text; w text[];
begin
  s := extensions.unaccent(replace(lower(coalesce(t, '')), 'ß', 'ss'));
  s := replace(replace(replace(s, 'ae', 'a'), 'oe', 'o'), 'ue', 'u');
  s := btrim(regexp_replace(s, '[^[:alnum:]]+', ' ', 'g'));
  if s = '' then return ''; end if;
  w := string_to_array(s, ' ');
  while array_length(w, 1) > 1 and w[1] = any ('{ein,eine,einen,einem,einer,der,die,das,den,dem,des,mein,meine,meinen,meiner,sein,seine,seinen,ihr,ihre,ihren,zum,zur,im,in,ins,am,an,auf,aufs,mit,etwas}'::text[]) loop
    w := w[2:];
  end loop;
  return regexp_replace(array_to_string(w, ''), '^(.{4,}?)(en|n|e|s)$', '\1');   -- Mehrzahl grob abschneiden
end $$;

-- Wortanfänge, die nie zählen und nie angezeigt werden
create or replace function herd.is_blocked(t text) returns boolean language sql stable set search_path = herd, extensions, pg_catalog as $$
  with w as (select string_to_array(btrim(regexp_replace(replace(replace(replace(
      extensions.unaccent(replace(lower(coalesce(t, '')), 'ß', 'ss')), 'ae', 'a'), 'oe', 'o'), 'ue', 'u'), '[^[:alnum:]]+', ' ', 'g')), ' ') a)
  select exists (select 1 from w, unnest(w.a || array_to_string(w.a, '')) x,
    unnest('{fick,fotz,hure,nutte,neger,nigg,kanak,hitler,nazi,schwuchtel,wichs,arschloch,missgeburt,spasti,vergas,judensau,heilhit,schlampe,vergewalt,transe,zigeuner,kinderporn}'::text[]) b
    where starts_with(x, b))
$$;

-- Tippfehler gegen bekannte Antworten: eindeutiger Treffer, gleicher Anfangsbuchstabe
create or replace function herd.fuzzy(p int, k text) returns text language plpgsql stable set search_path = herd, extensions, pg_catalog as $$
declare mx int := case when length(k) >= 9 then 2 else 1 end; hits text[];
begin
  if length(k) < 5 then return null; end if;
  with c as (select a.canon, extensions.levenshtein(k, a.key) d from herd.aliases a
      where a.pos = p and length(a.key) >= 5 and left(a.key, 1) = left(k, 1) and abs(length(a.key) - length(k)) <= mx),
    m as (select min(d) md from c)
  select array_agg(distinct c.canon) into hits from c, m where c.d = m.md and c.d <= mx;
  return case when array_length(hits, 1) = 1 then hits[1] end;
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
end $$;

create or replace function herd.today() returns int language sql stable set search_path = herd as
$$ select (herd.now() at time zone 'Europe/Berlin')::date - (select start_date from config) + 1 $$;

create or replace function herd.pos_of(d int, i int) returns int language plpgsql set search_path = herd as $$
declare p int; c int;
begin
  select pos into p from schedule where day = d and idx = i;
  if p is null then
    select count(*) into c from questions;
    p := (((d - 1) * (cfg()).per_day + i) % c + c) % c;
    insert into schedule values (d, i, p) on conflict do nothing;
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
    if c >= (cfg()).per_day then raise exception 'done'; end if;
    if c = 0 and not exists (select 1 from plays where player = p) then perform admit(); end if;
    insert into plays (player, day, idx, pos, shown_at) values (p, d, c, pos_of(d, c), herd.now()) on conflict do nothing;
    select * into r from plays where player = p and day = d and idx = c;
  end if;
  return jsonb_build_object('day', d, 'idx', r.idx, 'question', (select text from questions where pos = r.pos), 'asked', asked_n(d, r.idx),
    'left', greatest(0, (cfg()).seconds - extract(epoch from herd.now() - r.shown_at)));
end $$;

create or replace function herd.answer(p uuid, d int, i int, txt text) returns jsonb language plpgsql set search_path = herd as $$
declare r plays; q questions; t text := left(coalesce(txt, ''), 40); k text; v_canon text; st int; lbl text;
begin
  if d is distinct from today() then raise exception 'new-day'; end if;
  select * into r from plays where player = p and day = d and idx = i for update;
  if not found then raise exception 'not-shown'; end if;
  if r.status <> 0 then return result(d, i, r.status, r.key); end if;            -- doppelt gesendet: erstes Ergebnis gilt
  select * into q from questions where pos = r.pos;
  k := key(t);
  if herd.now() - r.shown_at > make_interval(secs => ((cfg()).seconds + (cfg()).grace_seconds)::double precision) or k = '' then st := 2;
  elsif is_blocked(t) or k = any (q.blocked_keys) then st := 3;
  else
    v_canon := coalesce((select a.canon from aliases a where a.pos = r.pos and a.key = k),
                      (select m.canon from merges m where m.pos = r.pos and m.key = k), fuzzy(r.pos, k), k);
    if v_canon = any (q.blocked_keys) then st := 3; else st := 1; end if;
  end if;
  update plays set status = st, key = case when st = 1 then v_canon end where player = p and day = d and idx = i;
  if st = 1 then
    t := regexp_replace(btrim(t), '\s+', ' ', 'g');
    lbl := coalesce((select label from labels where pos = r.pos and labels.canon = v_canon), upper(left(t, 1)) || substr(t, 2));
    insert into tally (day, idx, key, label, n) values (d, i, v_canon, lbl, 1) on conflict (day, idx, key) do update set n = tally.n + 1;
    insert into asked values (d, i, 1) on conflict (day, idx) do update set n = asked.n + 1;
  end if;
  return result(d, i, st, v_canon);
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
    where p.day = d and p.status > 0 group by p.player having count(*) = (cfg()).per_day),
  h as (select s, count(*)::int c from sc group by s)
  select d, now() + interval '30 seconds', array_agg(coalesce(h.c, 0) order by g), coalesce(sum(h.c), 0)
    into v from generate_series(0, (cfg()).per_day * 100) g left join h on h.s = g;
  insert into stats values (v.*) on conflict (day) do update set until = excluded.until, hist = excluded.hist, players = excluded.players;
  return v;
end $$;

create or replace function herd.state(p uuid) returns jsonb language plpgsql set search_path = herd as $$
declare c config := cfg(); d int := today(); res jsonb; total int; n int; s jsonb; dist stats; streak int := 0; r record; y jsonb; played boolean;
begin
  if p is not null then perform expire(p, d); end if;
  select coalesce(jsonb_agg(result(d, idx, status, key) order by idx), '[]') into res from plays where player = p and day = d and status <> 0;
  select coalesce(sum((x->>'points')::int), 0), count(*) into total, n from jsonb_array_elements(res) x;
  s := jsonb_build_object('day', d, 'perDay', c.per_day, 'seconds', c.seconds, 'maxPoints', c.per_day * 100, 'today', asked_n(d, 0),
    'started', exists (select 1 from plays where player = p and day = d), 'done', n = c.per_day, 'sum', total, 'results', res);
  if n = c.per_day then
    dist := distribution(d);
    for r in select day from plays where player = p and idx = c.per_day - 1 and status > 0 order by day desc limit 1000 loop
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
      from generate_series(0, c.per_day - 1) g left join plays pl on pl.player = p and pl.day = d - 1 and pl.idx = g;
    if exists (select 1 from jsonb_array_elements(y) x where (x->>'asked')::int > 0) then
      s := s || jsonb_build_object('yesterday', jsonb_build_object('day', d - 1, 'played', played,
        'sum', (select sum((x->>'points')::int) from jsonb_array_elements(y) x), 'results', y));
    end if;
  end if;
  return s;
end $$;

-- Pflege (nur Admin): Gruppen zusammenlegen, Antwort verstecken. Frage = 1 bis 5, Antwort = angezeigter Text.
create or replace function herd.merge(d int, frage int, von text, nach text) returns text language plpgsql set search_path = herd as $$
declare i int := frage - 1; p int := pos_of(d, frage - 1); a tally; b tally;
begin
  select * into a from tally where day = d and idx = i and (lower(label) = lower(von) or key = key(von));
  select * into b from tally where day = d and idx = i and (lower(label) = lower(nach) or key = key(nach));
  if a.key is null or b.key is null or a.key = b.key then raise exception 'Antwort nicht gefunden'; end if;
  update tally set n = n + a.n where day = d and idx = i and key = b.key;
  delete from tally where day = d and idx = i and key = a.key;
  update plays set key = b.key where day = d and idx = i and key = a.key;
  update merges set canon = b.key where pos = p and canon = a.key;
  insert into merges values (p, a.key, b.key) on conflict (pos, key) do update set canon = excluded.canon;
  delete from stats where day = d;
  return format('"%s" zählt jetzt als "%s"', a.label, b.label);
end $$;
create or replace function herd.hide(d int, frage int, antwort text) returns int language sql set search_path = herd as
$$ update herd.tally set hidden = true where day = d and idx = frage - 1 and (lower(label) = lower(antwort) or key = herd.key(antwort)) returning n $$;

-- Öffentliche Schnittstelle
create or replace function public.herd_state(player uuid default null) returns jsonb language sql security definer set search_path = '' as
$$ select herd.state(player) $$;
create or replace function public.herd_next(player uuid) returns jsonb language sql security definer set search_path = '' as
$$ select herd.next(player) $$;
create or replace function public.herd_answer(player uuid, day int, idx int, answer text) returns jsonb language sql security definer set search_path = '' as
$$ select herd.answer(player, day, idx, answer) $$;

revoke all on all functions in schema herd from public;
revoke all on function public.herd_state(uuid), public.herd_next(uuid), public.herd_answer(uuid, int, int, text) from public;
grant execute on function public.herd_state(uuid), public.herd_next(uuid), public.herd_answer(uuid, int, int, text) to anon, authenticated;

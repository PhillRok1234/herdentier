-- Einmalig am 19.12.2026 (Tag 4): heute schon 7 statt 5 Fragen.
-- Die zwei Zusatzfragen (Katalog 115 und 116) werden fest auf Tag 4 gelegt. Alle anderen Tage behalten ihre Fragen,
-- Weihnachten bleibt am 24.12., Silvester am 31.12. Bestehende Antworten werden nicht angefasst.
-- Wer heute schon 5 Fragen gespielt hat, kann die 2 neuen nachspielen; für die Serie reichen heute 5 Antworten.
do $$
begin
  if herd.today() <> 4 then raise exception 'nur für Tag 4 gedacht, heute ist Tag %', herd.today(); end if;
  if (select text from herd.questions where pos = 115) is distinct from 'Name something people put on toast.'
     or (select text from herd.questions where pos = 116) is distinct from 'Name something people forget to charge.' then
    raise exception 'Zusatzfragen fehlen im Katalog: erst seed.sql einspielen';
  end if;
  if exists (select 1 from herd.schedule where day = 4 and idx >= 5) or exists (select 1 from herd.day_size where day = 4) then
    raise exception 'Tag 4 ist schon umgestellt';
  end if;
  insert into herd.schedule (day, idx, pos) values (4, 5, 115), (4, 6, 116);   -- zuerst festlegen, dann freischalten
  insert into herd.day_size (day, n, done_at) values (4, 7, 5);
  delete from herd.stats where day = 4;                                          -- Punkteverteilung neu rechnen
end $$;
select day, idx, pos from herd.schedule where day = 4 order by idx;

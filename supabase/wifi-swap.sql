-- 19.12.2026: Platz 39 war ein Doppel von Platz 115 (Toast, an Tag 4 gespielt). Platz 39 wird zur WLAN-Frage.
-- Die 6 alten Umfrage-Stimmen zu Toast an Platz 39 werden gesichert und entfernt, damit sie nicht in die neue Frage laufen.
-- Erst nach schema.sql und seed.sql ausführen. Bricht ab, wenn Platz 39 schon gespielt wurde.
do $$
begin
  if exists (select 1 from herd.schedule where pos = 39) or exists (select 1 from herd.plays where pos = 39) then
    raise exception 'Platz 39 wurde schon gespielt, nichts geändert';
  end if;
  if (select text from herd.questions where pos = 39) not like '%Wi-Fi%' then
    raise exception 'seed.sql fehlt noch, nichts geändert';
  end if;
  create table if not exists herd.bak_20261219_survey39 as select * from herd.survey where pos = 39;
  create table if not exists herd.bak_20261219_survey_done39 as select * from herd.survey_done where pos = 39;
  delete from herd.survey where pos = 39;
  delete from herd.survey_done where pos = 39;
end $$;
select (select count(*) from herd.questions) questions, (select text from herd.questions where pos = 39) pos39,
  (select count(*) from herd.bak_20261219_survey39) saved_survey, (select count(*) from herd.survey where pos = 39) left_survey,
  herd.pos_calc(7, 5) day7_idx5, herd.pos_calc(9, 4) xmas, herd.pos_calc(16, 1) nye,
  array(select herd.pos_calc(18, i) from generate_series(0, 6) i) day18;

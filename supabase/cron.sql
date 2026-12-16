-- Zeitplan für den KI-Abgleich: alle 5 Minuten die Edge Function anstoßen.
-- Die Kostenbremse in herd.ai_pending() verhindert häufigere Läufe, auch wenn die Funktion öfter aufgerufen wird.
create extension if not exists pg_cron;
create extension if not exists pg_net with schema extensions;
select cron.unschedule(jobid) from cron.job where jobname = 'sheeple-ai';
select cron.schedule('sheeple-ai', '*/5 * * * *',
  $$ select net.http_post(url := 'https://rtsgvgjyusbfapepgeux.supabase.co/functions/v1/herd-ai', body := '{}'::jsonb, timeout_milliseconds := 60000) $$);

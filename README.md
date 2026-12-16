# Sheeple · the daily flock (Arbeitstitel, Repo heißt noch herdentier)

Tägliches Umfragespiel. Fünf Fragen, 20 Sekunden je Antwort. Die bisherigen Spieler des Tages sind die Umfrage; die häufigste Antwort bringt 100 Punkte. Eine Pixel-Herde zeigt, wie viele schon gespielt haben, und rennt nach jeder Antwort in die Gatter der häufigsten Antworten.

- **Seite:** `docs/index.html`, ausgeliefert über GitHub Pages. Eine Datei, keine Fremdpakete.
- **Daten und Regeln:** Postgres bei Supabase, `supabase/schema.sql`. Die Seite ruft nur `herd_state`, `herd_next` und `herd_answer` auf.
- **Fragen:** `questions.txt`, eingespielt mit `npm run seed` (erzeugt `supabase/seed.sql`). Neue Fragen nur unten anhängen.

## Umfrage (Startbestand)
`https://phillrok1234.github.io/sheeple/?survey` – Freunde und Familie beantworten Fragen ohne Uhr und Punkte, in der Reihenfolge der kommenden Spieltage.
Die Antworten liegen in `herd.survey` und werden beim ersten Spielzugriff auf die Frage zum Startbestand des Tages. Läuft die Frage heute schon, zählt die Antwort direkt.
Wer eine Frage in der Umfrage beantwortet hat, zählt im Spiel nicht doppelt.

## KI-Abgleich (gleiche Bedeutung)
Edge Function `supabase/functions/herd-ai` (JWT-Prüfung aus), angestoßen alle 5 Minuten per `supabase/cron.sql`.
Sie holt mit `herd.ai_pending()` neue, nicht zugeordnete Antworten, fragt Claude und übernimmt das Ergebnis mit `herd.ai_apply()`.
Gelernte Zuordnungen landen in `herd.merges` und gelten sofort für künftige Antworten. Anstößiges wird ausgeblendet.
Einstellungen: `herd.config.ai_enabled`, `ai_model` (claude-haiku-5-5), `ai_every_seconds`. Protokoll: `select * from herd.ai_runs order by id desc limit 20;`
Secret `ANTHROPIC_API_KEY` unter Edge Functions -> Secrets.

## Lokal

    npm install
    npm test                 # Spielregeln gegen eine lokale Postgres-Datenbank
    FAKE=300 npm run dev     # http://localhost:4321 mit 300 erfundenen Spielern

## Regeln
- Punkte = Stimmen der eigenen Antwort / Stimmen der häufigsten Antwort × 100. Die eigene Stimme zählt mit.
- Punkte laufen bis Mitternacht (Berlin), danach ist der Tag endgültig.
- Der Zähler ist echt, es gibt keine erfundenen Startstimmen.
- Schreibweisen, Mehrzahl und Tippfehler werden zusammengefasst. Unbekannte Antworten sehen andere erst ab 3 Stimmen.
- Beleidigungen und pro Frage gesperrte Antworten zählen nicht.
- Die Uhr läuft auf dem Server. Neuladen verlängert die Zeit nicht.
- Höchstens 60 neue Spieler je Anschluss und Stunde.

## Pflege (SQL-Editor bei Supabase)

    select herd.merge(<tag>, <frage 1-5>, 'falsch', 'richtig');   -- zwei Antworten zusammenlegen
    select herd.hide(<tag>, <frage 1-5>, 'antwort');              -- Antwort von der Tafel nehmen
    select label, n, hidden from herd.tally where day = herd.today() and idx = 0 order by n desc;

## Daten
Pro Spieler eine Zufallskennung im Browser und die Antwortgruppe je Frage. Von der IP-Adresse nur ein Hash, höchstens zwei Stunden.

## Vor dem Start
Impressum und Datenschutzseite, Name und Domain, Startdatum in `herd.config`, mehr Fragen (50 = 10 Tage).

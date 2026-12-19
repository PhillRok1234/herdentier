// Sheeple: KI-Abgleich gleicher Bedeutung. Läuft als Supabase Edge Function, angestoßen von pg_cron.
// Kostenbremse sitzt in der Datenbank (herd.ai_pending): höchstens ein Lauf je config.ai_every_seconds.
// Secret: ANTHROPIC_API_KEY (Edge Functions -> Secrets). SUPABASE_DB_URL stellt Supabase selbst bereit.
import Anthropic from "npm:@anthropic-ai/sdk@1.21";
import { zodOutputFormat } from "npm:@anthropic-ai/sdk@1.21/helpers/zod";
import { z } from "npm:zod@4";
import postgres from "npm:postgres@3.4";

const sql = postgres(Deno.env.get("SUPABASE_DB_URL")!, { max: 1, prepare: false });
const client = new Anthropic();

const Decisions = z.object({
  decisions: z.array(z.object({
    pos: z.number().int(),
    key: z.string(),
    same_as: z.string().nullable(),
    offensive: z.boolean(),
  })),
});

const SYSTEM = `You keep the answer board of "Sheeple", a Family Feud style survey game. Players answer prompts like "Name something grandparents always say." in a few words, and the most common answer wins.

You get questions as JSON. Each has "groups" (the existing answer groups) and "new" (answers that matched no group yet, with a "key" and their vote count). Decide for every new answer:

- same_as: give a group only if a game show host would count it as the SAME answer: a synonym, a paraphrase, a typo or spelling variant, the same thing in another language, or the group plus detail that does not change what it is ("type on their laptop" = "Type", "buy a villa" = "Buy a house"). Write the group exactly as in "groups". If it fits no group but is the same answer as another new answer of the same question, give that other answer exactly as written in "answer", choosing the one with more votes. Otherwise null.
- offensive: true only for answers that must never appear on a public, family-friendly board: slurs, hate, sexual content involving minors, harassment of real people, or extreme violence. Crude but harmless answers (fart, sex, booze) are fine.

Merge only when a host would clearly accept it. Never put a specific thing into a broad catch-all group: coffee is not "Drink", chocolate is not "Food", a dog is not "Animal", an iPhone is not "Electronics". A specific thing and a category stay apart, and so do different things that sound alike: astronomy is not astrology, a car is not a holiday. When unsure, return null. Return exactly one decision per new answer, using its "pos" and "key" unchanged.`;

async function run(): Promise<Record<string, unknown>> {
  const [{ job }] = await sql`select herd.ai_pending() as job`;
  if (!job) return { skipped: true };
  const items = job.questions.flatMap((q: { pos: number; new: { key: string }[] }) => q.new.map((n) => ({ pos: q.pos, key: n.key })));
  try {
    const response = await client.messages.parse({
      model: job.model,
      max_tokens: 16000,
      output_config: { effort: "low", format: zodOutputFormat(Decisions) },
      system: SYSTEM,
      messages: [{ role: "user", content: JSON.stringify(job.questions) }],
    });
    if (response.stop_reason === "refusal" || !response.parsed_output) {
      // Nicht endlos wiederholen: alles als geprüft markieren, nichts ändern
      await sql`select herd.ai_apply(${sql.json(items.map((i: object) => ({ ...i, same_as: null, offensive: false })))})`;
      await sql`update herd.ai_runs set error = ${"no decision: " + response.stop_reason} where id = (select max(id) from herd.ai_runs)`;
      return { items: items.length, stop_reason: response.stop_reason };
    }
    const known = new Set(items.map((i: { pos: number; key: string }) => `${i.pos}:${i.key}`));
    const decisions = response.parsed_output.decisions.filter((d) => known.has(`${d.pos}:${d.key}`));
    const [{ r }] = await sql`select herd.ai_apply(${sql.json(decisions)}) as r`;
    return { items: items.length, ...r, input_tokens: response.usage.input_tokens, output_tokens: response.usage.output_tokens };
  } catch (error) {
    const msg = error instanceof Anthropic.APIError ? `API ${error.status}: ${error.message}` : String(error);
    await sql`update herd.ai_runs set error = ${msg.slice(0, 500)} where id = (select max(id) from herd.ai_runs)`;
    return { error: msg };
  }
}

Deno.serve(async () => Response.json(await run()));

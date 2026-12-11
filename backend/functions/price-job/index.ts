// Daily card-price refresh. Only this project's database may start it: the caller must send the job key
// that lives in the private schema, and the database confirms it. The price-feed key stays in the function's secrets.
import "jsr:@supabase/functions-js/edge-runtime.d.ts";
import { createClient } from "jsr:@supabase/supabase-js@2";

const API = "https://www.pokemonpricetracker.com/api/v2";
const KEY = Deno.env.get("PRICE_API_KEY") ?? "";
const SOURCE = "PokemonPriceTracker (TCGplayer market)";
const PROBE_PARAMS = new Set(["search", "set", "setId", "language", "limit", "tcgPlayerId", "cardNumber", "number", "offset", "sortBy"]);

const reply = (status: number, body: unknown) =>
  new Response(JSON.stringify(body), { status, headers: { "Content-Type": "application/json" } });
const sleep = (ms: number) => new Promise((r) => setTimeout(r, ms));
const digits = (s: unknown) => String(s ?? "").split("/").map((p) => p.replace(/\D/g, "").replace(/^0+/, "")).join("/");

async function feed(params: Record<string, string>) {
  const qs = new URLSearchParams({ language: "japanese", ...params });
  const r = await fetch(`${API}/cards?${qs}`, { headers: { Authorization: `Bearer ${KEY}` } });
  const remaining = r.headers.get("x-ratelimit-daily-remaining");
  if (!r.ok) return { ok: false, status: r.status, remaining, card: null as any };
  const j = await r.json().catch(() => null);
  const d = j?.data;
  return { ok: true, status: r.status, remaining, card: Array.isArray(d) ? d[0] ?? null : d ?? null };
}

Deno.serve(async (req: Request) => {
  if (req.method !== "POST") return reply(405, { error: "POST only" });
  const db = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, { auth: { persistSession: false } });
  const { data: ok } = await db.rpc("job_key_ok", { k: req.headers.get("x-job-key") ?? "" });
  if (ok !== true) return reply(401, { error: "not allowed" });
  if (!KEY) return reply(500, { error: "PRICE_API_KEY is not set" });

  let body: any = {};
  try {
    body = await req.json();
  } catch {
    body = {};
  }
  const max = Math.max(1, Math.min(Number(body.max) || 60, 60));

  // Look at what the feed returns for a query. Read-only.
  if (body.mode === "probe") {
    const qs = new URLSearchParams();
    for (const [k, v] of Object.entries(body.params ?? {})) if (PROBE_PARAMS.has(k)) qs.set(k, String(v));
    const r = await fetch(`${API}/cards?${qs}`, { headers: { Authorization: `Bearer ${KEY}` } });
    const text = await r.text();
    return reply(200, { status: r.status, remaining: r.headers.get("x-ratelimit-daily-remaining"), body: text.slice(0, Math.min(Number(body.chars) || 4000, 20000)) });
  }

  // Find each card in the feed once: search by name and number, accept only an exact number match,
  // and keep the feed's id so later refreshes ask for exactly that card.
  if (body.mode === "match") {
    const { data: todo, error } = await db.rpc("price_todo", { p_mode: "match" });
    if (error) return reply(500, { error: "could not read cards" });
    const out: unknown[] = [];
    let remaining: string | null = null;
    for (const c of (todo as any[]).slice(0, max)) {
      const f = await feed({ search: c.q, limit: "1" });
      remaining = f.remaining ?? remaining;
      if (!f.ok) {
        out.push([c.id, "feed error " + f.status]);
        if (f.status === 429 || f.status === 402 || f.status === 403) break;
      } else if (!f.card) out.push([c.id, "not found"]);
      else if (digits(f.card.cardNumber) !== digits(c.num)) out.push([c.id, "wrong card", f.card.name, f.card.cardNumber]);
      else {
        const market = typeof f.card.prices?.market === "number" ? f.card.prices.market : null;
        await db.rpc("price_match_save", { p_card: c.id, p_ref: String(f.card.tcgPlayerId), p_name: `${f.card.name} | ${f.card.setName}`.slice(0, 200), p_price: market });
        out.push([c.id, "ok", market]);
      }
      await sleep(1100);
    }
    return reply(200, { remaining, results: out });
  }

  // The daily run: ask the feed for each matched card and let the database apply or refuse the price.
  if (body.mode === "refresh") {
    const { data: todo, error } = await db.rpc("price_todo", { p_mode: "refresh" });
    if (error) return reply(500, { error: "could not read cards" });
    const tally: Record<string, number> = {};
    let remaining: string | null = null;
    for (const c of (todo as any[]).slice(0, max)) {
      const f = await feed({ tcgPlayerId: c.ref, limit: "1" });
      remaining = f.remaining ?? remaining;
      let res = "feed error";
      if (f.ok) {
        const same = f.card && String(f.card.tcgPlayerId) === String(c.ref);
        const market = same && typeof f.card.prices?.market === "number" ? f.card.prices.market : null;
        const r = await db.rpc("price_set", { p_card: c.id, p_value: market, p_source: SOURCE });
        res = r.error ? "db error" : String(r.data);
      } else if (f.status === 429 || f.status === 402 || f.status === 403) {
        tally["stopped: feed limit"] = 1;
        break;
      }
      tally[res] = (tally[res] ?? 0) + 1;
      await sleep(1100);
    }
    return reply(200, { remaining, tally });
  }

  return reply(200, { result: "nothing to do" });
});

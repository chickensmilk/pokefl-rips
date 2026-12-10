// Receives Shopify's "order paid" and "refund created" messages and turns them into pack credits.
// Nothing here trusts the caller: every message must carry Shopify's signature for this store,
// and the database only ever credits an order once.
import "jsr:@supabase/functions-js/edge-runtime.d.ts";
import { createClient } from "jsr:@supabase/supabase-js@2";

const SECRET = Deno.env.get("SHOPIFY_WEBHOOK_SECRET") ?? "";
const PACKS_BY_SKU: Record<string, number> = { "RIP-1": 1, "RIP-5": 5, "RIP-10": 10 };
const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i;

function b64ToBytes(s: string): Uint8Array {
  const bin = atob(s);
  const out = new Uint8Array(bin.length);
  for (let i = 0; i < bin.length; i++) out[i] = bin.charCodeAt(i);
  return out;
}

async function signedByShopify(raw: ArrayBuffer, header: string | null): Promise<boolean> {
  if (!SECRET || !header) return false;
  let given: Uint8Array;
  try {
    given = b64ToBytes(header);
  } catch {
    return false;
  }
  const key = await crypto.subtle.importKey("raw", new TextEncoder().encode(SECRET), { name: "HMAC", hash: "SHA-256" }, false, ["verify"]);
  return await crypto.subtle.verify("HMAC", key, given, raw);
}

const reply = (status: number, body: unknown) =>
  new Response(JSON.stringify(body), { status, headers: { "Content-Type": "application/json" } });

Deno.serve(async (req: Request) => {
  if (req.method !== "POST") return reply(405, { error: "POST only" });
  const raw = await req.arrayBuffer();
  if (!(await signedByShopify(raw, req.headers.get("x-shopify-hmac-sha256")))) return reply(401, { error: "bad signature" });

  let body: any;
  try {
    body = JSON.parse(new TextDecoder().decode(raw));
  } catch {
    return reply(400, { error: "bad json" });
  }
  const topic = req.headers.get("x-shopify-topic") ?? "";
  const db = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, { auth: { persistSession: false } });

  if (topic === "orders/paid") {
    let packs = 0;
    for (const li of body.line_items ?? []) {
      const per = PACKS_BY_SKU[String(li.sku ?? "")];
      const qty = Number(li.quantity);
      if (per && Number.isInteger(qty) && qty > 0) packs += per * qty;
    }
    if (packs < 1) return reply(200, { result: "no packs in this order" });
    const attr = (body.note_attributes ?? []).find((a: any) => a?.name === "rips_uid");
    const uid = attr && UUID.test(String(attr.value)) ? String(attr.value) : null;
    const email = body.email ?? body.contact_email ?? body.customer?.email ?? null;
    const { data, error } = await db.rpc("credit_order", {
      p_order_id: body.id,
      p_order_name: body.name ?? null,
      p_email: email,
      p_user: uid,
      p_packs: packs,
    });
    if (error) return reply(500, { error: "could not record the order" });
    return reply(200, { result: data });
  }

  if (topic === "refunds/create") {
    // Only take packs back when a pack line was actually refunded.
    const refundedPack = (body.refund_line_items ?? []).some((r: any) => PACKS_BY_SKU[String(r?.line_item?.sku ?? "")]);
    if (!refundedPack) return reply(200, { result: "no packs refunded" });
    const { data, error } = await db.rpc("refund_order", { p_order_id: body.order_id });
    if (error) return reply(500, { error: "could not record the refund" });
    return reply(200, { result: data });
  }

  return reply(200, { result: "ignored" });
});

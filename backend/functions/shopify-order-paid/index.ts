// Receives Shopify's order messages: paid orders become pack credits or confirmed vault shipments,
// refunds take packs back, fulfilments mark shipments sent, cancellations return cards to the vault.
// Nothing here trusts the caller: every message must carry Shopify's signature for this store,
// and the database only ever credits an order once.
import "jsr:@supabase/functions-js/edge-runtime.d.ts";
import { createClient } from "jsr:@supabase/supabase-js@2";

const SECRET = Deno.env.get("SHOPIFY_WEBHOOK_SECRET") ?? "";
const PACKS_BY_SKU: Record<string, number> = { "RIP-1": 1, "RIP-5": 5, "RIP-10": 10 };
const SHIP_PAID = "RIP-SHIP-PAID";
const SHIP_SKUS = new Set(["RIP-SHIP-FREE", SHIP_PAID]);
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
    const attrOf = (name: string) => {
      const a = (body.note_attributes ?? []).find((x: any) => x?.name === name);
      return a && UUID.test(String(a.value)) ? String(a.value) : null;
    };
    const uid = attrOf("rips_uid");
    const results: Record<string, unknown> = {};

    // Packs bought.
    let packs = 0;
    let shipSku: string | null = null;
    for (const li of body.line_items ?? []) {
      const sku = String(li.sku ?? "");
      const per = PACKS_BY_SKU[sku];
      const qty = Number(li.quantity);
      if (per && Number.isInteger(qty) && qty > 0) packs += per * qty;
      if (SHIP_SKUS.has(sku)) shipSku = shipSku === SHIP_PAID ? shipSku : sku;
    }
    if (packs > 0) {
      const email = body.email ?? body.contact_email ?? body.customer?.email ?? null;
      const { data, error } = await db.rpc("credit_order", {
        p_order_id: body.id,
        p_order_name: body.name ?? null,
        p_email: email,
        p_user: uid,
        p_packs: packs,
      });
      if (error) return reply(500, { error: "could not record the order" });
      results.packs = data;
    }

    // A vault shipment: the order carries the shipment the app started. The database decides whether it counts.
    if (shipSku) {
      const shipment = attrOf("rips_ship");
      if (!shipment) results.shipment = "no shipment id on the order";
      else {
        const { data, error } = await db.rpc("ship_paid", {
          p_shipment: shipment,
          p_user: uid,
          p_order_id: body.id,
          p_order_name: body.name ?? null,
          p_paid_variant: shipSku === SHIP_PAID,
        });
        if (error) return reply(500, { error: "could not record the shipment" });
        results.shipment = data;
      }
    }
    return reply(200, Object.keys(results).length ? results : { result: "nothing for rips in this order" });
  }

  if (topic === "orders/fulfilled") {
    const f = (body.fulfillments ?? []).find((x: any) => x?.tracking_number || x?.tracking_url) ?? {};
    const { data, error } = await db.rpc("ship_sent", {
      p_order_id: body.id,
      p_tracking: f.tracking_number ? String(f.tracking_number).slice(0, 80) : null,
      p_url: typeof f.tracking_url === "string" && /^https:\/\//.test(f.tracking_url) ? f.tracking_url.slice(0, 300) : null,
    });
    if (error) return reply(500, { error: "could not record the fulfillment" });
    return reply(200, { result: data });
  }

  if (topic === "orders/cancelled") {
    const { data, error } = await db.rpc("ship_cancel", { p_order_id: body.id });
    if (error) return reply(500, { error: "could not record the cancellation" });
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

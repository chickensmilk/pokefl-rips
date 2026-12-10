# PokeFL Rips backend (Supabase project `pokefl-rips`)

- `migrations/` is the database: cards, odds, accounts, orders, rips and pulls, plus the functions that open packs and credit orders. The browser can only read its own rows; every change goes through these functions.
- `functions/shopify-order-paid/` receives Shopify's signed "order paid" and "refund created" messages and adds or removes packs.

No keys or passwords live in this folder. The Shopify signing key is stored in Supabase as the secret `SHOPIFY_WEBHOOK_SECRET`.

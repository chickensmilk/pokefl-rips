-- Test mode for a single account (the shop owner's): its packs draw Splash cards only.
-- Every other account keeps the published odds. Test rips are marked (rips.test) so they can be told apart later.
-- Applied Dec 11 2026: adds profiles.test_base_only and rips.test, private.draw_pack(p_base_only boolean),
-- and public.rip(n) now reads the account's flag, passes it to draw_pack and marks the rip.
-- Turn on:  update public.profiles set test_base_only = true  where id = '<account id>';
-- Turn off: update public.profiles set test_base_only = false where id = '<account id>';
alter table public.profiles add column test_base_only boolean not null default false;
alter table public.rips add column test boolean not null default false;
-- (function bodies as deployed: see the Supabase migration "owner_test_mode")

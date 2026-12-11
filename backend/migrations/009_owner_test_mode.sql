-- One account at a time can be set to draw Splash cards only (profiles.test_base_only), for the shop owner's
-- pre-launch testing. Every other account keeps the published odds. Rips are stored the same way for all
-- accounts; nothing marks them. Applied Dec 11 2026: private.draw_pack(p_base_only boolean), and public.rip(n)
-- reads the account's flag and passes it to draw_pack. (rips.test exists but is unused and always false.)
-- Turn on:  update public.profiles set test_base_only = true  where id = '<account id>';
-- Turn off: update public.profiles set test_base_only = false where id = '<account id>';
alter table public.profiles add column test_base_only boolean not null default false;

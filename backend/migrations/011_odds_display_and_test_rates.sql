-- How the app states the odds: 'percent' (exact percentages) or 'labels' (C common, R rare, SR secret rare).
alter table public.settings add column odds_display text not null default 'percent' check (odds_display in ('percent','labels'));

-- Owner's stress-test settings (Dec 11 2026, temporary): Big Wave 0.002%, Tidal Wave 0.001%, shown as rarity letters.
-- The site is open to everyone and every account draws at these rates. Launch values were 940/50/10 with percentages.
update public.settings set w_base = 99997, w_hit = 2, w_grail = 1, odds_display = 'labels', prelaunch = false where id = 1;
update public.profiles set test_base_only = false where test_base_only;

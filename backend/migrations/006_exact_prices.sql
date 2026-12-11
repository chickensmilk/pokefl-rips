-- Card values to the cent. A pull keeps the value it had when it was ripped.
alter table public.cards alter column value type numeric(10,2);
alter table public.pulls alter column value type numeric(10,2);
update public.cards set value = market;
-- For the daily price refresh: where the price came from, when it was last checked,
-- the card's id in the price feed, and a lock for cards priced by hand.
alter table public.cards add column price_source text, add column price_checked_at timestamptz,
  add column price_ref text, add column price_locked boolean not null default false;

-- Base (Splash) cards are shown at the feed's market price plus a markup chosen by the shop owner (62%),
-- to sit close to PriceCharting. Big Wave and chase cards are shown at market. "market" keeps the raw feed price.
alter table public.settings add column base_markup numeric(5,3) not null default 1.620 check (base_markup >= 1 and base_markup <= 3);

create or replace function public.price_set(p_card text, p_value numeric, p_source text) returns text
language plpgsql security definer set search_path = '' as $$
declare c public.cards; m numeric(10,2) := round(p_value, 2); shown numeric(10,2);
begin
  select * into c from public.cards where id = p_card for update;
  if not found then return 'unknown card'; end if;
  if c.price_locked then return 'locked'; end if;
  if m is null or m <= 0 then
    insert into public.price_log(card_id, old_value, new_value, applied, note) values (c.id, c.value, m, false, 'no usable price');
    return 'no usable price';
  end if;
  if c.price_checked_at is not null and (m > c.market * 1.6 or m < c.market * 0.4) then
    insert into public.price_log(card_id, old_value, new_value, applied, note) values (c.id, c.market, m, false, 'market moved over 60%, needs a look');
    return 'held: big change';
  end if;
  shown := case when c.tier = 'base' then round(m * (select base_markup from public.settings where id = 1), 2) else m end;
  if shown <> c.value then
    insert into public.price_log(card_id, old_value, new_value, applied, note) values (c.id, c.value, shown, true, p_source);
  end if;
  update public.cards set value = shown, market = m, price_source = p_source, price_checked_at = now() where id = c.id;
  return 'ok';
end $$;
revoke execute on function public.price_set(text, numeric, text) from public, anon, authenticated;
grant execute on function public.price_set(text, numeric, text) to service_role;

insert into public.price_log(card_id, old_value, new_value, applied, note)
  select id, value, round(market * 1.62, 2), true, 'base markup 62% set by PokeFL' from public.cards where tier = 'base' and not price_locked;
update public.cards set value = round(market * 1.62, 2) where tier = 'base' and not price_locked;

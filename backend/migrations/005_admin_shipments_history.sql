-- Packing list for the shop owner: shipments waiting to be packed first, then those sent in the last 30 days,
-- each with the cards the server says belong in it.
create or replace function public.admin_shipments() returns jsonb
language plpgsql stable security definer set search_path = '' as $$
begin
  if not exists (select 1 from public.profiles where id = (select auth.uid()) and is_admin) then raise exception 'not allowed'; end if;
  return coalesce((select jsonb_agg(x order by (x->>'status' = 'shipped'), x->>'paid_at') from (
    select jsonb_build_object('id', s.id, 'status', s.status, 'order', s.order_name, 'order_id', s.shopify_order_id,
      'email', p.email, 'paid_at', s.paid_at, 'shipped_at', s.shipped_at, 'tracking', s.tracking, 'fee_due', s.fee_due,
      'cards', (select jsonb_agg(jsonb_build_object('name', c.name, 'set', c.set_name, 'img', c.img, 'value', pl.value, 'tier', pl.tier) order by pl.value desc, c.name)
                from public.pulls pl join public.cards c on c.id = pl.card_id where pl.shipment_id = s.id)) x
    from public.shipments s join public.profiles p on p.id = s.user_id
    where s.status in ('paid','review') or (s.status = 'shipped' and s.shipped_at > now() - interval '30 days')) t), '[]'::jsonb);
end $$;
revoke execute on function public.admin_shipments() from public, anon;
grant execute on function public.admin_shipments() to authenticated;

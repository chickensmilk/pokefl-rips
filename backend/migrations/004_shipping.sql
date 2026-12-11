-- Shipping from the vault.
-- A shipment is started in the app (server picks the cards and decides whether a fee is due),
-- the customer enters the address in Shopify checkout, and Shopify's "order paid" message confirms it.
create table public.shipments(
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references public.profiles(id),
  status text not null default 'checkout' check (status in ('checkout','paid','review','shipped','cancelled')),
  fee_due boolean not null,
  cards int not null check (cards > 0),
  shopify_order_id bigint unique,
  order_name text,
  tracking text,
  tracking_url text,
  created_at timestamptz not null default now(),
  paid_at timestamptz,
  shipped_at timestamptz
);
create index shipments_user on public.shipments (user_id, created_at desc);
-- one open (unpaid) shipment per account
create unique index shipments_one_open on public.shipments (user_id) where status = 'checkout';
alter table public.pulls add column shipment_id uuid references public.shipments(id);
create index pulls_shipment on public.pulls (shipment_id) where shipment_id is not null;
alter table public.profiles add column is_admin boolean not null default false;

alter table public.shipments enable row level security;
create policy "own shipments" on public.shipments for select to authenticated using (user_id = (select auth.uid()));
grant select on public.shipments to authenticated;

-- Start (or refresh) this account's shipment: every card still in the vault goes in.
-- Free when it is the account's first shipment, covers 5+ packs, or includes a Big Wave / Tidal Wave card.
create or replace function public.ship_start() returns jsonb
language plpgsql security definer set search_path = '' as $$
declare uid uuid := (select auth.uid()); sid uuid; n int; packs int; big boolean; first_one boolean; free boolean;
begin
  if uid is null then raise exception 'sign in first'; end if;
  perform 1 from public.profiles where id = uid for update;
  select id into sid from public.shipments where user_id = uid and status = 'checkout';
  if sid is not null then update public.pulls set shipment_id = null where shipment_id = sid; end if;
  select count(*), count(distinct rip_id), coalesce(bool_or(tier <> 'base'), false) into n, packs, big
    from public.pulls where user_id = uid and shipped_at is null and shipment_id is null;
  if n = 0 then
    if sid is not null then update public.shipments set status = 'cancelled' where id = sid; end if;
    raise exception 'nothing to ship';
  end if;
  first_one := not exists (select 1 from public.shipments where user_id = uid and status in ('paid','review','shipped'));
  free := first_one or packs >= 5 or big;
  if sid is null then
    insert into public.shipments (user_id, fee_due, cards) values (uid, not free, n) returning id into sid;
  else
    update public.shipments set fee_due = not free, cards = n, created_at = now() where id = sid;
  end if;
  update public.pulls set shipment_id = sid where user_id = uid and shipped_at is null and shipment_id is null;
  return jsonb_build_object('shipment', sid, 'free', free, 'cards', n);
end $$;

-- Shopify says the shipment order is paid. Confirms it once; anything odd is parked for review, never shipped blind.
create or replace function public.ship_paid(p_shipment uuid, p_user uuid, p_order_id bigint, p_order_name text, p_paid_variant boolean) returns text
language plpgsql security definer set search_path = '' as $$
declare s public.shipments;
begin
  if exists (select 1 from public.shipments where shopify_order_id = p_order_id) then return 'duplicate'; end if;
  select * into s from public.shipments where id = p_shipment for update;
  if not found then return 'unknown shipment'; end if;
  if p_user is not null and p_user <> s.user_id then return 'wrong account'; end if;
  if s.status <> 'checkout' then return 'shipment not open'; end if;
  if s.fee_due and not p_paid_variant then
    update public.shipments set status = 'review', shopify_order_id = p_order_id, order_name = p_order_name, paid_at = now() where id = s.id;
    return 'fee not paid, held for review';
  end if;
  update public.shipments set status = 'paid', shopify_order_id = p_order_id, order_name = p_order_name, paid_at = now() where id = s.id;
  return 'confirmed';
end $$;

-- Shopify says the order was fulfilled: the cards have left.
create or replace function public.ship_sent(p_order_id bigint, p_tracking text, p_url text) returns text
language plpgsql security definer set search_path = '' as $$
declare s public.shipments;
begin
  select * into s from public.shipments where shopify_order_id = p_order_id for update;
  if not found then return 'not a shipment'; end if;
  if s.status not in ('paid','shipped') then return 'shipment not confirmed'; end if;
  update public.shipments set status = 'shipped', shipped_at = coalesce(shipped_at, now()),
    tracking = coalesce(p_tracking, tracking), tracking_url = coalesce(p_url, tracking_url) where id = s.id;
  update public.pulls set shipped_at = coalesce(shipped_at, now()) where shipment_id = s.id;
  return 'shipped';
end $$;

-- Shopify says the order was cancelled before it shipped: the cards go back to the vault.
create or replace function public.ship_cancel(p_order_id bigint) returns text
language plpgsql security definer set search_path = '' as $$
declare s public.shipments;
begin
  select * into s from public.shipments where shopify_order_id = p_order_id for update;
  if not found then return 'not a shipment'; end if;
  if s.status not in ('paid','review') then return 'left as is'; end if;
  update public.pulls set shipment_id = null where shipment_id = s.id and shipped_at is null;
  update public.shipments set status = 'cancelled' where id = s.id;
  return 'cancelled, cards back in vault';
end $$;

-- Packing list for the shop owner (superseded by 005: also returns shipments sent in the last 30 days).
create or replace function public.admin_shipments() returns jsonb
language plpgsql stable security definer set search_path = '' as $$
begin
  if not exists (select 1 from public.profiles where id = (select auth.uid()) and is_admin) then raise exception 'not allowed'; end if;
  return coalesce((select jsonb_agg(x order by x->>'paid_at') from (
    select jsonb_build_object('id', s.id, 'status', s.status, 'order', s.order_name, 'order_id', s.shopify_order_id,
      'email', p.email, 'paid_at', s.paid_at, 'fee_due', s.fee_due,
      'cards', (select jsonb_agg(jsonb_build_object('name', c.name, 'set', c.set_name, 'img', c.img, 'value', pl.value, 'tier', pl.tier) order by pl.value desc, c.name)
                from public.pulls pl join public.cards c on c.id = pl.card_id where pl.shipment_id = s.id)) x
    from public.shipments s join public.profiles p on p.id = s.user_id where s.status in ('paid','review')) t), '[]'::jsonb);
end $$;

revoke execute on function public.ship_start(), public.ship_paid(uuid, uuid, bigint, text, boolean), public.ship_sent(bigint, text, text), public.ship_cancel(bigint), public.admin_shipments() from public, anon, authenticated;
grant execute on function public.ship_start(), public.admin_shipments() to authenticated;
grant execute on function public.ship_paid(uuid, uuid, bigint, text, boolean), public.ship_sent(bigint, text, text), public.ship_cancel(bigint) to service_role;

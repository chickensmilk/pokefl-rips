-- PokeFL Rips core schema. Everything that decides who owns what runs here on the server, never in the browser.
create extension if not exists pgcrypto with schema extensions;
create schema if not exists private;

create table public.cards(
  id text primary key,
  tier text not null check (tier in ('base','hit','grail')),
  name text not null,
  set_name text not null,
  market numeric(10,2) not null,
  value int not null,
  img text not null,
  active boolean not null default true
);
create table public.settings(
  id int primary key default 1 check (id = 1),
  w_base int not null default 940,
  w_hit int not null default 50,
  w_grail int not null default 10,
  pack_size int not null default 3
);
insert into public.settings(id) values (1);

create table public.profiles(
  id uuid primary key references auth.users(id) on delete cascade,
  email text not null,
  credits int not null default 0 check (credits >= 0),
  flagged boolean not null default false,
  created_at timestamptz not null default now()
);
create table public.orders(
  shopify_order_id bigint primary key,
  order_name text,
  email text,
  user_id uuid references public.profiles(id),
  packs int not null check (packs > 0),
  status text not null default 'pending' check (status in ('pending','credited','refunded')),
  credited_at timestamptz,
  created_at timestamptz not null default now()
);
create index orders_pending_email on public.orders (lower(email)) where status = 'pending';
create index orders_user on public.orders (user_id);
create table public.rips(
  id bigint generated always as identity primary key,
  share_id uuid not null default gen_random_uuid() unique,
  user_id uuid not null references public.profiles(id),
  batch uuid not null,
  created_at timestamptz not null default now()
);
create index rips_user on public.rips (user_id, id desc);
create table public.pulls(
  id bigint generated always as identity primary key,
  rip_id bigint not null references public.rips(id),
  user_id uuid not null references public.profiles(id),
  card_id text not null references public.cards(id),
  tier text not null,
  value int not null,
  market numeric(10,2) not null,
  shipped_at timestamptz,
  created_at timestamptz not null default now()
);
create index pulls_user on public.pulls (user_id, id desc);
create index pulls_rip on public.pulls (rip_id);

alter table public.cards enable row level security;
alter table public.settings enable row level security;
alter table public.profiles enable row level security;
alter table public.orders enable row level security;
alter table public.rips enable row level security;
alter table public.pulls enable row level security;

-- The browser may only read. Every write goes through the functions below.
create policy "cards are public" on public.cards for select to anon, authenticated using (true);
create policy "odds are public" on public.settings for select to anon, authenticated using (true);
create policy "own profile" on public.profiles for select to authenticated using (id = (select auth.uid()));
create policy "own orders" on public.orders for select to authenticated using (user_id = (select auth.uid()));
create policy "own rips" on public.rips for select to authenticated using (user_id = (select auth.uid()));
create policy "own pulls" on public.pulls for select to authenticated using (user_id = (select auth.uid()));
grant select on public.cards, public.settings to anon, authenticated;
grant select on public.profiles, public.orders, public.rips, public.pulls to authenticated;

-- Unbiased random number in [0,1) from the database's cryptographic source.
create function private.rand() returns double precision language sql volatile set search_path = '' as $$
  select (('x' || encode(extensions.gen_random_bytes(6), 'hex'))::bit(48)::bigint)::double precision / 281474976710656.0
$$;

-- One pack: the top card's tier is rolled against the published odds, the rest are Splash cards, no repeats in a pack.
create function private.draw_pack() returns table(card_id text, pos int) language plpgsql volatile set search_path = '' as $$
declare s public.settings; r double precision; t text; top text;
begin
  select * into s from public.settings where id = 1;
  r := private.rand() * (s.w_base + s.w_hit + s.w_grail);
  t := case when r < s.w_grail then 'grail' when r < s.w_grail + s.w_hit then 'hit' else 'base' end;
  select c.id into top from public.cards c where c.tier = t and c.active order by private.rand() limit 1;
  if top is null then
    select c.id into top from public.cards c where c.tier = 'base' and c.active order by private.rand() limit 1;
  end if;
  if top is null then raise exception 'no cards available'; end if;
  return query select top, 1;
  return query select x.id, (row_number() over ())::int + 1
    from (select c.id from public.cards c where c.tier = 'base' and c.active and c.id <> top order by private.rand() limit greatest(s.pack_size - 1, 0)) x;
end $$;

-- Open n packs for the signed-in user. Takes the packs and creates the cards in one step, so neither can happen without the other.
create function public.rip(n int default 1) returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare uid uuid := auth.uid(); b uuid := gen_random_uuid(); rid bigint; sid uuid; i int; out jsonb := '[]'::jsonb; cards jsonb;
begin
  if uid is null then raise exception 'sign in first' using errcode = '28000'; end if;
  if n is null or n < 1 or n > 50 then raise exception 'choose between 1 and 50 packs' using errcode = '22023'; end if;
  update public.profiles set credits = credits - n where id = uid and credits >= n and not flagged;
  if not found then raise exception 'not enough packs' using errcode = 'P0001'; end if;
  for i in 1..n loop
    insert into public.rips(user_id, batch) values (uid, b) returning id, share_id into rid, sid;
    with d as (select * from private.draw_pack()),
    ins as (
      insert into public.pulls(rip_id, user_id, card_id, tier, value, market)
      select rid, uid, c.id, c.tier, c.value, c.market from d join public.cards c on c.id = d.card_id order by d.pos
      returning id, card_id, tier, value
    )
    select jsonb_agg(jsonb_build_object('pull_id', ins.id, 'card_id', ins.card_id, 'tier', ins.tier, 'value', ins.value, 'name', c.name, 'set', c.set_name, 'img', c.img, 'market', c.market) order by ins.id)
      into cards from ins join public.cards c on c.id = ins.card_id;
    out := out || jsonb_build_object('rip_id', rid, 'share_id', sid, 'cards', cards);
  end loop;
  return jsonb_build_object('batch', b, 'credits', (select credits from public.profiles where id = uid), 'rips', out);
end $$;

-- A shared rip, looked up by its unguessable share id. Shows the cards only, never who pulled them.
create function public.shared_rip(share uuid) returns jsonb language sql stable security definer set search_path = '' as $$
  select jsonb_build_object('created_at', r.created_at, 'cards',
    (select jsonb_agg(jsonb_build_object('card_id', p.card_id, 'tier', p.tier, 'value', p.value, 'name', c.name, 'set', c.set_name, 'img', c.img) order by p.id)
       from public.pulls p join public.cards c on c.id = p.card_id where p.rip_id = r.id))
  from public.rips r where r.share_id = share
$$;

-- Record a paid Shopify order and add its packs. Safe to call twice: an order is only ever credited once.
create function public.credit_order(p_order_id bigint, p_order_name text, p_email text, p_user uuid, p_packs int) returns text
language plpgsql volatile security definer set search_path = '' as $$
declare uid uuid; st text;
begin
  if p_packs is null or p_packs < 1 then return 'no packs'; end if;
  select id into uid from public.profiles where id = p_user;
  if uid is null and p_email is not null then
    select p.id into uid from public.profiles p join auth.users u on u.id = p.id
     where lower(u.email) = lower(p_email) and u.email_confirmed_at is not null limit 1;
  end if;
  insert into public.orders(shopify_order_id, order_name, email, user_id, packs, status, credited_at)
  values (p_order_id, p_order_name, p_email, uid, p_packs, case when uid is null then 'pending' else 'credited' end, case when uid is null then null else now() end)
  on conflict (shopify_order_id) do nothing;
  if not found then return 'duplicate'; end if;
  if uid is null then return 'pending'; end if;
  update public.profiles set credits = credits + p_packs where id = uid;
  return 'credited';
end $$;

-- Refund or chargeback: take back unopened packs; flag the account if they were already opened.
create function public.refund_order(p_order_id bigint) returns text language plpgsql volatile security definer set search_path = '' as $$
declare o public.orders; have int;
begin
  select * into o from public.orders where shopify_order_id = p_order_id for update;
  if not found then return 'unknown'; end if;
  if o.status = 'refunded' then return 'duplicate'; end if;
  update public.orders set status = 'refunded' where shopify_order_id = p_order_id;
  if o.status = 'pending' or o.user_id is null then return 'refunded'; end if;
  select credits into have from public.profiles where id = o.user_id for update;
  update public.profiles set credits = greatest(have - o.packs, 0), flagged = flagged or have < o.packs where id = o.user_id;
  return case when have < o.packs then 'refunded, packs already opened' else 'refunded' end;
end $$;

-- After sign-in: release packs bought with this account's verified email before the account existed.
create function public.claim_orders() returns int language plpgsql volatile security definer set search_path = '' as $$
declare uid uuid := auth.uid(); em text; got int;
begin
  if uid is null then raise exception 'sign in first' using errcode = '28000'; end if;
  select email into em from auth.users where id = uid and email_confirmed_at is not null;
  if em is null then return 0; end if;
  with c as (
    update public.orders set user_id = uid, status = 'credited', credited_at = now()
     where status = 'pending' and lower(email) = lower(em) returning packs
  ) select coalesce(sum(packs), 0) into got from c;
  if got > 0 then update public.profiles set credits = credits + got where id = uid; end if;
  return got;
end $$;

create function private.handle_new_user() returns trigger language plpgsql security definer set search_path = '' as $$
begin
  insert into public.profiles(id, email) values (new.id, coalesce(new.email, '')) on conflict (id) do nothing;
  return new;
end $$;
create trigger on_auth_user_created after insert on auth.users for each row execute function private.handle_new_user();

revoke all on function public.rip(int), public.shared_rip(uuid), public.credit_order(bigint, text, text, uuid, int), public.refund_order(bigint), public.claim_orders() from public, anon, authenticated;
revoke all on all functions in schema private from public, anon, authenticated;
grant execute on function public.rip(int), public.claim_orders() to authenticated;
grant execute on function public.shared_rip(uuid) to anon, authenticated;
grant execute on function public.credit_order(bigint, text, text, uuid, int), public.refund_order(bigint) to service_role;

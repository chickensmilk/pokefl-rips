-- Daily card prices from a price feed (PokemonPriceTracker, TCGplayer market prices for Japanese cards).
-- The edge function price-job does the fetching; the database decides what is applied.
create extension if not exists pg_net;
create extension if not exists pg_cron;

-- Only this database may start the job: it sends a key kept in the private schema and the function asks the database to confirm it.
create table private.job_secret(id int primary key default 1 check (id = 1), k text not null default encode(extensions.gen_random_bytes(32), 'hex'));
insert into private.job_secret default values;
revoke all on private.job_secret from public, anon, authenticated;
create or replace function public.job_key_ok(k text) returns boolean language sql stable security definer set search_path = '' as $$
  select exists (select 1 from private.job_secret s where s.k = job_key_ok.k);
$$;

-- Every price change, and every refused change, is logged.
create table public.price_log(id bigint generated always as identity primary key, card_id text not null references public.cards(id),
  old_value numeric(10,2), new_value numeric(10,2), applied boolean not null, note text, at timestamptz not null default now());
alter table public.price_log enable row level security;

-- Feed matching: the search used to find the card, its card number, the feed's id (price_ref), and the first price seen.
alter table public.cards add column feed_query text, add column feed_number text, add column feed_price numeric(10,2), add column feed_name text, add column feed_checked_at timestamptz;
update public.cards c set feed_number = v.num, feed_query = v.q || ' ' || v.num from (values
 ('s.dustox','Dustox','195/193'),('s.budew','Budew','196/193'),('s.magcargo','Ethan''s Magcargo','197/193'),('s.heliolisk','Heliolisk','201/193'),
 ('s.togekiss','Togekiss','203/193'),('s.trevenant','Hop''s Trevenant','204/193'),('s.medicham','Medicham','207/193'),('s.spiritomb','Cynthia''s Spiritomb','208/193'),
 ('s.obstagoon','Galarian Obstagoon','209/193'),('s.dreepy','Dreepy','211/193'),('s.drakloak','Drakloak','212/193'),('s.rotom','Fan Rotom','213/193'),
 ('s.fomantis','Fomantis','082/081'),('s.dhelmise','Dhelmise','088/081'),('s.zarude','Zarude','090/081'),('s.toucannon','Toucannon','092/081'),('s.silvally','Silvally','093/081'),
 ('s.cutiefly','Cutiefly','078/071'),('s.meltan','Meltan','081/071'),('s.zamazenta','Zamazenta','107/098'),('s.rotom2','Rotom','074/063'),
 ('s.marshadow','Marshadow','069/063'),('s.steelix','Steelix','073/063'),('s.alakazam','Alakazam','071/063'),('s.snover','Snover','067/063'),
 ('s.exeggutor','Alolan Exeggutor','104/103'),('s.toxtricity','Toxtricity','109/103'),('s.lycanroc','Lycanroc','113/103'),('s.scraggy','Scraggy','116/103'),
 ('s.gholdengo','Gholdengo','118/103'),('s.kommoo','Kommo-o','119/103'),('s.orthworm','Orthworm','081/071'),('s.bronzor','Bronzor','074/071'),
 ('g.rayquaza','Rayquaza V','076/067'),('g.lugia','Lugia V','110/098'),('g.charizard','Charizard ex','201/165'),('g.umbreon','Umbreon ex','217/187'),('g.pikachu','Pikachu ex','132/106'),
 ('h.umbreon-vmax','Umbreon VMAX','245/184'),('h.umbreon-v','Umbreon V','244/184'),('h.mimikyu-vmax','Mimikyu VMAX','234/184'),('h.sylveon-vmax','Sylveon VMAX','232/184'),
 ('h.sylveon-v','Sylveon V','231/184'),('h.blaziken-vmax','Blaziken VMAX','217/184'),('h.blaziken-v','Blaziken V','216/184'),
 ('h.zardbraixen-hr','Charizard & Braixen GX','075/064'),('h.zardbraixen-sr','Charizard & Braixen GX','067/064'),('h.mzard-ex','M Charizard EX','002/021'),
 ('h.zard-vstar-hr','Charizard VSTAR','118/100'),('h.zard-ex-cp6','Charizard EX','012/087'),('h.zard-v-sar','Charizard V','211/172'),('h.zard-ur','Charizard ex','139/108'),
 ('h.gengar-sar','Gengar ex','131/103'),('h.gengar-prime','Gengar','150/103'),('h.pz-tagbolt','Pikachu & Zekrom GX','031/095')
) as v(id, q, num) where c.id = v.id;

-- Apply one fetched price. Refuses nonsense (none, zero, or a move of more than 60% in one step) and keeps the old price.
create or replace function public.price_set(p_card text, p_value numeric, p_source text) returns text
language plpgsql security definer set search_path = '' as $$
declare c public.cards; v numeric(10,2) := round(p_value, 2);
begin
  select * into c from public.cards where id = p_card for update;
  if not found then return 'unknown card'; end if;
  if c.price_locked then return 'locked'; end if;
  if v is null or v <= 0 then
    insert into public.price_log(card_id, old_value, new_value, applied, note) values (c.id, c.value, v, false, 'no usable price');
    return 'no usable price';
  end if;
  if c.price_checked_at is not null and (v > c.value * 1.6 or v < c.value * 0.4) then
    insert into public.price_log(card_id, old_value, new_value, applied, note) values (c.id, c.value, v, false, 'change over 60%, needs a look');
    return 'held: big change';
  end if;
  if v <> c.value then
    insert into public.price_log(card_id, old_value, new_value, applied, note) values (c.id, c.value, v, true, p_source);
  end if;
  update public.cards set value = v, market = v, price_source = p_source, price_checked_at = now() where id = c.id;
  return 'ok';
end $$;

create or replace function public.price_todo(p_mode text) returns jsonb language sql stable security definer set search_path = '' as $$
  select coalesce(jsonb_agg(jsonb_build_object('id', id, 'q', feed_query, 'num', feed_number, 'ref', price_ref) order by id), '[]'::jsonb)
  from public.cards
  where active and case when p_mode = 'match' then price_ref is null and feed_query is not null
                        else price_ref is not null and not price_locked end;
$$;
create or replace function public.price_match_save(p_card text, p_ref text, p_name text, p_price numeric) returns void language sql security definer set search_path = '' as $$
  update public.cards set price_ref = p_ref, feed_name = p_name, feed_price = round(p_price, 2), feed_checked_at = now() where id = p_card;
$$;
revoke execute on function public.job_key_ok(text), public.price_set(text, numeric, text), public.price_todo(text), public.price_match_save(text, text, text, numeric) from public, anon, authenticated;
grant execute on function public.job_key_ok(text), public.price_set(text, numeric, text), public.price_todo(text), public.price_match_save(text, text, text, numeric) to service_role;

-- Rayquaza V SR has no market price in the feed: priced by hand and locked.
update public.cards set price_locked = true, price_source = 'Set by PokeFL', price_checked_at = now() where id = 'g.rayquaza';

-- Once a day at 09:20 UTC (4:20am Eastern in winter).
select cron.schedule('rips-daily-prices', '20 9 * * *', $job$select net.http_post(url := 'https://bfnovfdtwpkaujryjhsr.supabase.co/functions/v1/price-job', headers := jsonb_build_object('Content-Type','application/json','x-job-key',(select k from private.job_secret)), body := jsonb_build_object('mode','refresh'), timeout_milliseconds := 140000)$job$);

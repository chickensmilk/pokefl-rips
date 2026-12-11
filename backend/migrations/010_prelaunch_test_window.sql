-- Pre-launch test window (owner's request, Dec 11 2026): while settings.prelaunch is true, every account's packs
-- draw Splash cards only, and the app only offers buying in browsers the shop owner has signed in on
-- (any browser the shop owner has signed in on; public.owner_tester_code() hands that browser the code), so nobody outside the test can pay while the published odds are not in force.
-- Turn the window on or off together with nothing else:  update public.settings set prelaunch = true|false where id = 1;
alter table public.settings add column prelaunch boolean not null default false;
create table private.tester_code(id int primary key default 1 check (id = 1), code text not null default encode(extensions.gen_random_bytes(8), 'hex'));
insert into private.tester_code default values;
revoke all on private.tester_code from public, anon, authenticated;
create or replace function public.tester_ok(code text) returns boolean language sql stable security definer set search_path = '' as $$
  select exists (select 1 from private.tester_code t where t.code = tester_ok.code);
$$;
revoke execute on function public.tester_ok(text) from public;
grant execute on function public.tester_ok(text) to anon, authenticated;
-- public.rip(n): after taking the packs,  tb := tb or (select prelaunch from public.settings where id = 1);  then draws with private.draw_pack(tb).

-- Testers named by the shop owner can buy from any device during the window (nothing to open or enter):
--   insert into private.testers(email) values ('tester@example.com');
create table private.testers(email text primary key, added_at timestamptz not null default now());
revoke all on private.testers from public, anon, authenticated;
create or replace function public.can_buy() returns boolean language sql stable security definer set search_path = '' as $$
  select not (select prelaunch from public.settings where id = 1)
      or exists (select 1 from public.profiles p where p.id = (select auth.uid())
                 and (p.is_admin or exists (select 1 from private.testers t where lower(t.email) = lower(p.email))));
$$;
revoke execute on function public.can_buy() from public, anon;
grant execute on function public.can_buy() to authenticated;

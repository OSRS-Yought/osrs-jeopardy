-- Patch 010: the store, owned items and kits, characters, the collection log.
--
-- store_items: every wearable item (one per wiki page), imported from store.json on the Admin page.
--   kind 'buy'     - sold for `price` bank GP, sold back for `sell` (60%)
--   kind 'earned'  - never sold; given by drops (patch 011) and seasonal events
--   kind 'variant' - a look-alike of `base` (Sanguine torva, Graceful (Arceuus)...), unlocked by owning a kit
-- store_kits: a kit unlocks the variant look for every base item it pairs with, for as long as you own it.
-- characters: what each player looks like and wears. Changing body or features costs 25k (the Makeover Mage);
--   changing gear is free. Everything is checked here: you can only wear what you own, in its own slot.
-- collection_log: earned items, readable by anyone.
-- Safe to run twice.

create table if not exists public.store_items (
  id        text primary key,
  name      text not null,
  slot      text,
  draw      integer not null,                 -- game item id whose models we draw
  wear      smallint not null,                -- equipment slot (0 head, 1 cape, 2 neck, 3 weapon, 4 body, 5 shield, 7 legs, 9 hands, 10 feet)
  hides     smallint[] not null default '{}', -- body parts it covers (8 hair, 11 jaw, 6 arms...)
  kind      text not null check (kind in ('buy', 'earned', 'variant')),
  price     bigint,
  sell      bigint,
  base      text,
  tradeable boolean,
  active    boolean not null default true,
  updated_at timestamptz not null default now()
);
create index if not exists store_items_kind_idx on public.store_items (kind, active);
create table if not exists public.store_kits (
  id     text primary key,
  name   text not null,
  price  bigint not null,
  sell   bigint not null,
  pairs  jsonb not null,                      -- [[base item id, variant item id], ...]
  active boolean not null default true,
  updated_at timestamptz not null default now()
);
create table if not exists public.owned_items (
  user_id    uuid not null references public.profiles(id) on delete cascade,
  item_id    text not null references public.store_items(id) on delete cascade,
  how        text not null check (how in ('bought', 'earned')),
  paid       bigint not null default 0,
  created_at timestamptz not null default now(),
  primary key (user_id, item_id)
);
create table if not exists public.owned_kits (
  user_id    uuid not null references public.profiles(id) on delete cascade,
  kit_id     text not null references public.store_kits(id) on delete cascade,
  paid       bigint not null default 0,
  created_at timestamptz not null default now(),
  primary key (user_id, kit_id)
);
create table if not exists public.collection_log (
  user_id    uuid not null references public.profiles(id) on delete cascade,
  item_id    text not null references public.store_items(id) on delete cascade,
  game_id    uuid references public.games(id) on delete set null,
  created_at timestamptz not null default now(),
  primary key (user_id, item_id)
);
create table if not exists public.characters (
  user_id    uuid primary key references public.profiles(id) on delete cascade,
  body       smallint not null default 0 check (body in (0, 1)),   -- 0 = body type A, 1 = body type B
  kits       jsonb not null default '{}',     -- body part -> identity kit id (hair, jaw, torso, arms, hands, legs, feet)
  colors     jsonb not null default '[]',     -- hair, torso, legs, feet, skin
  equipped   jsonb not null default '{}',     -- slot -> item id
  looks      jsonb not null default '{}',     -- base item id -> variant item id (needs the kit)
  updated_at timestamptz not null default now()
);
do $$ begin
  alter table public.store_items enable row level security; alter table public.store_kits enable row level security;
  alter table public.owned_items enable row level security; alter table public.owned_kits enable row level security;
  alter table public.collection_log enable row level security; alter table public.characters enable row level security;
end $$;
drop policy if exists "store readable" on public.store_items;   create policy "store readable" on public.store_items for select using (true);
drop policy if exists "admins edit store" on public.store_items; create policy "admins edit store" on public.store_items for all using (public.is_admin()) with check (public.is_admin());
drop policy if exists "kits readable" on public.store_kits;      create policy "kits readable" on public.store_kits for select using (true);
drop policy if exists "admins edit kits" on public.store_kits;   create policy "admins edit kits" on public.store_kits for all using (public.is_admin()) with check (public.is_admin());
drop policy if exists "owned readable" on public.owned_items;    create policy "owned readable" on public.owned_items for select using (true);
drop policy if exists "owned kits readable" on public.owned_kits; create policy "owned kits readable" on public.owned_kits for select using (true);
drop policy if exists "log readable" on public.collection_log;   create policy "log readable" on public.collection_log for select using (true);
drop policy if exists "characters readable" on public.characters; create policy "characters readable" on public.characters for select using (true);
grant select on public.store_items, public.store_kits, public.owned_items, public.owned_kits, public.collection_log, public.characters to anon, authenticated;
grant insert, update, delete on public.store_items, public.store_kits to authenticated;   -- RLS: admins only

-- ── buying and selling (all bank GP moves go through the ledger) ──
create or replace function public.buy_item(p_item text) returns void language plpgsql security definer set search_path = public as $$
declare it public.store_items;
begin
  if auth.uid() is null then raise exception 'Sign in first'; end if;
  select * into it from public.store_items where id = p_item and active;
  if it.id is null or it.kind <> 'buy' or it.price is null then raise exception 'That isn''t for sale'; end if;
  if exists (select 1 from public.owned_items where user_id = auth.uid() and item_id = p_item) then raise exception 'You already have that'; end if;
  perform pg_advisory_xact_lock(hashtext(auth.uid()::text));       -- one purchase at a time per player
  if public.bank_balance(auth.uid()) < it.price then raise exception 'Not enough in the bank for %', it.name; end if;
  insert into public.bank_ledger (user_id, amount, kind, note) values (auth.uid(), -it.price, 'purchase', it.name);
  insert into public.owned_items (user_id, item_id, how, paid) values (auth.uid(), p_item, 'bought', it.price);
end $$;

create or replace function public.sell_item(p_item text) returns void language plpgsql security definer set search_path = public as $$
declare it public.store_items; v_sell bigint;
begin
  select * into it from public.store_items where id = p_item;
  if not exists (select 1 from public.owned_items where user_id = auth.uid() and item_id = p_item and how = 'bought') then
    raise exception 'You can only sell things you bought';
  end if;
  v_sell := coalesce(it.sell, 0);
  delete from public.owned_items where user_id = auth.uid() and item_id = p_item;
  insert into public.bank_ledger (user_id, amount, kind, note) values (auth.uid(), v_sell, 'sale', it.name);
  -- take it (or any look of it) off
  update public.characters c set equipped = (select coalesce(jsonb_object_agg(k, v), '{}') from jsonb_each(c.equipped) e(k, v)
           where v #>> '{}' <> p_item and v #>> '{}' not in (select id from public.store_items where base = p_item)),
         looks = c.looks - p_item, updated_at = now()
   where c.user_id = auth.uid();
end $$;

create or replace function public.buy_kit(p_kit text) returns void language plpgsql security definer set search_path = public as $$
declare k public.store_kits;
begin
  if auth.uid() is null then raise exception 'Sign in first'; end if;
  select * into k from public.store_kits where id = p_kit and active;
  if k.id is null then raise exception 'That isn''t for sale'; end if;
  if exists (select 1 from public.owned_kits where user_id = auth.uid() and kit_id = p_kit) then raise exception 'You already have that'; end if;
  perform pg_advisory_xact_lock(hashtext(auth.uid()::text));
  if public.bank_balance(auth.uid()) < k.price then raise exception 'Not enough in the bank for %', k.name; end if;
  insert into public.bank_ledger (user_id, amount, kind, note) values (auth.uid(), -k.price, 'purchase', k.name);
  insert into public.owned_kits (user_id, kit_id, paid) values (auth.uid(), p_kit, k.price);
end $$;

create or replace function public.sell_kit(p_kit text) returns void language plpgsql security definer set search_path = public as $$
declare k public.store_kits; v_variants text[];
begin
  select * into k from public.store_kits where id = p_kit;
  if not exists (select 1 from public.owned_kits where user_id = auth.uid() and kit_id = p_kit) then raise exception 'You don''t have that kit'; end if;
  delete from public.owned_kits where user_id = auth.uid() and kit_id = p_kit;
  insert into public.bank_ledger (user_id, amount, kind, note) values (auth.uid(), k.sell, 'sale', k.name);
  -- drop the looks this kit gave, unless another kit you still own gives the same one
  select array_agg(p->>1) into v_variants from jsonb_array_elements(k.pairs) p;
  update public.characters c set
    looks = (select coalesce(jsonb_object_agg(b, v), '{}') from jsonb_each(c.looks) e(b, v)
              where not (v #>> '{}' = any (v_variants)) or public.has_look(auth.uid(), b, v #>> '{}')),
    updated_at = now()
   where c.user_id = auth.uid();
end $$;

-- Can this player show base item p_base as variant p_variant? (a kit they own pairs the two)
create or replace function public.has_look(p_user uuid, p_base text, p_variant text) returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.owned_kits o join public.store_kits k on k.id = o.kit_id
                  where o.user_id = p_user and k.pairs @> jsonb_build_array(jsonb_build_array(p_base, p_variant)))
$$;

-- ── saving a character ──
create or replace function public.save_character(p_body smallint, p_kits jsonb, p_colors jsonb, p_equipped jsonb, p_looks jsonb)
returns void language plpgsql security definer set search_path = public as $$
declare old public.characters; e record; it public.store_items; v_fee bigint := 25000;
begin
  if auth.uid() is null then raise exception 'Sign in first'; end if;
  -- gear: only what you own, each in its own slot; a look only with the kit for it
  for e in select key, value #>> '{}' as item from jsonb_each(coalesce(p_equipped, '{}')) loop
    select * into it from public.store_items where id = e.item;
    if it.id is null then raise exception 'Unknown item %', e.item; end if;
    if it.wear::text <> e.key then raise exception '% doesn''t go in that slot', it.name; end if;
    if not exists (select 1 from public.owned_items where user_id = auth.uid() and item_id = it.id) then raise exception 'You don''t own %', it.name; end if;
  end loop;
  if p_equipped ? '5' and exists (select 1 from public.store_items where id = p_equipped->>'3' and slot = '2h') then
    raise exception 'A two-handed weapon leaves no hand for a shield';
  end if;
  for e in select key, value #>> '{}' as item from jsonb_each(coalesce(p_looks, '{}')) loop
    if not public.has_look(auth.uid(), e.key, e.item) then raise exception 'That look needs its kit'; end if;
  end loop;
  select * into old from public.characters where user_id = auth.uid();
  -- the Makeover Mage charges for a new body or features (not for the first character, not for gear)
  if old.user_id is not null and (old.body, old.kits, old.colors) is distinct from (p_body, coalesce(p_kits, '{}'), coalesce(p_colors, '[]')) then
    perform pg_advisory_xact_lock(hashtext(auth.uid()::text));
    if public.bank_balance(auth.uid()) < v_fee then raise exception 'The Makeover Mage charges 25k, and your bank is short'; end if;
    insert into public.bank_ledger (user_id, amount, kind, note) values (auth.uid(), -v_fee, 'purchase', 'Makeover Mage');
  end if;
  insert into public.characters (user_id, body, kits, colors, equipped, looks, updated_at)
  values (auth.uid(), p_body, coalesce(p_kits, '{}'), coalesce(p_colors, '[]'), coalesce(p_equipped, '{}'), coalesce(p_looks, '{}'), now())
  on conflict (user_id) do update set body = excluded.body, kits = excluded.kits, colors = excluded.colors,
    equipped = excluded.equipped, looks = excluded.looks, updated_at = now();
end $$;

grant execute on function public.buy_item(text), public.sell_item(text), public.buy_kit(text), public.sell_kit(text),
  public.save_character(smallint, jsonb, jsonb, jsonb, jsonb) to authenticated;
revoke execute on function public.has_look(uuid, text, text) from anon;

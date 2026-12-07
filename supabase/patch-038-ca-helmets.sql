-- Patch 038: the Combat Achievement slayer helmets cost what they're worth (Dec 6 2026, Jeff: "wayyyy more expensive").
-- In the game they're tier rewards: Tztok (Jad) for Elite, Vampyric (Verzik) for Master, Tzkal (Zuk) for Grandmaster.
-- Jeff's prices: Jad 5M, Vampyric 10M, Zuk 30M.
-- Sell back at 60%, like everything else. Anyone who bought one at the old price keeps it; selling it back pays 60% of
-- what they paid, not of the new price (sell_item below).

update public.store_items s set price = v.p, sell = (v.p * 0.6)::bigint, updated_at = now()
  from (values ('tztok-slayer-helmet', 5000000::bigint), ('vampyric-slayer-helmet', 10000000), ('tzkal-slayer-helmet', 30000000)) v(id, p)
 where s.id = v.id;

-- Selling back pays 60% of the shelf price, but never more than 60% of what you paid: a price going up (like these
-- helmets) can't be turned into a profit by selling something bought cheap.
create or replace function public.sell_item(p_item text) returns void language plpgsql security definer set search_path = public as $$
declare it public.store_items; v_sell bigint; v_paid bigint;
begin
  select * into it from public.store_items where id = p_item;
  select paid into v_paid from public.owned_items where user_id = auth.uid() and item_id = p_item and how = 'bought';
  if not found then raise exception 'You can only sell things you bought'; end if;
  v_sell := coalesce(it.sell, 0);
  if v_paid > 0 then v_sell := least(v_sell, floor(v_paid * 0.6)::bigint); end if;
  delete from public.owned_items where user_id = auth.uid() and item_id = p_item;
  insert into public.bank_ledger (user_id, amount, kind, note) values (auth.uid(), v_sell, 'sale', it.name);
  -- take it (or any look of it) off
  update public.characters c set equipped = (select coalesce(jsonb_object_agg(k, v), '{}') from jsonb_each(c.equipped) e(k, v)
           where v #>> '{}' <> p_item and v #>> '{}' not in (select id from public.store_items where base = p_item)),
         looks = c.looks - p_item, updated_at = now()
   where c.user_id = auth.uid();
end $$;

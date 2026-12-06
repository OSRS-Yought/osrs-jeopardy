-- Patch 017: in a 2-player ranked game, 2nd gets back a quarter of the buy-in (Jeff, Dec 5 2026).
-- 3+ players: 2nd half, 3rd a quarter, 4th and below nothing. 1st takes the rest of the pot
-- (all buy-ins plus the house's 10% per player, at most 25k each). Safe to run twice.
create or replace function public.ranked_payouts(p_buy bigint, p_n int) returns bigint[] language plpgsql immutable as $$
declare back numeric[] := array[0.5, 0.25, 0, 0, 0]; pot bigint; rest bigint := 0; out bigint[] := array[0::bigint]; i int;
begin
  if p_n < 1 then return '{}'; end if;
  if p_n = 2 then back[1] := 0.25; end if;
  pot := p_n * (p_buy + least(p_buy / 10, 25000));
  for i in 1 .. p_n - 1 loop out := out || round(back[least(i, 5)] * p_buy)::bigint; rest := rest + round(back[least(i, 5)] * p_buy)::bigint; end loop;
  out[1] := pot - rest;
  return out;
end $$;

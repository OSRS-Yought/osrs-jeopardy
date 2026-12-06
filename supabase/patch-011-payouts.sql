-- Patch 011: ranked payouts lean on the winner (Jeff, Dec 5 2026).
-- 2nd gets back half their buy-in, 3rd 5%, 4th and below nothing; 1st takes the rest of the pot
-- (all buy-ins plus the house's 10% per player, at most 25k each). Ties below 1st still split their places.
-- Only changes the rule for games that finish from now on. Safe to run twice.
create or replace function public.ranked_payouts(p_buy bigint, p_n int) returns bigint[] language plpgsql immutable as $$
declare back numeric[] := array[0.5, 0.05, 0, 0, 0]; pot bigint; rest bigint := 0; out bigint[] := array[0::bigint]; i int;
begin
  if p_n < 1 then return '{}'; end if;
  pot := p_n * (p_buy + least(p_buy / 10, 25000));
  for i in 1 .. p_n - 1 loop out := out || round(back[least(i, 5)] * p_buy)::bigint; rest := rest + round(back[least(i, 5)] * p_buy)::bigint; end loop;
  out[1] := pot - rest;
  return out;
end $$;

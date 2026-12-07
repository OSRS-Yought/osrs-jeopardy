-- Patch 033: two judge fixes (Jeff, Dec 6).
-- Possessives: an answer typed with a trailing 's ("Lowe's" for Lowe, the Varrock archery shop owner) that isn't right
--   as typed is tried again without it.
-- Ordinals: "1st Age" = "First Age" (1st..20th read as first..twentieth, on both sides, so typos in the word still count).
-- Needs patch 026. Safe to run more than once.
create or replace function public.judge_norm(p text, keep_article boolean default false) returns text
language plpgsql immutable as $$
declare s text := lower(coalesce(p, '')); m text[]; toks text[]; i int;
  numw text[] := array['zero','one','two','three','four','five','six','seven','eight','nine','ten','eleven','twelve','thirteen',
                       'fourteen','fifteen','sixteen','seventeen','eighteen','nineteen','twenty'];
begin
  s := replace(replace(s, 'æ', 'ae'), 'œ', 'oe');
  s := translate(s, 'áàâäãåāéèêëēíìîïīóòôöõøōúùûüūýÿñç', 'aaaaaaaeeeeeiiiiioooooooouuuuuyync');
  s := regexp_replace(s, '[’''`´]', '', 'g');
  s := regexp_replace(s, '^\s*(what|who|where|which)\s*(is|are|was|were|s)\y\s*', '');
  s := replace(replace(s, '&', ' and '), '+', ' and ');
  for i in 1..3 loop s := regexp_replace(s, '(\d),(\d{3})', '\1\2', 'g'); end loop;
  loop
    m := regexp_match(s, '(\d+(?:\.\d+)?)\s*([km])\y');
    exit when m is null;
    s := regexp_replace(s, '(\d+(?:\.\d+)?)\s*([km])\y', round(m[1]::numeric * case when m[2] = 'k' then 1000 else 1000000 end)::text);
  end loop;
  s := regexp_replace(s, '\y(\d+)\s+(?:in|out of)\s+(\d+)\y', '\1/\2', 'g');
  s := regexp_replace(s, '\y(about|around|approximately|approx|roughly|circa)\y|~', ' ', 'g');
  s := regexp_replace(s, '(?<=\d)\s*/\s*(?=\d)', '/', 'g');
  s := regexp_replace(s, '[^a-z0-9/ ]+', ' ', 'g');
  s := regexp_replace(s, '(?<!\d)/|/(?!\d)', ' ', 'g');
  s := btrim(regexp_replace(s, '\s+', ' ', 'g'));
  if s = '' then return ''; end if;
  toks := string_to_array(s, ' ');
  if not keep_article then
    while array_length(toks, 1) > 0 and toks[1] in ('the', 'a', 'an') loop toks := toks[2:]; end loop;
    if coalesce(array_length(toks, 1), 0) > 1 and exists (select 1 from unnest(toks) t where t <> 'and') then
      toks := array(select t from unnest(toks) with ordinality u(t, o) where t <> 'and' order by o);
    end if;
  end if;
  if coalesce(array_length(toks, 1), 0) = 0 then return ''; end if;
  if not exists (select 1 from unnest(toks) t where t <> all(numw)) then
    toks := array(select (array_position(numw, t) - 1)::text from unnest(toks) with ordinality u(t, o) order by o);
  end if;
  toks := array(select case t when 'ii' then '2' when 'iii' then '3' when 'iv' then '4' when 'v' then '5' when 'vi' then '6'
                 when 'vii' then '7' when 'viii' then '8' when 'ix' then '9' when 'x' then '10' else t end
                from unnest(toks) with ordinality u(t, o) order by o);
  -- ordinals: "First Age" = "1st Age"
  toks := array(select coalesce((array['first','second','third','fourth','fifth','sixth','seventh','eighth','ninth','tenth','eleventh','twelfth','thirteenth',
                                       'fourteenth','fifteenth','sixteenth','seventeenth','eighteenth','nineteenth','twentieth'])[
                  array_position(array['1st','2nd','3rd','4th','5th','6th','7th','8th','9th','10th','11th','12th','13th','14th','15th','16th','17th','18th','19th','20th'], t)], t)
                from unnest(toks) with ordinality u(t, o) order by o);
  if array_length(toks, 1) > 1 and toks[array_length(toks, 1)] = 'i' then toks[array_length(toks, 1)] := '1'; end if;
  return array_to_string(toks, ' ');
end $$;

create or replace function public.judge_answer(given text, answer text, accept text[] default '{}', others text[] default '{}')
returns boolean language plpgsql immutable as $$
declare g text := public.judge_norm(given); g_art text := public.judge_norm(given, true); ts text[] := public.judge_targets(answer, accept);
begin
  if length(replace(g, ' ', '')) < 1 then return false; end if;
  if g = any(coalesce(others, '{}')) and not exists (select 1 from unnest(ts) t where public.judge_norm(t) = g) then return false; end if;
  if exists (select 1 from unnest(ts) t where public.judge_match_one(g, g_art, t)) then return true; end if;
  if btrim(given) ~* '[''’]s$' then
    return public.judge_answer(regexp_replace(btrim(given), '[''’]s$', '', 'i'), answer, accept, others);
  end if;
  return false;
end $$;
revoke execute on function public.judge_norm(text, boolean), public.judge_answer(text, text, text[], text[]) from public, anon, authenticated;

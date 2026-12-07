-- Patch 026: automatic answer judging (Jeff, Dec 6), for the daily board and House games later.
-- judge_answer(given, answer, accept[], others[]) decides if a typed answer is right. It runs here, never in the
-- browser, so answers never reach players. The same rules as pipeline/judge.py (tools/judge_test.py checks they agree):
--   case, accents, punctuation, "What is ...", a leading "the/a/an" and "&"/"and" don't matter;
--   "1,200" = "1200" = "1.2k"; "1 in 384" = "1/384" = "384"; "Eight" = "8"; roman II-X = 2-10; a last "I" is optional;
--   numbers must be typed exactly (an "about" answer: within 10%); otherwise small typos pass, per word, scaled to
--   length (a swapped pair counts as one; words of four letters or fewer must be exact); typing another answer
--   from the same category exactly is wrong.
-- clues.accept holds each clue's extra accepted answers (filled by the clue bank import). Safe to run more than once.

alter table public.clues add column if not exists accept text[] not null default '{}';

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
  if array_length(toks, 1) > 1 and toks[array_length(toks, 1)] = 'i' then toks[array_length(toks, 1)] := '1'; end if;
  return array_to_string(toks, ' ');
end $$;

-- Damerau distance (optimal string alignment): insert, delete, substitute, or swap neighbouring letters
create or replace function public.judge_osa(a text, b text) returns int language plpgsql immutable as $$
declare la int := length(a); lb int := length(b); d int[]; i int; j int; c int; w int := lb + 1; v int;
begin
  if la = 0 then return lb; end if;
  if lb = 0 then return la; end if;
  d := array_fill(0, array[(la + 1) * (lb + 1)]);
  for i in 0..la loop d[i * w + 1] := i; end loop;
  for j in 0..lb loop d[j + 1] := j; end loop;
  for i in 1..la loop
    for j in 1..lb loop
      c := case when substr(a, i, 1) = substr(b, j, 1) then 0 else 1 end;
      v := least(d[(i - 1) * w + j + 1] + 1, d[i * w + j] + 1, d[(i - 1) * w + j] + c);
      if i > 1 and j > 1 and substr(a, i, 1) = substr(b, j - 1, 1) and substr(a, i - 1, 1) = substr(b, j, 1) then
        v := least(v, d[(i - 2) * w + j - 1] + 1);
      end if;
      d[i * w + j + 1] := v;
    end loop;
  end loop;
  return d[la * w + lb + 1];
end $$;

create or replace function public.judge_allowed(n int) returns int language sql immutable as $$
  select case when n <= 4 then 0 when n <= 6 then 1 when n <= 12 then 2 else 3 end $$;
create or replace function public.judge_allowed_whole(n int) returns int language sql immutable as $$
  select case when n <= 4 then 0 when n <= 8 then 1 when n <= 16 then 2 else 3 end $$;
create or replace function public.judge_nums(s text) returns text[] language sql immutable as $$
  select coalesce(array(select (regexp_matches(s, '\d+', 'g'))[1]), '{}') $$;

-- same number of words, each within its own allowance (in a longer answer any word may have 1)
create or replace function public.judge_words_close(g text, t text) returns boolean language plpgsql immutable as $$
declare gt text[] := string_to_array(g, ' '); tt text[] := string_to_array(t, ' '); n int; i int; d int; cap int; total int := 0;
begin
  n := coalesce(array_length(tt, 1), 0);
  if coalesce(array_length(gt, 1), 0) <> n or n = 0 then return false; end if;
  for i in 1..n loop
    continue when gt[i] = tt[i];
    if gt[i] ~ '^\d+$' or tt[i] ~ '^\d+$' then return false; end if;
    d := public.judge_osa(gt[i], tt[i]);
    cap := case when n = 1 then public.judge_allowed(length(tt[i])) else greatest(1, public.judge_allowed(length(tt[i]))) end;
    if d > cap then return false; end if;
    total := total + d;
  end loop;
  return total <= greatest(1, public.judge_allowed_whole(length(replace(t, ' ', ''))));
end $$;

create or replace function public.judge_match_one(g text, g_art text, raw text) returns boolean language plpgsql immutable as $$
declare t text := public.judge_norm(raw); ta text; gc text; tc text; tn text[]; gn text[]; m text[]; k int; gw text[];
begin
  if g = '' or t = '' then return false; end if;
  if g = t then return true; end if;
  gc := replace(g, ' ', ''); tc := replace(t, ' ', '');
  if gc = tc then return true; end if;
  tn := public.judge_nums(t); gn := public.judge_nums(g);
  m := regexp_match(t, '^1/(\d+)$');
  if m is not null and g = m[1] then return true; end if;               -- "512" for "1/512"
  if tn is distinct from gn then
    k := coalesce(array_length(tn, 1), 0);
    if not (lower(raw) ~ '\y(about|around|approximately|roughly)\y|~' and coalesce(array_length(gn, 1), 0) > 0
            and coalesce(array_length(gn, 1), 0) = k and tn[1:k - 1] is not distinct from gn[1:k - 1]
            and abs(gn[k]::numeric - tn[k]::numeric) <= 0.1 * tn[k]::numeric) then return false; end if;
    if regexp_replace(g, '[\d/ ]', '', 'g') = regexp_replace(t, '[\d/ ]', '', 'g') then return true; end if;
  end if;
  if public.judge_words_close(g, t) then return true; end if;
  ta := public.judge_norm(raw, true);                                    -- a mistyped "the" in front of "The ..."
  if ta <> t and public.judge_words_close(g_art, ta) then return true; end if;
  gw := string_to_array(g, ' ');
  if ta <> t and array_length(gw, 1) > 1 and public.judge_osa(gw[1], 'the') <= 1
     and public.judge_words_close(array_to_string(gw[2:], ' '), t) then return true; end if;
  if array_length(tn, 1) > 0 or array_length(gw, 1) = array_length(string_to_array(t, ' '), 1) then return false; end if;
  -- words split or joined differently ("Rock golm" / "Rockgolem"): at most one typo, similar length, no one-letter words
  return public.judge_osa(gc, tc) <= 1
     and abs(array_length(gw, 1) - array_length(string_to_array(t, ' '), 1)) <= 1 and length(tc) >= 6
     and abs(length(gc) - length(tc)) <= 1 and not exists (select 1 from unnest(string_to_array(t, ' ')) w where length(w) <= 1);
end $$;

create or replace function public.judge_targets(answer text, accept text[]) returns text[] language sql immutable as $$
  select coalesce(array_agg(x order by o), '{}') from (
    select btrim(x) as x, min(o) as o from unnest(
      array[answer] || coalesce(accept, '{}')
      || case when btrim(answer) ~* '\yi$' and array_length(regexp_split_to_array(btrim(answer), '\s+'), 1) > 1
              then array[regexp_replace(btrim(answer), '\s+i$', '', 'i')] else '{}'::text[] end
      || array[regexp_replace(answer, '\s*\([^)]*\)', '', 'g')]) with ordinality u(x, o)
    where btrim(x) <> '' group by btrim(x)) q
$$;

-- given: what they typed; answer and accept: the clue's; others: the category's answers, normalised (judge_norm)
create or replace function public.judge_answer(given text, answer text, accept text[] default '{}', others text[] default '{}')
returns boolean language plpgsql immutable as $$
declare g text := public.judge_norm(given); g_art text := public.judge_norm(given, true); ts text[] := public.judge_targets(answer, accept);
begin
  if length(replace(g, ' ', '')) < 1 then return false; end if;
  if g = any(coalesce(others, '{}')) and not exists (select 1 from unnest(ts) t where public.judge_norm(t) = g) then return false; end if;
  return exists (select 1 from unnest(ts) t where public.judge_match_one(g, g_art, t));
end $$;

-- the helpers stay internal; the daily board's own functions call judge_answer (it never returns an answer)
revoke execute on function public.judge_norm(text, boolean), public.judge_osa(text, text), public.judge_allowed(int),
  public.judge_allowed_whole(int), public.judge_nums(text), public.judge_words_close(text, text), public.judge_match_one(text, text, text),
  public.judge_targets(text, text[]), public.judge_answer(text, text, text[], text[]) from public, anon, authenticated;

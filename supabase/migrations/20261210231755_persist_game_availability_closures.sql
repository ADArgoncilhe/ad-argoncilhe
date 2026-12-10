create table if not exists public.team_availability_closures (
  week_start date not null references public.team_availability_weeks(week_start) on delete cascade,
  event_key text not null check (length(event_key) between 1 and 350),
  closed_at timestamptz not null default now(),
  match_key text,
  reason text not null default 'convocation_published',
  primary key (week_start, event_key)
);
alter table public.team_availability_closures enable row level security;
grant select, insert on public.team_availability_closures to authenticated;
drop policy if exists availability_closure_read on public.team_availability_closures;
create policy availability_closure_read on public.team_availability_closures
for select to authenticated using (true);
drop policy if exists availability_closure_coach_insert on public.team_availability_closures;
create policy availability_closure_coach_insert on public.team_availability_closures
for insert to authenticated
with check ((select auth.jwt() -> 'app_metadata' ->> 'role') = 'coach');

drop policy if exists availability_response_insert on public.team_availability_responses;
create policy availability_response_insert
on public.team_availability_responses
for insert to authenticated
with check (
  user_id = (select auth.uid())
  and (week_start + 6) >= ((now() at time zone 'Europe/Lisbon')::date)
  and not exists (select 1 from public.team_availability_closures c
    where c.week_start = team_availability_responses.week_start
      and c.event_key = team_availability_responses.event_key)
  and exists (select 1 from public.team_availability_weeks w
    where w.week_start = team_availability_responses.week_start
      and not (coalesce(w.closed_events, '{}'::jsonb) ? team_availability_responses.event_key))
);
drop policy if exists availability_response_update on public.team_availability_responses;
create policy availability_response_update
on public.team_availability_responses
for update to authenticated
using (user_id = (select auth.uid()))
with check (
  user_id = (select auth.uid())
  and (week_start + 6) >= ((now() at time zone 'Europe/Lisbon')::date)
  and not exists (select 1 from public.team_availability_closures c
    where c.week_start = team_availability_responses.week_start
      and c.event_key = team_availability_responses.event_key)
  and exists (select 1 from public.team_availability_weeks w
    where w.week_start = team_availability_responses.week_start
      and not (coalesce(w.closed_events, '{}'::jsonb) ? team_availability_responses.event_key))
);

create or replace function public.close_availability_for_published_convocation()
returns trigger language plpgsql
set search_path = public, pg_temp
as $$
declare
  match_key text;
  game_row jsonb;
  game_date date;
  game_date_text text;
  week_date date;
  event_key text;
begin
  if coalesce(trim(new.content ->> 'convocation'), '') = '' then return new; end if;
  match_key := nullif(trim(new.content ->> 'convocationMatchKey'), '');
  if match_key is null then return new; end if;

  for game_row in
    select value from jsonb_array_elements(coalesce(new.content -> 'games', '[]'::jsonb))
    where value ->> 'adaMatchKey' = match_key
  loop
    game_date_text := coalesce(game_row ->> 'date', game_row ->> 'data', '');
    if game_date_text ~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$' then
      game_date := game_date_text::date;
    elsif game_date_text ~ '^[0-9]{2}/[0-9]{2}/[0-9]{4}$' then
      game_date := to_date(game_date_text, 'DD/MM/YYYY');
    else
      continue;
    end if;
    week_date := game_date - (extract(isodow from game_date)::integer - 1);
    event_key := 'game:' || match_key;
    insert into public.team_availability_closures(week_start,event_key,match_key,reason)
    values (week_date,event_key,match_key,'convocation_published')
    on conflict (week_start,event_key) do nothing;
    update public.team_availability_weeks
    set closed_events = jsonb_set(coalesce(closed_events,'{}'::jsonb),array[event_key],
      coalesce(closed_events->event_key,jsonb_build_object('closed_at',now(),'closed_by',auth.uid(),'match_key',match_key,'reason','convocation_published')),true)
    where week_start=week_date;
  end loop;
  return new;
end;
$$;

with current_game as (
 select tc.content->>'convocationMatchKey' as match_key, g.value as game,
  case
   when coalesce(g.value->>'date',g.value->>'data','') ~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$'
    then coalesce(g.value->>'date',g.value->>'data')::date
   when coalesce(g.value->>'date',g.value->>'data','') ~ '^[0-9]{2}/[0-9]{2}/[0-9]{4}$'
    then to_date(coalesce(g.value->>'date',g.value->>'data'),'DD/MM/YYYY')
  end as game_date
 from public.team_content tc
 cross join lateral jsonb_array_elements(coalesce(tc.content->'games','[]'::jsonb)) g(value)
 where tc.id='main' and coalesce(trim(tc.content->>'convocation'),'')<>''
  and nullif(tc.content->>'convocationMatchKey','') is not null
  and g.value->>'adaMatchKey'=tc.content->>'convocationMatchKey'
)
insert into public.team_availability_closures(week_start,event_key,match_key,reason)
select game_date-(extract(isodow from game_date)::integer-1),
 'game:' || match_key,match_key,'convocation_published'
from current_game where game_date is not null
on conflict (week_start,event_key) do nothing;

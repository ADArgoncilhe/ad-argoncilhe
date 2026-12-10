alter table public.team_availability_weeks
  add column if not exists closed_events jsonb not null default '{}'::jsonb;

grant select, insert, update on public.team_availability_weeks to authenticated;
grant select, insert, update on public.team_availability_responses to authenticated;

drop policy if exists availability_week_coach_update on public.team_availability_weeks;
create policy availability_week_coach_update
on public.team_availability_weeks
for update to authenticated
using ((select auth.jwt() -> 'app_metadata' ->> 'role') = 'coach')
with check ((select auth.jwt() -> 'app_metadata' ->> 'role') = 'coach');

drop policy if exists availability_response_insert on public.team_availability_responses;
create policy availability_response_insert
on public.team_availability_responses
for insert to authenticated
with check (
  user_id = (select auth.uid())
  and (week_start + 6) >= ((now() at time zone 'Europe/Lisbon')::date)
  and exists (
    select 1 from public.team_availability_weeks w
    where w.week_start = team_availability_responses.week_start
      and not (coalesce(w.closed_events, '{}'::jsonb) ? team_availability_responses.event_key)
  )
);

drop policy if exists availability_response_update on public.team_availability_responses;
create policy availability_response_update
on public.team_availability_responses
for update to authenticated
using (user_id = (select auth.uid()))
with check (
  user_id = (select auth.uid())
  and (week_start + 6) >= ((now() at time zone 'Europe/Lisbon')::date)
  and exists (
    select 1 from public.team_availability_weeks w
    where w.week_start = team_availability_responses.week_start
      and not (coalesce(w.closed_events, '{}'::jsonb) ? team_availability_responses.event_key)
  )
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
    update public.team_availability_weeks
    set closed_events = jsonb_set(coalesce(closed_events,'{}'::jsonb),array[event_key],
      coalesce(closed_events->event_key,jsonb_build_object('closed_at',now(),'closed_by',auth.uid(),'match_key',match_key,'reason','convocation_published')),true)
    where week_start=week_date;
  end loop;
  return new;
end;
$$;

drop trigger if exists team_content_close_availability on public.team_content;
create trigger team_content_close_availability
after insert or update of content on public.team_content
for each row when (new.id = 'main')
execute function public.close_availability_for_published_convocation();

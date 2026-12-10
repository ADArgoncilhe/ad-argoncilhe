create or replace function public.close_availability_for_published_convocation()
returns trigger language plpgsql
set search_path = public, pg_temp
as $$
declare
  v_match_key text;
  v_game_row jsonb;
  v_game_date date;
  v_game_date_text text;
  v_week_date date;
  v_event_key text;
begin
  if coalesce(trim(new.content ->> 'convocation'), '') = '' then return new; end if;
  v_match_key := nullif(trim(new.content ->> 'convocationMatchKey'), '');
  if v_match_key is null then return new; end if;

  for v_game_row in
    select value from jsonb_array_elements(coalesce(new.content -> 'games', '[]'::jsonb))
    where value ->> 'adaMatchKey' = v_match_key
  loop
    v_game_date_text := coalesce(v_game_row ->> 'date', v_game_row ->> 'data', '');
    if v_game_date_text ~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$' then
      v_game_date := v_game_date_text::date;
    elsif v_game_date_text ~ '^[0-9]{2}/[0-9]{2}/[0-9]{4}$' then
      v_game_date := to_date(v_game_date_text, 'DD/MM/YYYY');
    else
      continue;
    end if;
    v_week_date := v_game_date - (extract(isodow from v_game_date)::integer - 1);
    v_event_key := 'game:' || v_match_key;

    insert into public.team_availability_closures(week_start,event_key,match_key,reason)
    values (v_week_date,v_event_key,v_match_key,'convocation_published')
    on conflict (week_start,event_key) do nothing;

    update public.team_availability_weeks
    set closed_events = jsonb_set(
      coalesce(closed_events,'{}'::jsonb),
      array[v_event_key],
      coalesce(closed_events->v_event_key,jsonb_build_object(
        'closed_at',now(),'closed_by',auth.uid(),'match_key',v_match_key,
        'reason','convocation_published'
      )),
      true
    )
    where week_start=v_week_date;
  end loop;
  return new;
end;
$$;

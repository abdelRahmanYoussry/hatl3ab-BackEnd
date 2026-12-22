-- «قسّملي» splits the players evenly (second device test, 22 Dec).
--
-- 0025 drew the random order inside the UPDATE's own subquery. Postgres may run
-- that subquery again for every row it updates, so each player was placed by a
-- different draw and everyone could land in one team. The order is now drawn
-- once, into an array, before the update.

create or replace function public.shuffle_teams(p_room_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_uid    uuid := private.require_user();
  v_before jsonb;
  v_after  jsonb;
  v_order  uuid[];
  v_first  integer;
  v_try    integer := 0;
begin
  perform private.lock_owner_lobby(p_room_id, v_uid);
  select jsonb_object_agg(m.user_id, m.team) into v_before
  from public.room_members m where m.room_id = p_room_id;

  -- Draw again while it gives the teams there already are.
  loop
    select array_agg(m.user_id order by random()) into v_order
    from public.room_members m where m.room_id = p_room_id;
    v_first := floor(random() * 2)::integer; -- who gets the extra player

    select jsonb_object_agg(o.user_id, case when (o.n + v_first) % 2 = 0 then 'team1' else 'team2' end)
    into v_after
    from unnest(v_order) with ordinality as o(user_id, n);
    v_try := v_try + 1;
    exit when cardinality(v_order) < 2 or v_after is distinct from v_before or v_try >= 20;
  end loop;

  update public.room_members m
  set team      = (v_after ->> m.user_id::text)::public.team_side,
      seated_at = clock_timestamp()
  where m.room_id = p_room_id;

  perform private.room_notify(p_room_id, 'members');
  return private.room_state(p_room_id, v_uid);
end;
$$;

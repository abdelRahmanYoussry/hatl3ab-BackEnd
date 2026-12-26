-- «اقعد على جنب» against a team of one is refused at the start (26 Dec).
--
-- 0025 refuses benching a team's only player when the helper is used; by then
-- the pick is wasted. Now start_room refuses it too (bench_one_player), after
-- whoever picked no team has a seat. The owner changes the helper or waits for
-- another player. The check of 0025 stays, for a player leaving mid-game.

create or replace function public.start_room(p_room_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_uid     uuid := private.require_user();
  v_room    public.rooms%rowtype := private.lock_owner_lobby(p_room_id, v_uid);
  v_payload jsonb;
  v_member  uuid;
begin
  if private.room_team_count(p_room_id, 'team1') = 0 or private.room_team_count(p_room_id, 'team2') = 0 then
    perform private.fail('room_teams_incomplete');
  end if;
  perform private.check_room_categories(v_room.category_ids);

  for v_member in
    select m.user_id from public.room_members m
    where m.room_id = p_room_id and m.team is null order by m.joined_at
  loop
    update public.room_members m
    set team = (case when private.room_team_count(p_room_id, 'team2') < private.room_team_count(p_room_id, 'team1')
                     then 'team2' else 'team1' end)::public.team_side,
        seated_at = clock_timestamp()
    where m.room_id = p_room_id and m.user_id = v_member;
  end loop;

  if ('benchPlayer' = any (v_room.team1_helpers) and private.room_team_count(p_room_id, 'team2') < 2)
     or ('benchPlayer' = any (v_room.team2_helpers) and private.room_team_count(p_room_id, 'team1') < 2) then
    perform private.fail('bench_one_player');
  end if;

  v_payload := public.start_game(
    p_category_ids  => v_room.category_ids,
    p_name          => v_room.name,
    p_team1_name    => v_room.team1_name,
    p_team2_name    => v_room.team2_name,
    p_team1_helpers => v_room.team1_helpers,
    p_team2_helpers => v_room.team2_helpers,
    p_replay_of     => v_room.replay_of);

  -- Starting is being here.
  update public.room_members m set last_seen_at = now() where m.room_id = p_room_id and m.user_id = v_uid;
  update public.rooms r
  set status = 'playing', started_at = now(), game_id = (v_payload #>> '{game,id}')::uuid, replay_of = null,
      paused_at = null
  where r.id = p_room_id;

  perform private.room_notify(p_room_id, 'started');
  return private.room_state(p_room_id, v_uid);
end;
$$;

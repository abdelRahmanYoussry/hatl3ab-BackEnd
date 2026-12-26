-- «اقعد على جنب» goes on the other team's question (the owner's decision, 26 Dec).
--
-- While team 1's question is open, team 2 sits one of team 1's players out:
-- the helper is team 2's and is charged to it. use_room_helper tells whose it
-- is from the player's team, so the build 0.1.0+3 keeps working as before (it
-- benches a player of the other team on the team's own question). Everything
-- else is as in 0023.

create or replace function public.use_room_helper(p_room_id uuid, p_helper text, p_target_user uuid default null)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_uid    uuid := private.require_user();
  v_room   public.rooms%rowtype := private.lock_owner_room(p_room_id, v_uid);
  v_game   public.games%rowtype;
  v_q      public.room_questions%rowtype;
  v_open   boolean;
  v_side   public.team_side; -- whose helper it is
  v_picked text[];
  v_used   text[];
begin
  select * into v_game from public.games g where g.id = v_room.game_id for update;

  v_side := v_game.turn;
  if p_helper = 'benchPlayer' and exists (
       select 1 from public.room_members m
       where m.room_id = p_room_id and m.user_id = p_target_user and m.team = v_game.turn) then
    v_side := (case when v_game.turn = 'team1' then 'team2' else 'team1' end)::public.team_side;
  end if;

  if v_side = 'team1' then
    v_picked := v_game.team1_helpers; v_used := v_game.team1_used_helpers;
  else
    v_picked := v_game.team2_helpers; v_used := v_game.team2_used_helpers;
  end if;
  if p_helper is null or not (p_helper = any (v_picked)) or p_helper = any (v_used) then
    perform private.fail('invalid_helper_usage');
  end if;

  select * into v_q from public.room_questions q
  where q.room_id = p_room_id and q.judged_at is null
  for update;
  v_open := found;

  if p_helper = 'ambush' then
    -- On the board, before a cell is picked.
    if v_open then
      perform private.fail('question_open');
    end if;
  else
    if not v_open then
      perform private.fail('no_open_question');
    end if;
    if v_q.revealed_at is not null then
      perform private.fail('answers_closed');
    end if;

    case p_helper
      when 'callFriend' then
        update public.room_questions q
        set call_friend_from  = now(),
            call_friend_until = now() + private.seconds_setting('call_friend_seconds')
        where q.room_id = p_room_id and q.slot = v_q.slot;

      when 'twoAnswers' then
        update public.room_questions q set two_answers_team = v_game.turn
        where q.room_id = p_room_id and q.slot = v_q.slot;

      when 'benchPlayer' then
        if p_target_user is null or not exists (
             select 1 from public.room_members m
             where m.room_id = p_room_id and m.user_id = p_target_user and m.team <> v_side) then
          perform private.fail('invalid_argument', 'p_target_user must be a player of the other team');
        end if;
        -- The question is the benching team's own once it bounced.
        if v_side <> v_game.turn and v_q.bounced_back then
          perform private.fail('invalid_helper_usage');
        end if;
        update public.room_questions q set benched_user_id = p_target_user
        where q.room_id = p_room_id and q.slot = v_q.slot;

      when 'bounceBack' then
        update public.room_questions q
        set answering_team = (case when v_q.asking_team = 'team1' then 'team2' else 'team1' end)::public.team_side,
            bounced_back   = true
        where q.room_id = p_room_id and q.slot = v_q.slot;

      else
        perform private.fail('invalid_helper_usage');
    end case;
  end if;

  update public.games g
  set team1_used_helpers = case when v_side = 'team1' then v_used || p_helper else g.team1_used_helpers end,
      team2_used_helpers = case when v_side = 'team2' then v_used || p_helper else g.team2_used_helpers end,
      pending_ambush     = case when p_helper = 'ambush' then v_game.turn else g.pending_ambush end
  where g.id = v_game.id;

  perform private.room_notify(p_room_id, 'helper');
  return private.room_game_state(p_room_id, v_uid);
end;
$$;

-- =============================================================================
-- 0025 Online fixes from the first device test (2026-12-21). Adds only: no
-- function, column or setting the closed-test build uses changes.
--
--   * Why the game is paused: `paused_reason` in the room state, 'left' (the
--     owner pressed leave) or 'away' (no heartbeat for
--     `online_presence_seconds`), so the players' message can tell them apart.
--   * The friend call card: open_call_friend tells the other phones that the
--     owner opened it, before they press "Start"; the open question shows
--     `call_friend_waiting` until the call starts (use_room_helper) or the
--     card is closed.
--   * «قسّملي» (shuffle_teams) always gives a split other than the one shown,
--     when there are two players or more.
--   * benchPlayer cannot sit out the only player of a team (bench_one_player).
--   * `online_heartbeat_seconds`: how often the phones send "I'm here", in the
--     room state as `heartbeat_seconds`.
-- =============================================================================

insert into public.app_settings (key, value, description) values
  ('online_heartbeat_seconds', '10',
   'Online: how often each phone tells the server it is in the room.')
on conflict (key) do nothing;

-- -----------------------------------------------------------------------------
-- Why the game is paused
-- -----------------------------------------------------------------------------
alter table public.rooms
  add column paused_reason text check (paused_reason in ('left', 'away'));
comment on column public.rooms.paused_reason is
  'Why the game waits for the owner: left (pressed leave) or away (no heartbeat). Null = away.';

-- The reason goes with the pause, whatever clears it (resume, finish, replay).
create function private.rooms_clear_paused_reason()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if new.paused_at is null then
    new.paused_reason := null;
  end if;
  return new;
end;
$$;

create trigger rooms_clear_paused_reason
before update of paused_at on public.rooms
for each row execute function private.rooms_clear_paused_reason();

-- leave_room as in 0024, and the owner leaving a running game says so.
create or replace function public.leave_room(p_room_id uuid)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_uid  uuid := private.require_user();
  v_room public.rooms%rowtype := private.lock_member_room(p_room_id, v_uid);
begin
  if v_uid <> v_room.owner_id then
    delete from public.room_members m where m.room_id = p_room_id and m.user_id = v_uid;
    perform private.room_notify(p_room_id, 'members');
  elsif v_room.status = 'lobby' then
    perform private.room_notify(p_room_id, 'closed');
    perform private.room_finish(p_room_id);
  elsif v_room.status = 'playing' then
    update public.rooms r
    set paused_at = coalesce(r.paused_at, now()), paused_reason = 'left'
    where r.id = p_room_id;
    -- Shown as not connected at once.
    update public.room_members m
    set last_seen_at = now() - private.seconds_setting('online_presence_seconds') - interval '1 second'
    where m.room_id = p_room_id and m.user_id = v_uid;
    perform private.room_notify(p_room_id, 'paused');
  end if;
end;
$$;

-- The room state of 0024 plus `paused_reason` and `heartbeat_seconds`. The old function stays as
-- the base, so its body is not copied here.
alter function private.room_state(uuid, uuid) rename to room_state_base;

create function private.room_state(p_room_id uuid, p_viewer uuid)
returns jsonb
language sql
stable
security definer
set search_path = ''
as $$
  select s.base || jsonb_build_object(
    'paused_reason', case when (s.base ->> 'paused')::boolean
                          then coalesce(r.paused_reason, 'away') end,
    'heartbeat_seconds', (private.setting('online_heartbeat_seconds'))::integer)
  from public.rooms r
  cross join lateral (select private.room_state_base(p_room_id, p_viewer) as base) s
  where r.id = p_room_id;
$$;

-- -----------------------------------------------------------------------------
-- The friend call card, before "Start"
-- -----------------------------------------------------------------------------
alter table public.room_questions
  add column call_friend_opened_at timestamptz;
comment on column public.room_questions.call_friend_opened_at is
  'The owner opened the friend call card; the call itself starts with use_room_helper.';

-- open_call_friend: the owner opened (p_open) or closed the friend call card
-- of the team whose turn it is. Nothing is used until "Start".
create function public.open_call_friend(p_room_id uuid, p_open boolean default true)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_uid  uuid := private.require_user();
  v_room public.rooms%rowtype := private.lock_owner_room(p_room_id, v_uid);
  v_game public.games%rowtype;
  v_q    public.room_questions%rowtype;
begin
  select * into v_game from public.games g where g.id = v_room.game_id;
  select * into v_q from public.room_questions q
  where q.room_id = p_room_id and q.judged_at is null
  for update;
  if not found then
    perform private.fail('no_open_question');
  end if;

  if p_open then
    if v_q.revealed_at is not null then
      perform private.fail('answers_closed');
    end if;
    if not ('callFriend' = any (case when v_game.turn = 'team1' then v_game.team1_helpers else v_game.team2_helpers end))
       or 'callFriend' = any (case when v_game.turn = 'team1' then v_game.team1_used_helpers
                                   else v_game.team2_used_helpers end) then
      perform private.fail('invalid_helper_usage');
    end if;
  end if;

  update public.room_questions q
  set call_friend_opened_at = case when p_open then coalesce(q.call_friend_opened_at, now()) end
  where q.room_id = p_room_id and q.slot = v_q.slot
    and q.call_friend_opened_at is distinct from case when p_open then coalesce(q.call_friend_opened_at, now()) end;
  if found then
    perform private.room_notify(p_room_id, 'helper');
  end if;
  return private.room_game_state(p_room_id, v_uid);
end;
$$;

-- The game state of 0023 plus `call_friend_waiting` on the open question.
alter function private.room_game_state(uuid, uuid) rename to room_game_state_base;

create function private.room_game_state(p_room_id uuid, p_viewer uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_state jsonb := private.room_game_state_base(p_room_id, p_viewer);
  v_q     public.room_questions%rowtype;
begin
  if v_state -> 'active' is null or jsonb_typeof(v_state -> 'active') <> 'object' then
    return v_state;
  end if;
  select * into v_q from public.room_questions q
  where q.room_id = p_room_id and q.judged_at is null;
  return jsonb_set(v_state, '{active,call_friend_waiting}', to_jsonb(
    v_q.call_friend_opened_at is not null and v_q.call_friend_from is null and v_q.revealed_at is null));
end;
$$;

-- -----------------------------------------------------------------------------
-- benchPlayer needs a team of two or more
-- -----------------------------------------------------------------------------
create function private.room_questions_check_bench()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if new.benched_user_id is not null
     and new.benched_user_id is distinct from old.benched_user_id
     and (select count(*) from public.room_members m
          where m.room_id = new.room_id
            and m.team = (select t.team from public.room_members t
                          where t.room_id = new.room_id and t.user_id = new.benched_user_id)) < 2 then
    perform private.fail('bench_one_player');
  end if;
  return new;
end;
$$;

create trigger room_questions_check_bench
before update of benched_user_id on public.room_questions
for each row execute function private.room_questions_check_bench();

-- -----------------------------------------------------------------------------
-- «قسّملي»: a different split each time
-- -----------------------------------------------------------------------------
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
  v_count  integer;
  v_try    integer := 0;
begin
  perform private.lock_owner_lobby(p_room_id, v_uid);
  select jsonb_object_agg(m.user_id, m.team), count(*) into v_before, v_count
  from public.room_members m where m.room_id = p_room_id;

  loop
    update public.room_members m
    set team      = (case when (s.n + s.first) % 2 = 0 then 'team1' else 'team2' end)::public.team_side,
        seated_at = clock_timestamp()
    from (select x.user_id, row_number() over (order by random()) as n, f.first
          from public.room_members x
          cross join (select floor(random() * 2)::integer as first) f
          where x.room_id = p_room_id) s
    where m.room_id = p_room_id and m.user_id = s.user_id;

    select jsonb_object_agg(m.user_id, m.team) into v_after
    from public.room_members m where m.room_id = p_room_id;
    v_try := v_try + 1;
    exit when v_count < 2 or v_after is distinct from v_before or v_try >= 20;
  end loop;

  perform private.room_notify(p_room_id, 'members');
  return private.room_state(p_room_id, v_uid);
end;
$$;

-- -----------------------------------------------------------------------------
-- Privileges
-- -----------------------------------------------------------------------------
revoke execute on function private.rooms_clear_paused_reason()        from public, anon, authenticated;
revoke execute on function private.room_questions_check_bench()       from public, anon, authenticated;
revoke execute on function private.room_state(uuid, uuid)             from public, anon, authenticated;
revoke execute on function private.room_state_base(uuid, uuid)        from public, anon, authenticated;
revoke execute on function private.room_game_state(uuid, uuid)        from public, anon, authenticated;
revoke execute on function private.room_game_state_base(uuid, uuid)   from public, anon, authenticated;

revoke execute on function public.open_call_friend(uuid, boolean)     from public, anon;
grant  execute on function public.open_call_friend(uuid, boolean)     to authenticated;

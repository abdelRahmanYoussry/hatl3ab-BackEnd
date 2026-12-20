-- =============================================================================
-- 0024 Online rooms: the design decisions (2026-12-20, docs/ONLINE_DESIGN.md).
--
--   * The room code is 6 digits ("482917"). A code whose room is over answers
--     room_ended instead of room_not_found.
--   * Players pick their own team: join_room puts nobody in a team, pick_team
--     does (switching is free in the lobby; after the start only a newcomer
--     picks). Whoever picked none when the game starts goes to the smaller one.
--   * The owner also swaps two players (full teams) and shuffles everyone.
--   * Nobody is removed from a room anymore.
--   * The owner coming back does not restart the game by itself: they see the
--     paused game and press "Continue" (resume_room), once each team has a
--     connected player.
--   * continue_offline: the owner finishes the game on their own phone. The
--     room closes for good and its game becomes a normal one
--     (get_game / save_game_progress).
--
-- New error codes: room_ended, room_paused, room_team_offline. Gone: room_kicked.
-- =============================================================================

-- -----------------------------------------------------------------------------
-- Nobody is removed from a room
-- -----------------------------------------------------------------------------
drop function public.kick_member(uuid, uuid);
drop table public.room_kicked;

-- -----------------------------------------------------------------------------
-- Tables
-- -----------------------------------------------------------------------------
alter table public.rooms drop constraint rooms_code_check;
-- Rooms of the old test builds: their codes no longer exist.
update public.rooms set status = 'finished', finished_at = now() where status <> 'finished';
update public.rooms set code = null;
alter table public.rooms
  add constraint rooms_code_check check (code ~ '^[0-9]{6}$'),
  add column continued_offline boolean not null default false;
create index rooms_code_idx on public.rooms (code);

comment on column public.rooms.continued_offline is
  'The owner took the game offline: the room is over and game_id is cleared.';

alter table public.room_members
  alter column team drop not null,
  add column seated_at timestamptz not null default clock_timestamp();

comment on column public.room_members.team is 'Null until the player picks a team.';
comment on column public.room_members.seated_at is 'Since when in this team: the order of the seats.';

-- -----------------------------------------------------------------------------
-- Internal helpers
-- -----------------------------------------------------------------------------

-- The room being played, locked. No move while the game waits for its owner.
create or replace function private.lock_playing_room(p_room_id uuid, p_uid uuid)
returns public.rooms
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_room public.rooms%rowtype := private.lock_room(p_room_id, p_uid);
begin
  if v_room.status <> 'playing' or v_room.game_id is null then
    perform private.fail('room_not_playing');
  end if;
  if private.room_paused_since(p_room_id) is not null then
    perform private.fail(case when p_uid = v_room.owner_id then 'room_paused' else 'forbidden' end);
  end if;
  return v_room;
end;
$$;

create or replace function private.room_assign_code(p_room_id uuid)
returns void
language plpgsql
security definer
set search_path = ''
as $$
begin
  for i in 1 .. 50 loop
    begin
      update public.rooms r set code = (100000 + floor(random() * 900000))::integer::text
      where r.id = p_room_id;
      return;
    exception when unique_violation then
      null;
    end;
  end loop;
  perform private.fail('room_code_unavailable');
end;
$$;

-- When the owner went away from the running game (null = it is not waiting).
create or replace function private.room_paused_since(p_room_id uuid)
returns timestamptz
language sql
stable
security definer
set search_path = ''
as $$
  select coalesce(r.paused_at,
                  case when m.last_seen_at < now() - private.seconds_setting('online_presence_seconds')
                       then m.last_seen_at end)
  from public.rooms r
  join public.room_members m on m.room_id = r.id and m.user_id = r.owner_id
  where r.id = p_room_id and r.status = 'playing';
$$;

-- "I'm here" from a member. Notices an owner who was away: the game is paused
-- from then on, until the owner resumes it. Broadcasts what changed.
create or replace function private.room_seen(p_room_id uuid, p_uid uuid)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_room     public.rooms%rowtype;
  v_since    timestamptz := private.room_paused_since(p_room_id);
  v_was_away boolean;
begin
  select * into v_room from public.rooms r where r.id = p_room_id;
  select m.last_seen_at < now() - private.seconds_setting('online_presence_seconds') into v_was_away
  from public.room_members m where m.room_id = p_room_id and m.user_id = p_uid;

  update public.room_members m set last_seen_at = now()
  where m.room_id = p_room_id and m.user_id = p_uid;

  if v_room.code is null and p_uid = v_room.owner_id and v_room.status <> 'finished' then
    perform private.room_assign_code(p_room_id);
  end if;
  if v_since is not null and v_room.paused_at is null then
    update public.rooms r set paused_at = v_since where r.id = p_room_id;
    perform private.room_notify(p_room_id, 'paused');
  elsif v_was_away then
    perform private.room_notify(p_room_id, 'members');
  end if;
end;
$$;

-- What the phones show: the room, its setup and its players (in seat order).
create or replace function private.room_state(p_room_id uuid, p_viewer uuid)
returns jsonb
language sql
stable
security definer
set search_path = ''
as $$
  select jsonb_build_object(
    'id',                r.id,
    'code',              r.code,
    'status',            r.status,
    'owner_id',          r.owner_id,
    'is_owner',          r.owner_id = p_viewer,
    'my_team',           (select m.team from public.room_members m where m.room_id = r.id and m.user_id = p_viewer),
    'paused',            s.since is not null,
    'paused_since',      s.since,
    'continued_offline', r.continued_offline,
    'name',              r.name,
    'team1_name',        r.team1_name,
    'team2_name',        r.team2_name,
    'category_ids',      to_jsonb(r.category_ids),
    'team1_helpers',     to_jsonb(r.team1_helpers),
    'team2_helpers',     to_jsonb(r.team2_helpers),
    'game_id',           r.game_id,
    'started_at',        r.started_at,
    'members', coalesce((
      select jsonb_agg(jsonb_build_object(
               'user_id',    m.user_id,
               'first_name', p.first_name,
               'last_name',  p.last_name,
               'team',       m.team,
               'is_owner',   m.user_id = r.owner_id,
               'connected',  m.last_seen_at >= now() - private.seconds_setting('online_presence_seconds'),
               'joined_at',  m.joined_at
             ) order by m.seated_at, m.user_id)
      from public.room_members m
      join public.profiles p on p.id = m.user_id
      where m.room_id = r.id
    ), '[]'::jsonb)
  )
  from public.rooms r
  cross join lateral (select private.room_paused_since(r.id) as since) s
  where r.id = p_room_id;
$$;

-- Puts a member in a team, in its next free seat.
create or replace function private.room_seat(p_room_id uuid, p_user_id uuid, p_team public.team_side)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_old public.team_side;
begin
  if p_team is null then
    perform private.fail('invalid_argument', 'p_team is required');
  end if;
  select m.team into v_old from public.room_members m
  where m.room_id = p_room_id and m.user_id = p_user_id;
  if not found then
    perform private.fail('room_not_found');
  end if;
  if v_old is not distinct from p_team then
    return;
  end if;
  if private.room_team_count(p_room_id, p_team) >= (private.setting('online_team_max_players'))::integer then
    perform private.fail('team_full');
  end if;
  update public.room_members m set team = p_team, seated_at = clock_timestamp()
  where m.room_id = p_room_id and m.user_id = p_user_id;
  perform private.room_notify(p_room_id, 'members');
end;
$$;

-- -----------------------------------------------------------------------------
-- Joining and teams
-- -----------------------------------------------------------------------------

-- join_room: by code, also after the start. A new player has no team yet
-- (pick_team). A member calling again comes back.
create or replace function public.join_room(p_code text)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_uid  uuid := private.require_user();
  -- "482917" or "482 917".
  v_code text := regexp_replace(coalesce(p_code, ''), '[^0-9]', '', 'g');
  v_room public.rooms%rowtype;
begin
  select * into v_room from public.rooms r
  where r.code = v_code and r.status <> 'finished'
  for update;
  if not found then
    perform private.fail(case when exists (select 1 from public.rooms r where r.code = v_code)
                              then 'room_ended' else 'room_not_found' end);
  end if;

  if not exists (select 1 from public.room_members m where m.room_id = v_room.id and m.user_id = v_uid) then
    if (select count(*) from public.room_members m where m.room_id = v_room.id)
       >= (private.setting('online_max_players'))::integer then
      perform private.fail('room_full');
    end if;
    insert into public.room_members (room_id, user_id) values (v_room.id, v_uid);
    perform private.room_notify(v_room.id, 'joined');
  end if;

  perform private.room_seen(v_room.id, v_uid);
  return private.room_state(v_room.id, v_uid);
end;
$$;

-- pick_team: a player takes a free seat. In the lobby they may switch as they
-- like; in a running game only who has no team yet picks one.
create function public.pick_team(p_room_id uuid, p_team public.team_side)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_uid  uuid := private.require_user();
  v_room public.rooms%rowtype := private.lock_room(p_room_id, v_uid);
begin
  if v_room.status <> 'lobby' and exists (
       select 1 from public.room_members m
       where m.room_id = p_room_id and m.user_id = v_uid and m.team is not null) then
    perform private.fail('room_not_in_lobby');
  end if;
  perform private.room_seat(p_room_id, v_uid, p_team);
  return private.room_state(p_room_id, v_uid);
end;
$$;

-- set_member_team: the owner moves a player, at any time.
create or replace function public.set_member_team(p_room_id uuid, p_user_id uuid, p_team public.team_side)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_uid  uuid := private.require_user();
  v_room public.rooms%rowtype := private.lock_room(p_room_id, v_uid);
begin
  if v_uid <> v_room.owner_id then
    perform private.fail('forbidden');
  end if;
  perform private.room_seat(p_room_id, p_user_id, p_team);
  return private.room_state(p_room_id, v_uid);
end;
$$;

-- swap_members: the owner swaps two players of different teams, seat for seat
-- (also when both teams are full).
create function public.swap_members(p_room_id uuid, p_user1 uuid, p_user2 uuid)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_uid  uuid := private.require_user();
  v_room public.rooms%rowtype := private.lock_room(p_room_id, v_uid);
  v_a    public.room_members%rowtype;
  v_b    public.room_members%rowtype;
begin
  if v_uid <> v_room.owner_id then
    perform private.fail('forbidden');
  end if;
  select * into v_a from public.room_members m where m.room_id = p_room_id and m.user_id = p_user1;
  select * into v_b from public.room_members m where m.room_id = p_room_id and m.user_id = p_user2;
  if v_a.user_id is null or v_b.user_id is null then
    perform private.fail('room_not_found');
  end if;
  if v_a.team is null or v_b.team is null or v_a.team = v_b.team then
    perform private.fail('invalid_argument', 'the players must be in different teams');
  end if;

  update public.room_members m
  set team      = case when m.user_id = p_user1 then v_b.team else v_a.team end,
      seated_at = case when m.user_id = p_user1 then v_b.seated_at else v_a.seated_at end
  where m.room_id = p_room_id and m.user_id in (p_user1, p_user2);
  perform private.room_notify(p_room_id, 'members');
  return private.room_state(p_room_id, v_uid);
end;
$$;

-- shuffle_teams: the owner splits everyone at random into two even teams.
create function public.shuffle_teams(p_room_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_uid   uuid := private.require_user();
  v_first integer := floor(random() * 2)::integer;
begin
  perform private.lock_owner_lobby(p_room_id, v_uid);
  update public.room_members m
  set team      = (case when (s.n + v_first) % 2 = 0 then 'team1' else 'team2' end)::public.team_side,
      seated_at = clock_timestamp()
  from (select x.user_id, row_number() over (order by random()) as n
        from public.room_members x where x.room_id = p_room_id) s
  where m.room_id = p_room_id and m.user_id = s.user_id;
  perform private.room_notify(p_room_id, 'members');
  return private.room_state(p_room_id, v_uid);
end;
$$;

-- -----------------------------------------------------------------------------
-- Start, leave, come back
-- -----------------------------------------------------------------------------

-- start_room: as before; whoever picked no team goes to the smaller one.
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

-- leave_room: a player leaves (the code brings them back). The owner leaving
-- closes a lobby (nothing was charged) and pauses a running game.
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
    update public.rooms r set paused_at = coalesce(r.paused_at, now()) where r.id = p_room_id;
    -- Shown as not connected at once.
    update public.room_members m
    set last_seen_at = now() - private.seconds_setting('online_presence_seconds') - interval '1 second'
    where m.room_id = p_room_id and m.user_id = v_uid;
    perform private.room_notify(p_room_id, 'paused');
  end if;
end;
$$;

-- resume_room: the owner is back and presses "Continue". Each team needs a
-- connected player. The pause is taken off the open question's timer, and off
-- a friend call that was running.
create function public.resume_room(p_room_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_uid   uuid := private.require_user();
  v_room  public.rooms%rowtype := private.lock_room(p_room_id, v_uid);
  v_since timestamptz := private.room_paused_since(p_room_id);
begin
  if v_uid <> v_room.owner_id then
    perform private.fail('forbidden');
  end if;
  if v_room.status <> 'playing' then
    perform private.fail('room_not_playing');
  end if;
  update public.room_members m set last_seen_at = now() where m.room_id = p_room_id and m.user_id = v_uid;
  if v_since is null then
    return private.room_state(p_room_id, v_uid);
  end if;
  if (select count(distinct m.team) from public.room_members m
      where m.room_id = p_room_id
        and m.last_seen_at >= now() - private.seconds_setting('online_presence_seconds')) < 2 then
    perform private.fail('room_team_offline');
  end if;

  update public.room_questions q
  set paused_for        = q.paused_for + (now() - greatest(v_since, q.opened_at)),
      call_friend_from  = case when q.call_friend_until > v_since
                               then q.call_friend_from + (now() - greatest(v_since, q.call_friend_from))
                               else q.call_friend_from end,
      call_friend_until = case when q.call_friend_until > v_since
                               then q.call_friend_until + (now() - greatest(v_since, q.call_friend_from))
                               else q.call_friend_until end
  where q.room_id = p_room_id and q.judged_at is null and q.revealed_at is null;
  update public.rooms r set paused_at = null where r.id = p_room_id;
  if v_room.code is null then
    perform private.room_assign_code(p_room_id);
  end if;
  perform private.room_notify(p_room_id, 'resumed');
  return private.room_state(p_room_id, v_uid);
end;
$$;

-- continue_offline: the owner finishes the game on their own phone. Final: the
-- room is over, and the game (scores, turn, used helpers, closed cells) is a
-- normal one from now on. An open question goes back to the board.
create function public.continue_offline(p_room_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_uid  uuid := private.require_user();
  v_room public.rooms%rowtype := private.lock_room(p_room_id, v_uid);
begin
  if v_uid <> v_room.owner_id then
    perform private.fail('forbidden');
  end if;
  if v_room.status <> 'playing' then
    perform private.fail('room_not_playing');
  end if;

  perform private.room_notify(p_room_id, 'offline');
  delete from public.room_questions q where q.room_id = p_room_id;
  update public.rooms r
  set status = 'finished', finished_at = now(), paused_at = null, game_id = null, continued_offline = true
  where r.id = p_room_id;
  return private.game_payload(v_room.game_id);
end;
$$;

-- -----------------------------------------------------------------------------
-- Privileges
-- -----------------------------------------------------------------------------
revoke execute on function private.room_seat(uuid, uuid, public.team_side)  from public, anon, authenticated;

revoke execute on function public.pick_team(uuid, public.team_side)         from public, anon;
revoke execute on function public.swap_members(uuid, uuid, uuid)            from public, anon;
revoke execute on function public.shuffle_teams(uuid)                       from public, anon;
revoke execute on function public.resume_room(uuid)                         from public, anon;
revoke execute on function public.continue_offline(uuid)                    from public, anon;

grant execute on function public.pick_team(uuid, public.team_side)          to authenticated;
grant execute on function public.swap_members(uuid, uuid, uuid)             to authenticated;
grant execute on function public.shuffle_teams(uuid)                        to authenticated;
grant execute on function public.resume_room(uuid)                          to authenticated;
grant execute on function public.continue_offline(uuid)                     to authenticated;

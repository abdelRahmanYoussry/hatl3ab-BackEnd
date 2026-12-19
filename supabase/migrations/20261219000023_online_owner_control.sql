-- =============================================================================
-- 0023 Online rooms run by the owner (client decisions, 2026-12-19;
-- docs/ONLINE_DESIGN.md). Replaces the typed-answers play of 0016 / 0018.
--
--   * Only the room owner acts: pick a cell, use a helper (for the team whose
--     turn it is), go back to the board, reveal, judge, adjust, finish. The
--     other phones show the same screens. Answers are spoken in an outside
--     call: no typed answers, no captains, no reveal countdown.
--   * The question timer counts up like offline: `elapsed_seconds` comes from
--     the server, and stops during callFriend and while the game is paused.
--   * The owner drops (no heartbeat for `online_presence_seconds`) or leaves:
--     the game pauses for everyone and nobody takes over. It goes on as soon
--     as the owner is back (heartbeat, or join_room with the code). Any other
--     player dropping or leaving changes nothing for the rest.
--   * Lobby: create_room needs only the categories and the game name. Players
--     join with the code and land in the smaller team; the owner moves them,
--     sets the team names and helpers (update_room) and starts.
--   * The owner can remove a player, who cannot come back to that room.
--   * "Play again": replay_room takes a finished room back to its lobby with
--     the same players, teams and setup; start_room charges a new paid game.
--   * Acting categories cannot be picked online.
--   * A question counts as played when its answer is revealed: going back to
--     the board leaves the cell, and the question, unplayed (as offline).
--   * A game paused for `online_code_hold_days` gives its code back; the owner
--     gets a new one on return.
--
-- New error codes: room_kicked, acting_not_online, room_not_finished.
-- Gone: room_waiting, answer_already_sent.
-- =============================================================================

-- -----------------------------------------------------------------------------
-- What the old play needed and nothing uses now
-- -----------------------------------------------------------------------------
drop function public.create_room(uuid[], text, text, text, text[], text[], public.team_side);
drop function public.join_room(text, public.team_side);
drop function public.set_captain(uuid, uuid);
drop function public.submit_answer(uuid, text[]);
drop function public.reveal_if_due(uuid);
drop function private.room_maybe_reveal(uuid);
drop function private.room_waiting_for(uuid);
drop function private.require_turn_captain(uuid, uuid, public.team_side);
drop function private.room_maintain(uuid);
drop function private.room_fix_captains(uuid);

drop table public.room_answers;

delete from public.app_settings where key in ('online_reveal_seconds', 'online_reconnect_seconds');
insert into public.app_settings (key, value, description) values
  ('online_presence_seconds', '30',
   'Online: a player seen (heartbeat) within this many seconds is connected. The game pauses when the owner is not.'),
  ('online_code_hold_days', '7',
   'Online: a paused game keeps its room code this many days after the owner was last seen.')
on conflict (key) do update set value = excluded.value, description = excluded.description;

-- -----------------------------------------------------------------------------
-- Tables
-- -----------------------------------------------------------------------------
drop index public.room_members_one_captain_idx;
alter table public.room_members drop column is_captain;

alter table public.rooms
  drop column reveal_seconds,
  -- Null only while a long paused game has no code.
  alter column code drop not null,
  -- Set by the owner in the lobby; start_room needs them.
  alter column team1_name drop not null,
  alter column team2_name drop not null,
  alter column team1_helpers drop not null,
  alter column team2_helpers drop not null,
  add column paused_at   timestamptz,
  add column lobby_since timestamptz not null default now(),
  add column replay_of   uuid references public.games (id) on delete set null;

comment on column public.rooms.paused_at is 'The owner is away since then: the game waits for them.';
comment on column public.rooms.replay_of is 'Play again: the finished game the next start_room replays (always paid).';

alter table public.room_questions
  drop column reveal_due_at,
  add column call_friend_from timestamptz,
  add column paused_for       interval not null default '0',
  add column answer_shown     boolean not null default false;

comment on column public.room_questions.paused_for is 'Time the owner was away with this question open (not on the timer).';
comment on column public.room_questions.answer_shown is
  'What every phone shows: the answer, or (after the reveal) the question again.';

create table public.room_kicked (
  room_id   uuid not null references public.rooms (id) on delete cascade,
  user_id   uuid not null references public.profiles (id) on delete cascade,
  kicked_at timestamptz not null default now(),
  primary key (room_id, user_id)
);
alter table public.room_kicked enable row level security;
comment on table public.room_kicked is 'Online: players the owner removed; they cannot join that room again. RPCs only.';
comment on table public.room_members is 'Players of an online room: team, last heartbeat.';
comment on table public.room_questions is 'Online: one row per opened cell of a room game (timer, helpers, verdict).';

-- -----------------------------------------------------------------------------
-- Internal helpers
-- -----------------------------------------------------------------------------

-- The caller's room whatever its status, locked.
create or replace function private.lock_member_room(p_room_id uuid, p_uid uuid)
returns public.rooms
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_room public.rooms%rowtype;
begin
  select * into v_room from public.rooms r where r.id = p_room_id for update;
  if not found or not exists (
       select 1 from public.room_members m where m.room_id = p_room_id and m.user_id = p_uid) then
    perform private.fail('room_not_found');
  end if;
  return v_room;
end;
$$;

-- The room being played, locked, for a move only its owner may make.
create or replace function private.lock_owner_room(p_room_id uuid, p_uid uuid)
returns public.rooms
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_room public.rooms%rowtype := private.lock_playing_room(p_room_id, p_uid);
begin
  if p_uid <> v_room.owner_id then
    perform private.fail('forbidden');
  end if;
  return v_room;
end;
$$;

-- The owner's lobby, locked.
create or replace function private.lock_owner_lobby(p_room_id uuid, p_uid uuid)
returns public.rooms
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_room public.rooms%rowtype := private.lock_room(p_room_id, p_uid);
begin
  if p_uid <> v_room.owner_id then
    perform private.fail('forbidden');
  end if;
  if v_room.status <> 'lobby' then
    perform private.fail('room_not_in_lobby');
  end if;
  return v_room;
end;
$$;

create or replace function private.check_room_categories(p_category_ids uuid[])
returns void
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_per_game integer := (private.setting('categories_per_game'))::integer;
begin
  if p_category_ids is null
     or coalesce(array_length(p_category_ids, 1), 0) <> v_per_game
     or (select count(distinct x) from unnest(p_category_ids) x) <> v_per_game
     or (select count(*) from public.categories c
         where c.id = any (p_category_ids) and c.is_active) <> v_per_game then
    perform private.fail('invalid_categories');
  end if;
  if exists (select 1 from public.categories c where c.id = any (p_category_ids) and c.mode = 'acting') then
    perform private.fail('acting_not_online');
  end if;
end;
$$;

-- Gives the room a free code (unique among open rooms).
create or replace function private.room_assign_code(p_room_id uuid)
returns void
language plpgsql
security definer
set search_path = ''
as $$
begin
  for i in 1 .. 50 loop
    begin
      update public.rooms r set code = 'HT-' || (1000 + floor(random() * 9000))::integer::text
      where r.id = p_room_id;
      return;
    exception when unique_violation then
      null;
    end;
  end loop;
  perform private.fail('room_code_unavailable');
end;
$$;

-- When the owner went away (null = the owner is here).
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
  where r.id = p_room_id;
$$;

-- "I'm here" from a member. The owner coming back takes the pause off the
-- open question's timer (and off a friend call that was running); anyone
-- else's call notices an owner who is gone. Broadcasts what changed.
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

  if v_room.status = 'finished' then
    if v_was_away then
      perform private.room_notify(p_room_id, 'members');
    end if;
  elsif p_uid = v_room.owner_id then
    if v_room.code is null then
      perform private.room_assign_code(p_room_id);
    end if;
    if v_since is not null then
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
      perform private.room_notify(p_room_id, 'resumed');
    end if;
  elsif v_since is not null and v_room.paused_at is null then
    update public.rooms r set paused_at = v_since where r.id = p_room_id;
    perform private.room_notify(p_room_id, 'paused');
  elsif v_was_away then
    perform private.room_notify(p_room_id, 'members');
  end if;
end;
$$;

-- Tells the room's phones to refresh (server-only broadcast).
create or replace function private.room_notify(p_room_id uuid, p_event text)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_code text;
begin
  select r.code into v_code from public.rooms r where r.id = p_room_id;
  if v_code is null then
    return;
  end if;
  perform realtime.send(
    jsonb_build_object('room_id', p_room_id, 'event', p_event),
    'room_changed',
    'room:' || v_code,
    true);
end;
$$;

-- Members of an open room, and of a finished one until its code is reused
-- (they wait there for "Play again").
create or replace function private.is_room_topic_member(p_topic text)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (
    select 1
    from public.rooms r
    join public.room_members m on m.room_id = r.id
    where p_topic = 'room:' || r.code
      and m.user_id = (select auth.uid())
      and (r.status <> 'finished'
           or not exists (select 1 from public.rooms o where o.code = r.code and o.status <> 'finished')));
$$;

-- What the phones show: the room, its setup and its players.
create or replace function private.room_state(p_room_id uuid, p_viewer uuid)
returns jsonb
language sql
stable
security definer
set search_path = ''
as $$
  select jsonb_build_object(
    'id',             r.id,
    'code',           r.code,
    'status',         r.status,
    'owner_id',       r.owner_id,
    'is_owner',       r.owner_id = p_viewer,
    'my_team',        (select m.team from public.room_members m where m.room_id = r.id and m.user_id = p_viewer),
    'paused',         r.status <> 'finished' and s.since is not null,
    'paused_since',   case when r.status <> 'finished' then s.since end,
    'name',           r.name,
    'team1_name',     r.team1_name,
    'team2_name',     r.team2_name,
    'category_ids',   to_jsonb(r.category_ids),
    'team1_helpers',  to_jsonb(r.team1_helpers),
    'team2_helpers',  to_jsonb(r.team2_helpers),
    'game_id',        r.game_id,
    'started_at',     r.started_at,
    'members', coalesce((
      select jsonb_agg(jsonb_build_object(
               'user_id',    m.user_id,
               'first_name', p.first_name,
               'last_name',  p.last_name,
               'team',       m.team,
               'is_owner',   m.user_id = r.owner_id,
               'connected',  case when m.user_id = r.owner_id then s.since is null
                                  else m.last_seen_at >= now() - private.seconds_setting('online_presence_seconds') end,
               'joined_at',  m.joined_at
             ) order by m.joined_at, m.user_id)
      from public.room_members m
      join public.profiles p on p.id = m.user_id
      where m.room_id = r.id
    ), '[]'::jsonb)
  )
  from public.rooms r
  cross join lateral (select private.room_paused_since(r.id) as since) s
  where r.id = p_room_id;
$$;

-- -----------------------------------------------------------------------------
-- Lobby
-- -----------------------------------------------------------------------------

-- create_room: the categories and the game name; the rest is set in the
-- lobby. Checked now, charged on start_room.
create function public.create_room(p_category_ids uuid[], p_name text)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_uid     uuid := private.require_user();
  v_room_id uuid;
begin
  perform private.check_room_categories(p_category_ids);
  if char_length(btrim(coalesce(p_name, ''))) not between 1 and 60 then
    perform private.fail('invalid_game_name');
  end if;

  -- Fail early when "Start" could not be paid (a free game or a paid one).
  if private.free_claims_count(v_uid) >= (private.setting('free_games_per_account'))::integer
     and private.balance_of(v_uid) < 1 then
    perform private.fail('insufficient_balance');
  end if;

  -- Free the codes of lobbies never started and of games paused for days
  -- (those stay: the owner gets a new code on return).
  update public.rooms r
  set status = 'finished', finished_at = now()
  where r.status = 'lobby'
    and r.lobby_since < now() - make_interval(hours => (private.setting('online_lobby_hours'))::integer);
  update public.rooms r
  set code = null, paused_at = coalesce(r.paused_at, m.last_seen_at)
  from public.room_members m
  where m.room_id = r.id and m.user_id = r.owner_id
    and r.status = 'playing' and r.code is not null
    and coalesce(r.paused_at, m.last_seen_at)
        < now() - make_interval(days => (private.setting('online_code_hold_days'))::integer);

  insert into public.rooms (owner_id, created_by, name, category_ids)
  values (v_uid, v_uid, btrim(p_name), p_category_ids)
  returning id into v_room_id;
  perform private.room_assign_code(v_room_id);

  insert into public.room_members (room_id, user_id, team) values (v_room_id, v_uid, 'team1');
  return private.room_state(v_room_id, v_uid);
end;
$$;

-- update_room: the owner's setup in the lobby. Null = unchanged.
create function public.update_room(
  p_room_id       uuid,
  p_team1_name    text   default null,
  p_team2_name    text   default null,
  p_team1_helpers text[] default null,
  p_team2_helpers text[] default null,
  p_name          text   default null,
  p_category_ids  uuid[] default null
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_uid uuid := private.require_user();
begin
  perform private.lock_owner_lobby(p_room_id, v_uid);

  if char_length(btrim(p_team1_name)) not between 1 and 40
     or char_length(btrim(p_team2_name)) not between 1 and 40 then
    perform private.fail('invalid_team_name');
  end if;
  if char_length(btrim(p_name)) not between 1 and 60 then
    perform private.fail('invalid_game_name');
  end if;
  if p_team1_helpers is not null then
    perform private.validate_helper_picks(p_team1_helpers);
  end if;
  if p_team2_helpers is not null then
    perform private.validate_helper_picks(p_team2_helpers);
  end if;
  if p_category_ids is not null then
    perform private.check_room_categories(p_category_ids);
  end if;

  update public.rooms r
  set team1_name    = coalesce(btrim(p_team1_name), r.team1_name),
      team2_name    = coalesce(btrim(p_team2_name), r.team2_name),
      team1_helpers = coalesce(p_team1_helpers, r.team1_helpers),
      team2_helpers = coalesce(p_team2_helpers, r.team2_helpers),
      name          = coalesce(btrim(p_name), r.name),
      category_ids  = coalesce(p_category_ids, r.category_ids)
  where r.id = p_room_id;

  perform private.room_notify(p_room_id, 'setup');
  return private.room_state(p_room_id, v_uid);
end;
$$;

-- join_room: by code, also after the start. A new player lands in the smaller
-- team; a member calling again comes back (the owner: the game goes on).
create function public.join_room(p_code text)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_uid   uuid := private.require_user();
  v_room  public.rooms%rowtype;
  v_team1 integer;
  v_team2 integer;
begin
  select * into v_room from public.rooms r
  -- "HT-4821", "ht-4821" or just "4821".
  where r.code = regexp_replace(upper(btrim(coalesce(p_code, ''))), '^([0-9]{4})$', 'HT-\1')
    and r.status <> 'finished'
  for update;
  if not found then
    perform private.fail('room_not_found');
  end if;

  if not exists (select 1 from public.room_members m where m.room_id = v_room.id and m.user_id = v_uid) then
    if exists (select 1 from public.room_kicked k where k.room_id = v_room.id and k.user_id = v_uid) then
      perform private.fail('room_kicked');
    end if;
    v_team1 := private.room_team_count(v_room.id, 'team1');
    v_team2 := private.room_team_count(v_room.id, 'team2');
    if v_team1 + v_team2 >= (private.setting('online_max_players'))::integer
       or least(v_team1, v_team2) >= (private.setting('online_team_max_players'))::integer then
      perform private.fail('room_full');
    end if;
    insert into public.room_members (room_id, user_id, team)
    values (v_room.id, v_uid, (case when v_team2 < v_team1 then 'team2' else 'team1' end)::public.team_side);
    perform private.room_notify(v_room.id, 'joined');
  end if;

  perform private.room_seen(v_room.id, v_uid);
  return private.room_state(v_room.id, v_uid);
end;
$$;

-- room_heartbeat: "I'm here" (about every 10 s) + the room state. Also works
-- after the end, while the players wait for "Play again".
create or replace function public.room_heartbeat(p_room_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_uid uuid := private.require_user();
begin
  perform private.lock_member_room(p_room_id, v_uid);
  perform private.room_seen(p_room_id, v_uid);
  return private.room_state(p_room_id, v_uid);
end;
$$;

-- get_my_rooms: the caller's open rooms, newest first, to come back to
-- ("Continue" on the home screen, also from another phone).
create function public.get_my_rooms()
returns jsonb
language sql
stable
security definer
set search_path = ''
as $$
  select coalesce(jsonb_agg(private.room_state(r.id, m.user_id) order by r.updated_at desc), '[]'::jsonb)
  from public.room_members m
  join public.rooms r on r.id = m.room_id
  where m.user_id = (select private.require_user())
    and r.status <> 'finished';
$$;

-- set_member_team: the owner splits the players, at any time (people may
-- still come in after the start).
create or replace function public.set_member_team(p_room_id uuid, p_user_id uuid, p_team public.team_side)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_uid  uuid := private.require_user();
  v_room public.rooms%rowtype := private.lock_room(p_room_id, v_uid);
  v_old  public.team_side;
begin
  if p_team is null then
    perform private.fail('invalid_argument', 'p_team is required');
  end if;
  if v_uid <> v_room.owner_id then
    perform private.fail('forbidden');
  end if;

  select m.team into v_old from public.room_members m
  where m.room_id = p_room_id and m.user_id = p_user_id;
  if not found then
    perform private.fail('room_not_found');
  end if;

  if v_old <> p_team then
    if private.room_team_count(p_room_id, p_team) >= (private.setting('online_team_max_players'))::integer then
      perform private.fail('team_full');
    end if;
    update public.room_members m set team = p_team
    where m.room_id = p_room_id and m.user_id = p_user_id;
    perform private.room_notify(p_room_id, 'members');
  end if;
  return private.room_state(p_room_id, v_uid);
end;
$$;

-- kick_member: the owner removes a player, who cannot join this room again.
create function public.kick_member(p_room_id uuid, p_user_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_uid  uuid := private.require_user();
  v_room public.rooms%rowtype := private.lock_room(p_room_id, v_uid);
begin
  if v_uid <> v_room.owner_id or p_user_id = v_uid then
    perform private.fail('forbidden');
  end if;
  delete from public.room_members m where m.room_id = p_room_id and m.user_id = p_user_id;
  if not found then
    perform private.fail('room_not_found');
  end if;
  insert into public.room_kicked (room_id, user_id) values (p_room_id, p_user_id);
  perform private.room_notify(p_room_id, 'members');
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
    perform private.room_notify(p_room_id, 'paused');
  end if;
end;
$$;

-- start_room: owner only, both teams need a player, a name and 3 helpers
-- (checked by start_game). One game is charged from the owner's balance.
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
begin
  if private.room_team_count(p_room_id, 'team1') = 0 or private.room_team_count(p_room_id, 'team2') = 0 then
    perform private.fail('room_teams_incomplete');
  end if;
  perform private.check_room_categories(v_room.category_ids);

  v_payload := public.start_game(
    p_category_ids  => v_room.category_ids,
    p_name          => v_room.name,
    p_team1_name    => v_room.team1_name,
    p_team2_name    => v_room.team2_name,
    p_team1_helpers => v_room.team1_helpers,
    p_team2_helpers => v_room.team2_helpers,
    p_replay_of     => v_room.replay_of);

  update public.rooms r
  set status = 'playing', started_at = now(), game_id = (v_payload #>> '{game,id}')::uuid, replay_of = null
  where r.id = p_room_id;

  perform private.room_notify(p_room_id, 'started');
  return private.room_state(p_room_id, v_uid);
end;
$$;

-- replay_room: "Play again". The finished room goes back to its lobby with
-- the same players, teams, names, helpers and categories; start_room then
-- charges a new paid game.
create function public.replay_room(p_room_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_uid  uuid := private.require_user();
  v_room public.rooms%rowtype := private.lock_member_room(p_room_id, v_uid);
  v_taken boolean;
begin
  if v_uid <> v_room.owner_id then
    perform private.fail('forbidden');
  end if;
  if v_room.status <> 'finished' or v_room.game_id is null then
    perform private.fail('room_not_finished');
  end if;
  if private.balance_of(v_uid) < 1 then
    perform private.fail('insufficient_balance');
  end if;

  delete from public.room_questions q where q.room_id = p_room_id;

  -- Another open room may have taken the code since: then a new one.
  v_taken := exists (select 1 from public.rooms o where o.code = v_room.code and o.status <> 'finished');
  update public.rooms r
  set status = 'lobby', finished_at = null, started_at = null, paused_at = null, lobby_since = now(),
      replay_of = r.game_id, game_id = null, code = case when v_taken then null else r.code end
  where r.id = p_room_id;
  if v_taken or v_room.code is null then
    perform private.room_assign_code(p_room_id);
  end if;

  perform private.room_notify(p_room_id, 'replay');
  return private.room_state(p_room_id, v_uid);
end;
$$;

-- -----------------------------------------------------------------------------
-- Playing
-- -----------------------------------------------------------------------------

-- What a room member sees of the game. The open question is left out for a
-- benched viewer; the answer comes only after the reveal.
create or replace function private.room_game_state(p_room_id uuid, p_viewer uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_room   public.rooms%rowtype;
  v_game   public.games%rowtype;
  v_q      public.room_questions%rowtype;
  v_cell   record;
  v_clock  timestamptz;
  v_active jsonb;
begin
  select * into v_room from public.rooms r where r.id = p_room_id;
  select * into v_game from public.games g where g.id = v_room.game_id;

  select * into v_q from public.room_questions q
  where q.room_id = p_room_id and q.judged_at is null;

  if found then
    select gq.category_id, gq.value, q.question_text, q.question_text_franco, q.question_media_type,
           q.question_media_path, q.answer_text, q.answer_text_franco, q.answer_media_type, q.answer_media_path
    into v_cell
    from public.game_questions gq
    join public.questions q on q.id = gq.question_id
    where gq.game_id = v_game.id and gq.slot = v_q.slot;

    -- The timer stops at the reveal and while the owner is away.
    v_clock := greatest(v_q.opened_at,
                        least(now(), v_q.revealed_at, private.room_paused_since(p_room_id)));

    v_active := jsonb_build_object(
      'slot',              v_q.slot,
      'category_id',       v_cell.category_id,
      'value',             v_cell.value,
      'asking_team',       v_q.asking_team,
      'answering_team',    v_q.answering_team,
      'ambush_by',         v_q.ambush_by,
      'bounced_back',      v_q.bounced_back,
      'two_answers_team',  v_q.two_answers_team,
      'benched_user_id',   v_q.benched_user_id,
      'opened_at',         v_q.opened_at,
      'elapsed_seconds',   greatest(0, floor(extract(epoch from
                             v_clock - v_q.opened_at - v_q.paused_for
                             - case when v_q.call_friend_from is null then interval '0'
                                    else greatest(interval '0',
                                                  least(v_clock, v_q.call_friend_until) - v_q.call_friend_from) end)))::integer,
      -- Left of the running friend call; null when there is none.
      'call_friend_seconds', case when v_q.revealed_at is null and v_q.call_friend_until > v_clock
                                  then ceil(extract(epoch from v_q.call_friend_until - greatest(v_clock, v_q.call_friend_from)))::integer end,
      'revealed_at',       v_q.revealed_at,
      'answer_shown',      v_q.answer_shown,
      'is_benched',        v_q.benched_user_id is not distinct from p_viewer,
      'question', case when v_q.benched_user_id is distinct from p_viewer then jsonb_build_object(
                    'question_text',       v_cell.question_text,
                    'question_text_franco', v_cell.question_text_franco,
                    'question_media_type', v_cell.question_media_type,
                    'question_media_path', v_cell.question_media_path) end,
      'reveal', case when v_q.revealed_at is not null then jsonb_build_object(
                  'answer_text',       v_cell.answer_text,
                  'answer_text_franco', v_cell.answer_text_franco,
                  'answer_media_type', v_cell.answer_media_type,
                  'answer_media_path', v_cell.answer_media_path) end
    );
  end if;

  return jsonb_build_object(
    'server_now',  now(),
    'room',        private.room_state(p_room_id, p_viewer),
    'game', jsonb_build_object(
      'id',                 v_game.id,
      'name',               v_game.name,
      'team1_name',         v_game.team1_name,
      'team2_name',         v_game.team2_name,
      'team1_score',        v_game.team1_score,
      'team2_score',        v_game.team2_score,
      'turn',               v_game.turn,
      'status',             v_game.status,
      'team1_helpers',      to_jsonb(v_game.team1_helpers),
      'team2_helpers',      to_jsonb(v_game.team2_helpers),
      'team1_used_helpers', to_jsonb(v_game.team1_used_helpers),
      'team2_used_helpers', to_jsonb(v_game.team2_used_helpers),
      'pending_ambush',     v_game.pending_ambush,
      'winner', case
                  when v_game.status <> 'finished' then null
                  when v_game.team1_score > v_game.team2_score then 'team1'
                  when v_game.team2_score > v_game.team1_score then 'team2'
                  else 'draw' end),
    'categories', coalesce((
      select jsonb_agg(jsonb_build_object(
               'position',    gc.position,
               'id',          c.id,
               'name_ar',     c.name_ar,
               'name_franco', c.name_franco,
               'image_path',  c.image_path,
               'mode',        c.mode
             ) order by gc.position)
      from public.game_categories gc
      join public.categories c on c.id = gc.category_id
      where gc.game_id = v_game.id
    ), '[]'::jsonb),
    -- The board: no question text or answers here.
    'cells', coalesce((
      select jsonb_agg(jsonb_build_object(
               'slot',        gq.slot,
               'category_id', gq.category_id,
               'value',       gq.value,
               'answered_by', gq.answered_by,
               'closed',      gq.answered_by is not null
             ) order by gq.slot)
      from public.game_questions gq
      where gq.game_id = v_game.id
    ), '[]'::jsonb),
    'active', v_active
  );
end;
$$;

-- pick_cell: the owner opens the cell the team asked for.
create or replace function public.pick_cell(p_room_id uuid, p_slot integer)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_uid    uuid := private.require_user();
  v_room   public.rooms%rowtype := private.lock_owner_room(p_room_id, v_uid);
  v_game   public.games%rowtype;
  v_closed boolean;
begin
  select * into v_game from public.games g where g.id = v_room.game_id for update;

  if exists (select 1 from public.room_questions q where q.room_id = p_room_id and q.judged_at is null) then
    perform private.fail('question_open');
  end if;
  select gq.answered_by is not null into v_closed
  from public.game_questions gq where gq.game_id = v_game.id and gq.slot = p_slot;
  if not found then
    perform private.fail('invalid_argument', 'unknown slot');
  end if;
  if v_closed then
    perform private.fail('cell_closed');
  end if;

  insert into public.room_questions (room_id, slot, asking_team, answering_team, ambush_by)
  values (p_room_id, p_slot, v_game.turn, v_game.turn,
          case when v_game.pending_ambush = v_game.turn then v_game.turn end);
  update public.games g set pending_ambush = null
  where g.id = v_game.id and g.pending_ambush = g.turn;

  perform private.room_notify(p_room_id, 'question');
  return private.room_game_state(p_room_id, v_uid);
end;
$$;

-- return_to_board: leaves the open question unjudged, before its answer is
-- revealed. The cell stays open, the same team picks again, and helpers used
-- on it (the ambush included) stay used. Same as GameEngine.returnToBoard.
create function public.return_to_board(p_room_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_uid      uuid := private.require_user();
  v_revealed boolean;
begin
  perform private.lock_owner_room(p_room_id, v_uid);
  select q.revealed_at is not null into v_revealed
  from public.room_questions q where q.room_id = p_room_id and q.judged_at is null;
  if not found then
    perform private.fail('no_open_question');
  end if;
  if v_revealed then
    perform private.fail('answers_closed');
  end if;

  delete from public.room_questions q where q.room_id = p_room_id and q.judged_at is null;
  perform private.room_notify(p_room_id, 'board');
  return private.room_game_state(p_room_id, v_uid);
end;
$$;

-- reveal_answer: «الإجابة» for everyone. The question counts as played (for
-- the owner, who paid). With p_shown = false: back to the question, after
-- the answer was seen.
create function public.reveal_answer(p_room_id uuid, p_shown boolean default true)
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
  if v_q.revealed_at is null and not coalesce(p_shown, true) then
    perform private.fail('not_revealed');
  end if;

  update public.room_questions q
  set answer_shown = coalesce(p_shown, true),
      revealed_at  = coalesce(q.revealed_at, now())
  where q.room_id = p_room_id and q.slot = v_q.slot;

  if v_q.revealed_at is null then
    update public.game_questions gq set played_at = coalesce(gq.played_at, now())
    where gq.game_id = v_game.id and gq.slot = v_q.slot;

    if not v_game.is_free then
      insert into public.user_question_history (user_id, question_id, game_id, played_at)
      select v_game.user_id, gq.question_id, v_game.id, gq.played_at
      from public.game_questions gq
      where gq.game_id = v_game.id and gq.slot = v_q.slot
      on conflict (user_id, question_id)
      do update set game_id = excluded.game_id, played_at = excluded.played_at
      where public.user_question_history.played_at < excluded.played_at;
    end if;
  end if;

  perform private.room_notify(p_room_id, 'revealed');
  return private.room_game_state(p_room_id, v_uid);
end;
$$;

-- use_room_helper: the owner uses a helper of the team whose turn it is.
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
  v_picked text[];
  v_used   text[];
begin
  select * into v_game from public.games g where g.id = v_room.game_id for update;

  if v_game.turn = 'team1' then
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
             where m.room_id = p_room_id and m.user_id = p_target_user and m.team <> v_game.turn) then
          perform private.fail('invalid_argument', 'p_target_user must be a player of the other team');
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
  set team1_used_helpers = case when v_game.turn = 'team1' then v_used || p_helper else g.team1_used_helpers end,
      team2_used_helpers = case when v_game.turn = 'team2' then v_used || p_helper else g.team2_used_helpers end,
      pending_ambush     = case when p_helper = 'ambush' then v_game.turn else g.pending_ambush end
  where g.id = v_game.id;

  perform private.room_notify(p_room_id, 'helper');
  return private.room_game_state(p_room_id, v_uid);
end;
$$;

-- end_call_friend: the owner ends the friend call early; the timer goes on.
-- (By itself it ends after call_friend_seconds.)
create function public.end_call_friend(p_room_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_uid uuid := private.require_user();
begin
  perform private.lock_owner_room(p_room_id, v_uid);
  update public.room_questions q set call_friend_until = now()
  where q.room_id = p_room_id and q.judged_at is null and q.call_friend_until > now();
  if found then
    perform private.room_notify(p_room_id, 'helper');
  end if;
  return private.room_game_state(p_room_id, v_uid);
end;
$$;

-- -----------------------------------------------------------------------------
-- Privileges
-- -----------------------------------------------------------------------------
revoke execute on function private.lock_member_room(uuid, uuid)   from public, anon, authenticated;
revoke execute on function private.lock_owner_room(uuid, uuid)    from public, anon, authenticated;
revoke execute on function private.lock_owner_lobby(uuid, uuid)   from public, anon, authenticated;
revoke execute on function private.check_room_categories(uuid[])  from public, anon, authenticated;
revoke execute on function private.room_assign_code(uuid)         from public, anon, authenticated;
revoke execute on function private.room_paused_since(uuid)        from public, anon, authenticated;
revoke execute on function private.room_seen(uuid, uuid)          from public, anon, authenticated;

revoke execute on function public.create_room(uuid[], text)                                      from public, anon;
revoke execute on function public.update_room(uuid, text, text, text[], text[], text, uuid[])    from public, anon;
revoke execute on function public.join_room(text)                                                from public, anon;
revoke execute on function public.get_my_rooms()                                                 from public, anon;
revoke execute on function public.kick_member(uuid, uuid)                                        from public, anon;
revoke execute on function public.replay_room(uuid)                                              from public, anon;
revoke execute on function public.return_to_board(uuid)                                          from public, anon;
revoke execute on function public.reveal_answer(uuid, boolean)                                   from public, anon;
revoke execute on function public.end_call_friend(uuid)                                          from public, anon;

grant execute on function public.create_room(uuid[], text)                                       to authenticated;
grant execute on function public.update_room(uuid, text, text, text[], text[], text, uuid[])     to authenticated;
grant execute on function public.join_room(text)                                                 to authenticated;
grant execute on function public.get_my_rooms()                                                  to authenticated;
grant execute on function public.kick_member(uuid, uuid)                                         to authenticated;
grant execute on function public.replay_room(uuid)                                               to authenticated;
grant execute on function public.return_to_board(uuid)                                           to authenticated;
grant execute on function public.reveal_answer(uuid, boolean)                                    to authenticated;
grant execute on function public.end_call_friend(uuid)                                           to authenticated;

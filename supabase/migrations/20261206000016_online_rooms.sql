-- =============================================================================
-- 0016 Online rooms, part A: the lobby (docs/ONLINE_DESIGN.md).
--
-- Two remote teams, every player on their own phone, everyone signed in.
--   * The owner sets the game up (categories, names, helpers) and gets a code
--     like HT-4821 to share. Players join with it and pick a team
--     (12 players at most, 6 per team). Joining after the start is allowed.
--   * The first player of a team is its captain (the only one who picks a
--     cell). The owner can change the captain and move players.
--   * "Start" (owner only) charges one normal game from the owner's balance
--     through start_game. The room game is never sent whole to a phone:
--     get_game / save_game_progress refuse it (answers stay on the server).
--   * Connection: every phone calls room_heartbeat (about every 10 s).
--     Seen in the last `online_presence_seconds` = connected. When the owner
--     (or a captain) has been away for `online_reconnect_seconds`, the role
--     moves to the oldest connected player (of that team, for a captain).
--   * Realtime: every change is broadcast by the server on the private
--     channel `room:<code>` (event `room_changed`); phones then call
--     get_room. Only members may listen or track presence there, and
--     phones cannot broadcast (no spoofed events).
--
-- Part B (playing: cells, hidden answers, reveal, judging, helpers) follows.
--
-- New error codes: room_not_found, room_full, team_full, room_not_in_lobby,
--   room_teams_incomplete, room_code_unavailable, room_game.
-- =============================================================================

insert into public.app_settings (key, value, description) values
  ('online_max_players',       '12', 'Online: players in a room, at most.'),
  ('online_team_max_players',  '6',  'Online: players in one team, at most.'),
  ('online_reveal_seconds',    '90', 'Online: the answer is revealed when both teams answered, or after this many seconds.'),
  ('online_presence_seconds',  '30', 'Online: a player seen (heartbeat) within this many seconds is connected.'),
  ('online_reconnect_seconds', '120', 'Online: the game waits this long for a disconnected player; then the owner / captain role moves on.'),
  ('online_lobby_hours',       '24', 'Online: a room never started is closed after this many hours (frees its code).')
on conflict (key) do update set value = excluded.value, description = excluded.description;

create type public.room_status as enum ('lobby', 'playing', 'finished');

-- -----------------------------------------------------------------------------
-- Tables (no direct access from the app: RLS on, no policies; RPCs only)
-- -----------------------------------------------------------------------------
create table public.rooms (
  id             uuid primary key default gen_random_uuid(),
  code           text not null check (code ~ '^HT-[0-9]{4}$'),
  owner_id       uuid not null references public.profiles (id) on delete cascade,
  created_by     uuid not null references public.profiles (id) on delete cascade,
  status         public.room_status not null default 'lobby',
  reveal_seconds integer not null check (reveal_seconds > 0),
  -- The game as the owner set it up; start_game is called with it.
  name           text not null,
  team1_name     text not null,
  team2_name     text not null,
  category_ids   uuid[] not null,
  team1_helpers  text[] not null,
  team2_helpers  text[] not null,
  game_id        uuid unique references public.games (id) on delete set null,
  created_at     timestamptz not null default now(),
  updated_at     timestamptz not null default now(),
  started_at     timestamptz,
  finished_at    timestamptz,
  constraint rooms_finished_at_matches_status check ((status = 'finished') = (finished_at is not null))
);

-- A code is unique among open rooms; a finished room frees it.
create unique index rooms_open_code_idx on public.rooms (code) where status <> 'finished';
create index rooms_owner_idx on public.rooms (owner_id);

create trigger rooms_set_updated_at
  before update on public.rooms
  for each row execute function private.set_updated_at();

create table public.room_members (
  room_id      uuid not null references public.rooms (id) on delete cascade,
  user_id      uuid not null references public.profiles (id) on delete cascade,
  team         public.team_side not null,
  is_captain   boolean not null default false,
  joined_at    timestamptz not null default clock_timestamp(),
  last_seen_at timestamptz not null default now(),
  primary key (room_id, user_id)
);

-- One captain per team.
create unique index room_members_one_captain_idx on public.room_members (room_id, team) where is_captain;
create index room_members_user_idx on public.room_members (user_id);

alter table public.rooms        enable row level security;
alter table public.room_members enable row level security;

comment on table public.rooms is 'Online rooms. App access only through the room RPCs.';
comment on table public.room_members is 'Players of an online room: team, captain, last heartbeat.';

-- -----------------------------------------------------------------------------
-- Internal helpers
-- -----------------------------------------------------------------------------
create or replace function private.seconds_setting(p_key text)
returns interval
language sql
stable
security definer
set search_path = ''
as $$
  select make_interval(secs => (private.setting(p_key))::integer);
$$;

-- The caller's open room, locked; fails with room_not_found otherwise.
create or replace function private.lock_room(p_room_id uuid, p_uid uuid)
returns public.rooms
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_room public.rooms%rowtype;
begin
  select * into v_room from public.rooms r
  where r.id = p_room_id and r.status <> 'finished'
  for update;
  if not found or not exists (
       select 1 from public.room_members m where m.room_id = p_room_id and m.user_id = p_uid) then
    perform private.fail('room_not_found');
  end if;
  return v_room;
end;
$$;

-- Each team with players has exactly one captain: the current one if still
-- around, else the oldest connected player, else the oldest player.
create or replace function private.room_fix_captains(p_room_id uuid)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_away    interval := private.seconds_setting('online_reconnect_seconds');
  v_present interval := private.seconds_setting('online_presence_seconds');
  v_team    public.team_side;
  v_next    uuid;
begin
  foreach v_team in array enum_range(null::public.team_side) loop
    -- Keep a captain who is not away for too long.
    continue when exists (
      select 1 from public.room_members m
      where m.room_id = p_room_id and m.team = v_team and m.is_captain
        and m.last_seen_at >= now() - v_away);

    select m.user_id into v_next
    from public.room_members m
    where m.room_id = p_room_id and m.team = v_team
    order by (m.last_seen_at >= now() - v_present) desc, m.joined_at, m.user_id
    limit 1;

    if v_next is null then
      continue;
    end if;
    -- An away captain only hands over to a connected player.
    continue when exists (
      select 1 from public.room_members m
      where m.room_id = p_room_id and m.team = v_team and m.is_captain)
      and not exists (
      select 1 from public.room_members m
      where m.room_id = p_room_id and m.user_id = v_next and m.last_seen_at >= now() - v_present);

    update public.room_members m set is_captain = false
    where m.room_id = p_room_id and m.team = v_team and m.is_captain;
    update public.room_members m set is_captain = true
    where m.room_id = p_room_id and m.user_id = v_next;
  end loop;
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
  perform realtime.send(
    jsonb_build_object('room_id', p_room_id, 'event', p_event),
    'room_changed',
    'room:' || v_code,
    true);
end;
$$;

-- Moves the owner role when the owner has been away too long, and fixes the
-- captains. Returns true when something changed.
create or replace function private.room_maintain(p_room_id uuid)
returns boolean
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_away    interval := private.seconds_setting('online_reconnect_seconds');
  v_present interval := private.seconds_setting('online_presence_seconds');
  v_room    public.rooms%rowtype;
  v_next    uuid;
  v_before  text;
  v_after   text;
begin
  select * into v_room from public.rooms r where r.id = p_room_id;
  select string_agg(m.user_id::text || m.is_captain::text, ',' order by m.user_id) into v_before
  from public.room_members m where m.room_id = p_room_id;

  if not exists (
       select 1 from public.room_members m
       where m.room_id = p_room_id and m.user_id = v_room.owner_id
         and m.last_seen_at >= now() - v_away) then
    select m.user_id into v_next
    from public.room_members m
    where m.room_id = p_room_id and m.user_id <> v_room.owner_id
      and m.last_seen_at >= now() - v_present
    order by m.joined_at, m.user_id
    limit 1;
    if v_next is not null then
      update public.rooms r set owner_id = v_next where r.id = p_room_id;
    end if;
  end if;

  perform private.room_fix_captains(p_room_id);

  select string_agg(m.user_id::text || m.is_captain::text, ',' order by m.user_id) into v_after
  from public.room_members m where m.room_id = p_room_id;
  return v_next is not null or v_before is distinct from v_after;
end;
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
    'reveal_seconds', r.reveal_seconds,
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
               'is_captain', m.is_captain,
               'is_owner',   m.user_id = r.owner_id,
               'connected',  m.last_seen_at >= now() - private.seconds_setting('online_presence_seconds'),
               'joined_at',  m.joined_at
             ) order by m.joined_at, m.user_id)
      from public.room_members m
      join public.profiles p on p.id = m.user_id
      where m.room_id = r.id
    ), '[]'::jsonb)
  )
  from public.rooms r
  where r.id = p_room_id;
$$;

create or replace function private.room_team_count(p_room_id uuid, p_team public.team_side)
returns integer
language sql
stable
security definer
set search_path = ''
as $$
  select count(*)::integer from public.room_members m where m.room_id = p_room_id and m.team = p_team;
$$;

-- Realtime: may the caller use channel `topic`? (members of an open room)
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
      and r.status <> 'finished'
      and m.user_id = (select auth.uid()));
$$;

grant execute on function private.is_room_topic_member(text) to authenticated;

-- -----------------------------------------------------------------------------
-- create_room: the owner's game setup, checked now; charged on start_room.
-- -----------------------------------------------------------------------------
create or replace function public.create_room(
  p_category_ids  uuid[],
  p_name          text,
  p_team1_name    text,
  p_team2_name    text,
  p_team1_helpers text[],
  p_team2_helpers text[],
  p_team          public.team_side
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_uid           uuid := private.require_user();
  v_cats_per_game integer := (private.setting('categories_per_game'))::integer;
  v_room_id       uuid;
  v_code          text;
begin
  if p_category_ids is null
     or coalesce(array_length(p_category_ids, 1), 0) <> v_cats_per_game
     or (select count(distinct x) from unnest(p_category_ids) x) <> v_cats_per_game
     or (select count(*) from public.categories c
         where c.id = any (p_category_ids) and c.is_active) <> v_cats_per_game then
    perform private.fail('invalid_categories');
  end if;
  if char_length(btrim(coalesce(p_name, ''))) not between 1 and 60 then
    perform private.fail('invalid_game_name');
  end if;
  if char_length(btrim(coalesce(p_team1_name, ''))) not between 1 and 40
     or char_length(btrim(coalesce(p_team2_name, ''))) not between 1 and 40 then
    perform private.fail('invalid_team_name');
  end if;
  perform private.validate_helper_picks(p_team1_helpers);
  perform private.validate_helper_picks(p_team2_helpers);
  if p_team is null then
    perform private.fail('invalid_argument', 'p_team is required');
  end if;

  -- Fail early when "Start" could not be paid (a free game or a paid one).
  if private.free_claims_count(v_uid) >= (private.setting('free_games_per_account'))::integer
     and private.balance_of(v_uid) < 1 then
    perform private.fail('insufficient_balance');
  end if;

  -- Close rooms that were never started, so their codes are free again.
  update public.rooms r
  set status = 'finished', finished_at = now()
  where r.status = 'lobby'
    and r.created_at < now() - make_interval(hours => (private.setting('online_lobby_hours'))::integer);

  for i in 1 .. 50 loop
    v_code := 'HT-' || (1000 + floor(random() * 9000))::integer::text;
    begin
      insert into public.rooms (
        code, owner_id, created_by, reveal_seconds, name, team1_name, team2_name,
        category_ids, team1_helpers, team2_helpers)
      values (
        v_code, v_uid, v_uid, (private.setting('online_reveal_seconds'))::integer,
        btrim(p_name), btrim(p_team1_name), btrim(p_team2_name),
        p_category_ids, p_team1_helpers, p_team2_helpers)
      returning id into v_room_id;
      exit;
    exception when unique_violation then
      v_room_id := null;
    end;
  end loop;

  if v_room_id is null then
    perform private.fail('room_code_unavailable');
  end if;

  insert into public.room_members (room_id, user_id, team, is_captain)
  values (v_room_id, v_uid, p_team, true);

  return private.room_state(v_room_id, v_uid);
end;
$$;

-- -----------------------------------------------------------------------------
-- join_room: by code. Already a member = come back (team unchanged).
-- -----------------------------------------------------------------------------
create or replace function public.join_room(p_code text, p_team public.team_side)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_uid  uuid := private.require_user();
  v_room public.rooms%rowtype;
begin
  select * into v_room from public.rooms r
  -- "HT-4821", "ht-4821" or just "4821".
  where r.code = regexp_replace(upper(btrim(coalesce(p_code, ''))), '^([0-9]{4})$', 'HT-\1')
    and r.status <> 'finished'
  for update;
  if not found then
    perform private.fail('room_not_found');
  end if;

  if exists (select 1 from public.room_members m where m.room_id = v_room.id and m.user_id = v_uid) then
    update public.room_members m set last_seen_at = now()
    where m.room_id = v_room.id and m.user_id = v_uid;
  else
    if p_team is null then
      perform private.fail('invalid_argument', 'p_team is required');
    end if;
    if (select count(*) from public.room_members m where m.room_id = v_room.id)
       >= (private.setting('online_max_players'))::integer then
      perform private.fail('room_full');
    end if;
    if private.room_team_count(v_room.id, p_team) >= (private.setting('online_team_max_players'))::integer then
      perform private.fail('team_full');
    end if;
    insert into public.room_members (room_id, user_id, team) values (v_room.id, v_uid, p_team);
  end if;

  perform private.room_maintain(v_room.id);
  perform private.room_notify(v_room.id, 'joined');
  return private.room_state(v_room.id, v_uid);
end;
$$;

-- -----------------------------------------------------------------------------
-- room_heartbeat: "I'm here" (about every 10 s) + the room state.
-- Also hands the owner / captain role over when needed.
-- -----------------------------------------------------------------------------
create or replace function public.room_heartbeat(p_room_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_uid       uuid := private.require_user();
  v_present   interval := private.seconds_setting('online_presence_seconds');
  v_was_away  boolean;
begin
  perform private.lock_room(p_room_id, v_uid);
  select m.last_seen_at < now() - v_present into v_was_away
  from public.room_members m where m.room_id = p_room_id and m.user_id = v_uid;

  update public.room_members m set last_seen_at = now()
  where m.room_id = p_room_id and m.user_id = v_uid;

  if private.room_maintain(p_room_id) or v_was_away then
    perform private.room_notify(p_room_id, 'members');
  end if;
  return private.room_state(p_room_id, v_uid);
end;
$$;

-- get_room: the room state, read only.
create or replace function public.get_room(p_room_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_uid uuid := private.require_user();
begin
  if not exists (
       select 1 from public.rooms r
       join public.room_members m on m.room_id = r.id and m.user_id = v_uid
       where r.id = p_room_id) then
    perform private.fail('room_not_found');
  end if;
  return private.room_state(p_room_id, v_uid);
end;
$$;

-- -----------------------------------------------------------------------------
-- set_member_team: a player moves themselves (lobby only); the owner moves
-- anyone at any time.
-- -----------------------------------------------------------------------------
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
  if v_uid <> v_room.owner_id and (p_user_id is distinct from v_uid or v_room.status <> 'lobby') then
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
    update public.room_members m set team = p_team, is_captain = false
    where m.room_id = p_room_id and m.user_id = p_user_id;
    perform private.room_fix_captains(p_room_id);
    perform private.room_notify(p_room_id, 'members');
  end if;
  return private.room_state(p_room_id, v_uid);
end;
$$;

-- set_captain: owner only; the player becomes their team's captain.
create or replace function public.set_captain(p_room_id uuid, p_user_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_uid  uuid := private.require_user();
  v_room public.rooms%rowtype := private.lock_room(p_room_id, v_uid);
  v_team public.team_side;
begin
  if v_uid <> v_room.owner_id then
    perform private.fail('forbidden');
  end if;
  select m.team into v_team from public.room_members m
  where m.room_id = p_room_id and m.user_id = p_user_id;
  if not found then
    perform private.fail('room_not_found');
  end if;

  update public.room_members m set is_captain = false
  where m.room_id = p_room_id and m.team = v_team and m.is_captain;
  update public.room_members m set is_captain = true
  where m.room_id = p_room_id and m.user_id = p_user_id;

  perform private.room_notify(p_room_id, 'members');
  return private.room_state(p_room_id, v_uid);
end;
$$;

-- -----------------------------------------------------------------------------
-- leave_room: the player leaves for good (closing the app is not leaving).
-- The owner role / captaincy moves on; the last one out closes the room.
-- -----------------------------------------------------------------------------
create or replace function public.leave_room(p_room_id uuid)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_uid     uuid := private.require_user();
  v_room    public.rooms%rowtype := private.lock_room(p_room_id, v_uid);
  v_present interval := private.seconds_setting('online_presence_seconds');
  v_next    uuid;
begin
  delete from public.room_members m where m.room_id = p_room_id and m.user_id = v_uid;

  if not exists (select 1 from public.room_members m where m.room_id = p_room_id) then
    update public.rooms r set status = 'finished', finished_at = now() where r.id = p_room_id;
    update public.games g set status = 'finished', finished_at = now()
    where g.id = v_room.game_id and g.status <> 'finished';
    return;
  end if;

  if v_room.owner_id = v_uid then
    select m.user_id into v_next
    from public.room_members m
    where m.room_id = p_room_id
    order by (m.last_seen_at >= now() - v_present) desc, m.joined_at, m.user_id
    limit 1;
    update public.rooms r set owner_id = v_next where r.id = p_room_id;
  end if;

  perform private.room_fix_captains(p_room_id);
  perform private.room_notify(p_room_id, 'members');
end;
$$;

-- -----------------------------------------------------------------------------
-- start_room: owner only, both teams need a player. One normal game is
-- charged from the owner's balance (start_game). The phones get the room
-- state only: questions come one by one in part B, answers on reveal.
-- -----------------------------------------------------------------------------
create or replace function public.start_room(p_room_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_uid     uuid := private.require_user();
  v_room    public.rooms%rowtype := private.lock_room(p_room_id, v_uid);
  v_payload jsonb;
begin
  if v_uid <> v_room.owner_id then
    perform private.fail('forbidden');
  end if;
  if v_room.status <> 'lobby' then
    perform private.fail('room_not_in_lobby');
  end if;
  if private.room_team_count(p_room_id, 'team1') = 0 or private.room_team_count(p_room_id, 'team2') = 0 then
    perform private.fail('room_teams_incomplete');
  end if;

  v_payload := public.start_game(
    v_room.category_ids, v_room.name, v_room.team1_name, v_room.team2_name,
    v_room.team1_helpers, v_room.team2_helpers);

  update public.rooms r
  set status = 'playing', started_at = now(), game_id = (v_payload #>> '{game,id}')::uuid
  where r.id = p_room_id;

  perform private.room_notify(p_room_id, 'started');
  return private.room_state(p_room_id, v_uid);
end;
$$;

-- -----------------------------------------------------------------------------
-- Room games never go to a phone whole (they carry every answer).
-- -----------------------------------------------------------------------------
create or replace function private.is_room_game(p_game_id uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (select 1 from public.rooms r where r.game_id = p_game_id);
$$;

create or replace function public.get_game(p_game_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_uid uuid := private.require_user();
begin
  if not exists (select 1 from public.games g where g.id = p_game_id and g.user_id = v_uid) then
    perform private.fail('game_not_found');
  end if;
  if private.is_room_game(p_game_id) then
    perform private.fail('room_game');
  end if;
  return private.game_payload(p_game_id);
end;
$$;

-- -----------------------------------------------------------------------------
-- Realtime: members listen on `room:<code>` and track presence there.
-- Broadcasts come from the server only (no insert policy for broadcast).
-- -----------------------------------------------------------------------------
create policy "room members receive room events"
  on realtime.messages for select
  to authenticated
  using (realtime.messages.extension in ('broadcast', 'presence')
         and private.is_room_topic_member((select realtime.topic())));

create policy "room members track presence"
  on realtime.messages for insert
  to authenticated
  with check (realtime.messages.extension = 'presence'
              and private.is_room_topic_member((select realtime.topic())));

-- -----------------------------------------------------------------------------
-- Privileges
-- -----------------------------------------------------------------------------
revoke execute on function public.create_room(uuid[], text, text, text, text[], text[], public.team_side) from public, anon;
revoke execute on function public.join_room(text, public.team_side)                     from public, anon;
revoke execute on function public.room_heartbeat(uuid)                                   from public, anon;
revoke execute on function public.get_room(uuid)                                         from public, anon;
revoke execute on function public.set_member_team(uuid, uuid, public.team_side)          from public, anon;
revoke execute on function public.set_captain(uuid, uuid)                                from public, anon;
revoke execute on function public.leave_room(uuid)                                       from public, anon;
revoke execute on function public.start_room(uuid)                                       from public, anon;

grant execute on function public.create_room(uuid[], text, text, text, text[], text[], public.team_side) to authenticated;
grant execute on function public.join_room(text, public.team_side)                     to authenticated;
grant execute on function public.room_heartbeat(uuid)                                   to authenticated;
grant execute on function public.get_room(uuid)                                         to authenticated;
grant execute on function public.set_member_team(uuid, uuid, public.team_side)          to authenticated;
grant execute on function public.set_captain(uuid, uuid)                                to authenticated;
grant execute on function public.leave_room(uuid)                                       to authenticated;
grant execute on function public.start_room(uuid)                                       to authenticated;

-- -----------------------------------------------------------------------------
-- save_game_progress: same as 0010, but refuses room games.
-- -----------------------------------------------------------------------------
create or replace function public.save_game_progress(
  p_game_id            uuid,
  p_team1_score        integer,
  p_team2_score        integer,
  p_turn               public.team_side,
  p_team1_used_helpers text[],
  p_team2_used_helpers text[],
  p_pending_ambush     public.team_side,          -- send null when no ambush is armed
  p_state              jsonb default null,
  p_answers            jsonb default '[]'::jsonb,
  p_finish             boolean default false
)
returns timestamptz
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_uid        uuid := private.require_user();
  v_game       public.games%rowtype;
  v_updated_at timestamptz;
begin
  select * into v_game
  from public.games g
  where g.id = p_game_id and g.user_id = v_uid
  for update;

  if not found then
    perform private.fail('game_not_found');
  end if;
  if v_game.status = 'finished' then
    perform private.fail('game_finished');
  end if;
  if private.is_room_game(p_game_id) then
    perform private.fail('room_game');
  end if;

  if not (private.setting('allow_negative_score'))::boolean
     and (p_team1_score < 0 or p_team2_score < 0) then
    perform private.fail('negative_score_not_allowed');
  end if;

  perform private.validate_helper_usage(p_team1_used_helpers, v_game.team1_helpers, v_game.team1_used_helpers);
  perform private.validate_helper_usage(p_team2_used_helpers, v_game.team2_helpers, v_game.team2_used_helpers);

  if (p_pending_ambush = 'team1' and not ('ambush' = any (p_team1_used_helpers)))
     or (p_pending_ambush = 'team2' and not ('ambush' = any (p_team2_used_helpers))) then
    perform private.fail('invalid_helper_usage', 'pending_ambush needs the ambush helper used by that team');
  end if;

  if p_state is not null and jsonb_typeof(p_state) <> 'object' then
    perform private.fail('invalid_argument', 'p_state must be a JSON object');
  end if;

  if p_answers is null or jsonb_typeof(p_answers) <> 'array' then
    perform private.fail('invalid_answers');
  end if;

  begin
    update public.game_questions gq
    set answered_by = (a.item ->> 'answered_by')::public.answered_by,
        played_at   = case
                        when a.item ->> 'answered_by' is null then null
                        else coalesce(gq.played_at, now())
                      end
    from jsonb_array_elements(p_answers) as a(item)
    where gq.game_id = p_game_id
      and gq.slot = (a.item ->> 'slot')::smallint;
  exception
    when invalid_text_representation or numeric_value_out_of_range then
      perform private.fail('invalid_answers');
  end;

  update public.games g
  set team1_score        = p_team1_score,
      team2_score        = p_team2_score,
      turn               = p_turn,
      team1_used_helpers = p_team1_used_helpers,
      team2_used_helpers = p_team2_used_helpers,
      pending_ambush     = p_pending_ambush,
      state              = coalesce(p_state, g.state),
      status             = case when p_finish then 'finished'::public.game_status else g.status end,
      finished_at        = case when p_finish then now() else g.finished_at end
  where g.id = p_game_id
  returning g.updated_at into v_updated_at;

  return v_updated_at;
end;
$$;

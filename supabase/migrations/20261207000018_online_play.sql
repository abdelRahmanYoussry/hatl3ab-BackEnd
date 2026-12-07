-- =============================================================================
-- 0018 Online rooms, part B: playing (docs/ONLINE_DESIGN.md).
--
-- The server runs the game; phones only show it. Every move is an RPC that
-- checks the rules, then broadcasts `room_changed` on `room:<code>`; phones
-- call get_room_game.
--   * pick_cell (captain of the team whose turn it is): opens a cell, applies
--     an armed ambush, starts the reveal countdown, and records the question
--     as played for the game's payer (0017 rule: played when opened).
--     No new cell while a player is disconnected but still inside
--     `online_reconnect_seconds` (the game "waits" for them).
--   * submit_answer (any player of a team, first send wins): the team's
--     answer (two with twoAnswers), hidden from everyone else until reveal.
--   * Reveal when every team that may answer has sent, or when the countdown
--     runs out (reveal_if_due, called by any phone: no server job needed).
--   * judge (room owner, after reveal): team1 / team2 / nobody, scored exactly
--     like GameEngine.resolveActiveQuestion (bounceBack and ambush rules).
--   * use_room_helper (captain of the team whose turn it is):
--       ambush      on the board, before picking a cell;
--       callFriend  pauses the countdown for call_friend_seconds;
--       twoAnswers  the answering team may send two answers;
--       benchPlayer hides the question from one player of the other team;
--       bounceBack  the other team answers (only before the asking team sent);
--                   a wrong answer costs it the points.
--   * adjust_room_score (owner, +/- score_step) and finish_room (owner).
--
-- New error codes: room_not_playing, room_waiting, question_open,
--   no_open_question, cell_closed, answers_closed, answer_already_sent,
--   not_revealed, invalid_verdict.
-- =============================================================================

-- -----------------------------------------------------------------------------
-- Tables (RLS on, no policies: RPCs only)
-- -----------------------------------------------------------------------------
create table public.room_questions (
  room_id           uuid not null references public.rooms (id) on delete cascade,
  slot              smallint not null check (slot >= 0),
  asking_team       public.team_side not null,
  answering_team    public.team_side not null,
  ambush_by         public.team_side,
  bounced_back      boolean not null default false,
  two_answers_team  public.team_side,
  benched_user_id   uuid references public.profiles (id) on delete set null,
  opened_at         timestamptz not null default now(),
  reveal_due_at     timestamptz not null,
  call_friend_until timestamptz,
  revealed_at       timestamptz,
  judged_at         timestamptz,
  answered_by       public.answered_by,
  primary key (room_id, slot),
  constraint room_questions_judged_after_reveal check (judged_at is null or revealed_at is not null),
  constraint room_questions_judged_has_verdict check ((judged_at is null) = (answered_by is null))
);

-- At most one open (not judged) question per room.
create unique index room_questions_one_open_idx on public.room_questions (room_id) where judged_at is null;

create table public.room_answers (
  room_id      uuid not null,
  slot         smallint not null,
  team         public.team_side not null,
  answers      text[] not null check (cardinality(answers) between 1 and 2),
  submitted_by uuid references public.profiles (id) on delete set null,
  submitted_at timestamptz not null default now(),
  primary key (room_id, slot, team),
  foreign key (room_id, slot) references public.room_questions (room_id, slot) on delete cascade
);

alter table public.room_questions enable row level security;
alter table public.room_answers   enable row level security;

comment on table public.room_questions is 'Online: one row per opened cell of a room game (timers, helpers, verdict).';
comment on table public.room_answers is 'Online: each team''s typed answer per cell. Hidden until reveal; RPCs only.';

-- -----------------------------------------------------------------------------
-- Internal helpers
-- -----------------------------------------------------------------------------

-- The caller's room while it is playing, locked.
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
  return v_room;
end;
$$;

-- Players who dropped but are still inside the reconnect window.
create or replace function private.room_waiting_for(p_room_id uuid)
returns uuid[]
language sql
stable
security definer
set search_path = ''
as $$
  select coalesce(array_agg(m.user_id order by m.joined_at), '{}')
  from public.room_members m
  where m.room_id = p_room_id
    and m.last_seen_at <  now() - private.seconds_setting('online_presence_seconds')
    and m.last_seen_at >= now() - private.seconds_setting('online_reconnect_seconds');
$$;

-- Fails unless the caller is the captain of the team whose turn it is.
create or replace function private.require_turn_captain(p_room_id uuid, p_uid uuid, p_turn public.team_side)
returns void
language plpgsql
security definer
set search_path = ''
as $$
begin
  if not exists (
       select 1 from public.room_members m
       where m.room_id = p_room_id and m.user_id = p_uid and m.team = p_turn and m.is_captain) then
    perform private.fail('forbidden');
  end if;
end;
$$;

-- Reveals the open question when every team that may answer has sent, or
-- when its countdown is over. Returns true when it revealed now.
create or replace function private.room_maybe_reveal(p_room_id uuid)
returns boolean
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_q      public.room_questions%rowtype;
  v_needed integer;
  v_sent   integer;
begin
  select * into v_q from public.room_questions q
  where q.room_id = p_room_id and q.judged_at is null
  for update;
  if not found or v_q.revealed_at is not null then
    return false;
  end if;

  v_needed := case when v_q.bounced_back then 1 else 2 end;
  select count(*) into v_sent from public.room_answers a
  where a.room_id = p_room_id and a.slot = v_q.slot
    and (not v_q.bounced_back or a.team = v_q.answering_team);

  if v_sent < v_needed and now() < v_q.reveal_due_at then
    return false;
  end if;

  update public.room_questions q set revealed_at = now()
  where q.room_id = p_room_id and q.slot = v_q.slot;
  return true;
end;
$$;

-- What a room member sees of the game. The question of the open cell is left
-- out for a benched viewer; answers (the right one and the teams') only after
-- the reveal; before it, a team sees its own answer and whether the other sent.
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
  v_team   public.team_side;
  v_q      public.room_questions%rowtype;
  v_cell   record;
  v_active jsonb;
begin
  select * into v_room from public.rooms r where r.id = p_room_id;
  select * into v_game from public.games g where g.id = v_room.game_id;
  select m.team into v_team from public.room_members m where m.room_id = p_room_id and m.user_id = p_viewer;

  select * into v_q from public.room_questions q
  where q.room_id = p_room_id and q.judged_at is null;

  if found then
    select gq.category_id, gq.value, q.question_text, q.question_media_type, q.question_media_path,
           q.answer_text, q.answer_media_type, q.answer_media_path
    into v_cell
    from public.game_questions gq
    join public.questions q on q.id = gq.question_id
    where gq.game_id = v_game.id and gq.slot = v_q.slot;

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
      'reveal_due_at',     v_q.reveal_due_at,
      'call_friend_until', v_q.call_friend_until,
      'revealed_at',       v_q.revealed_at,
      'is_benched',        v_q.benched_user_id is not distinct from p_viewer,
      'question', case when v_q.benched_user_id is distinct from p_viewer then jsonb_build_object(
                    'question_text',       v_cell.question_text,
                    'question_media_type', v_cell.question_media_type,
                    'question_media_path', v_cell.question_media_path) end,
      'sent', jsonb_build_object(
                'team1', exists (select 1 from public.room_answers a
                                 where a.room_id = p_room_id and a.slot = v_q.slot and a.team = 'team1'),
                'team2', exists (select 1 from public.room_answers a
                                 where a.room_id = p_room_id and a.slot = v_q.slot and a.team = 'team2')),
      'my_answers', (select to_jsonb(a.answers) from public.room_answers a
                     where a.room_id = p_room_id and a.slot = v_q.slot and a.team = v_team),
      'reveal', case when v_q.revealed_at is not null then jsonb_build_object(
                  'answer_text',       v_cell.answer_text,
                  'answer_media_type', v_cell.answer_media_type,
                  'answer_media_path', v_cell.answer_media_path,
                  'team1_answers', (select to_jsonb(a.answers) from public.room_answers a
                                    where a.room_id = p_room_id and a.slot = v_q.slot and a.team = 'team1'),
                  'team2_answers', (select to_jsonb(a.answers) from public.room_answers a
                                    where a.room_id = p_room_id and a.slot = v_q.slot and a.team = 'team2')) end
    );
  end if;

  return jsonb_build_object(
    'server_now',  now(),
    'room',        private.room_state(p_room_id, p_viewer),
    'waiting_for', to_jsonb(private.room_waiting_for(p_room_id)),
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
               'position',   gc.position,
               'id',         c.id,
               'name_ar',    c.name_ar,
               'name_en',    c.name_en,
               'image_path', c.image_path,
               'mode',       c.mode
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

-- Ends the room and its game.
create or replace function private.room_finish(p_room_id uuid)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_game_id uuid;
begin
  update public.rooms r set status = 'finished', finished_at = now()
  where r.id = p_room_id and r.status <> 'finished'
  returning r.game_id into v_game_id;
  update public.games g set status = 'finished', finished_at = now(), pending_ambush = null
  where g.id = v_game_id and g.status <> 'finished';
end;
$$;

-- Adds score deltas, honouring allow_negative_score like GameEngine.
create or replace function private.room_add_scores(p_game_id uuid, p_team1_delta integer, p_team2_delta integer)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_negative boolean := (private.setting('allow_negative_score'))::boolean;
begin
  update public.games g
  set team1_score = case when not v_negative and g.team1_score + p_team1_delta < 0 then 0
                         else g.team1_score + p_team1_delta end,
      team2_score = case when not v_negative and g.team2_score + p_team2_delta < 0 then 0
                         else g.team2_score + p_team2_delta end
  where g.id = p_game_id;
end;
$$;

-- -----------------------------------------------------------------------------
-- get_room_game: the game as this member sees it (also after it finished).
-- -----------------------------------------------------------------------------
create or replace function public.get_room_game(p_room_id uuid)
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
       where r.id = p_room_id and r.game_id is not null) then
    perform private.fail('room_not_found');
  end if;
  return private.room_game_state(p_room_id, v_uid);
end;
$$;

-- -----------------------------------------------------------------------------
-- pick_cell
-- -----------------------------------------------------------------------------
create or replace function public.pick_cell(p_room_id uuid, p_slot integer)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_uid    uuid := private.require_user();
  v_room   public.rooms%rowtype := private.lock_playing_room(p_room_id, v_uid);
  v_game   public.games%rowtype;
  v_ambush public.team_side;
begin
  select * into v_game from public.games g where g.id = v_room.game_id for update;
  perform private.require_turn_captain(p_room_id, v_uid, v_game.turn);

  if exists (select 1 from public.room_questions q where q.room_id = p_room_id and q.judged_at is null) then
    perform private.fail('question_open');
  end if;
  if not exists (select 1 from public.game_questions gq where gq.game_id = v_game.id and gq.slot = p_slot) then
    perform private.fail('invalid_argument', 'unknown slot');
  end if;
  if exists (select 1 from public.game_questions gq
             where gq.game_id = v_game.id and gq.slot = p_slot and gq.answered_by is not null) then
    perform private.fail('cell_closed');
  end if;
  if cardinality(private.room_waiting_for(p_room_id)) > 0 then
    perform private.fail('room_waiting');
  end if;

  v_ambush := case when v_game.pending_ambush = v_game.turn then v_game.turn end;

  insert into public.room_questions (room_id, slot, asking_team, answering_team, ambush_by, reveal_due_at)
  values (p_room_id, p_slot, v_game.turn, v_game.turn, v_ambush,
          now() + make_interval(secs => v_room.reveal_seconds));

  if v_ambush is not null then
    update public.games g set pending_ambush = null where g.id = v_game.id;
  end if;

  -- Opened = played (0017), for the player who paid for the game.
  update public.game_questions gq set played_at = coalesce(gq.played_at, now())
  where gq.game_id = v_game.id and gq.slot = p_slot;

  if not v_game.is_free then
    insert into public.user_question_history (user_id, question_id, game_id, played_at)
    select v_game.user_id, gq.question_id, v_game.id, gq.played_at
    from public.game_questions gq
    where gq.game_id = v_game.id and gq.slot = p_slot
    on conflict (user_id, question_id)
    do update set game_id = excluded.game_id, played_at = excluded.played_at
    where public.user_question_history.played_at < excluded.played_at;
  end if;

  perform private.room_notify(p_room_id, 'question');
  return private.room_game_state(p_room_id, v_uid);
end;
$$;

-- -----------------------------------------------------------------------------
-- use_room_helper
-- -----------------------------------------------------------------------------
create or replace function public.use_room_helper(p_room_id uuid, p_helper text, p_target_user uuid default null)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_uid    uuid := private.require_user();
  v_room   public.rooms%rowtype := private.lock_playing_room(p_room_id, v_uid);
  v_game   public.games%rowtype;
  v_q      public.room_questions%rowtype;
  v_picked text[];
  v_used   text[];
  v_secs   integer;
begin
  select * into v_game from public.games g where g.id = v_room.game_id for update;
  perform private.require_turn_captain(p_room_id, v_uid, v_game.turn);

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

  if p_helper = 'ambush' then
    -- On the board, before a cell is picked.
    if found then
      perform private.fail('question_open');
    end if;
    update public.games g
    set pending_ambush = v_game.turn,
        team1_used_helpers = case when v_game.turn = 'team1' then v_used || p_helper else g.team1_used_helpers end,
        team2_used_helpers = case when v_game.turn = 'team2' then v_used || p_helper else g.team2_used_helpers end
    where g.id = v_game.id;
  else
    if not found then
      perform private.fail('no_open_question');
    end if;
    if v_q.revealed_at is not null then
      perform private.fail('answers_closed');
    end if;

    case p_helper
      when 'callFriend' then
        v_secs := (private.setting('call_friend_seconds'))::integer;
        update public.room_questions q
        set call_friend_until = now() + make_interval(secs => v_secs),
            reveal_due_at     = q.reveal_due_at + make_interval(secs => v_secs)
        where q.room_id = p_room_id and q.slot = v_q.slot;

      when 'twoAnswers' then
        if exists (select 1 from public.room_answers a
                   where a.room_id = p_room_id and a.slot = v_q.slot and a.team = v_q.answering_team) then
          perform private.fail('answer_already_sent');
        end if;
        update public.room_questions q set two_answers_team = v_q.answering_team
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
        -- Only before the asking team sent its answer.
        if v_q.bounced_back or exists (
             select 1 from public.room_answers a
             where a.room_id = p_room_id and a.slot = v_q.slot and a.team = v_q.asking_team) then
          perform private.fail('answer_already_sent');
        end if;
        update public.room_questions q
        set answering_team = (case when v_q.asking_team = 'team1' then 'team2' else 'team1' end)::public.team_side,
            bounced_back   = true
        where q.room_id = p_room_id and q.slot = v_q.slot;

      else
        perform private.fail('invalid_helper_usage');
    end case;

    update public.games g
    set team1_used_helpers = case when v_game.turn = 'team1' then v_used || p_helper else g.team1_used_helpers end,
        team2_used_helpers = case when v_game.turn = 'team2' then v_used || p_helper else g.team2_used_helpers end
    where g.id = v_game.id;

    -- bounceBack may leave only the other team's answer to wait for.
    perform private.room_maybe_reveal(p_room_id);
  end if;

  perform private.room_notify(p_room_id, 'helper');
  return private.room_game_state(p_room_id, v_uid);
end;
$$;

-- -----------------------------------------------------------------------------
-- submit_answer: any player of the team; the first send is final.
-- -----------------------------------------------------------------------------
create or replace function public.submit_answer(p_room_id uuid, p_answers text[])
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_uid     uuid := private.require_user();
  v_room    public.rooms%rowtype := private.lock_playing_room(p_room_id, v_uid);
  v_team    public.team_side;
  v_q       public.room_questions%rowtype;
  v_answers text[];
begin
  select m.team into v_team from public.room_members m where m.room_id = p_room_id and m.user_id = v_uid;

  select * into v_q from public.room_questions q
  where q.room_id = p_room_id and q.judged_at is null
  for update;
  if not found then
    perform private.fail('no_open_question');
  end if;

  -- A late send may find the countdown already over (the phone then calls
  -- reveal_if_due).
  if v_q.revealed_at is not null or now() >= v_q.reveal_due_at then
    perform private.fail('answers_closed');
  end if;
  if v_q.benched_user_id = v_uid or (v_q.bounced_back and v_team <> v_q.answering_team) then
    perform private.fail('answers_closed');
  end if;

  v_answers := array(select btrim(x) from unnest(coalesce(p_answers, '{}')) x);
  if cardinality(v_answers) < 1
     or cardinality(v_answers) > (case when v_q.two_answers_team = v_team then 2 else 1 end)
     or exists (select 1 from unnest(v_answers) x where char_length(coalesce(x, '')) not between 1 and 200) then
    perform private.fail('invalid_answers');
  end if;

  begin
    insert into public.room_answers (room_id, slot, team, answers, submitted_by)
    values (p_room_id, v_q.slot, v_team, v_answers, v_uid);
  exception when unique_violation then
    perform private.fail('answer_already_sent');
  end;

  if private.room_maybe_reveal(p_room_id) then
    perform private.room_notify(p_room_id, 'revealed');
  else
    perform private.room_notify(p_room_id, 'answered');
  end if;
  return private.room_game_state(p_room_id, v_uid);
end;
$$;

-- -----------------------------------------------------------------------------
-- reveal_if_due: any member, e.g. when the phone's countdown hits zero.
-- -----------------------------------------------------------------------------
create or replace function public.reveal_if_due(p_room_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_uid  uuid := private.require_user();
  v_room public.rooms%rowtype := private.lock_playing_room(p_room_id, v_uid);
begin
  if private.room_maybe_reveal(p_room_id) then
    perform private.room_notify(p_room_id, 'revealed');
  end if;
  return private.room_game_state(p_room_id, v_uid);
end;
$$;

-- -----------------------------------------------------------------------------
-- judge: the room owner's verdict after the reveal (GameEngine rules).
-- -----------------------------------------------------------------------------
create or replace function public.judge(p_room_id uuid, p_answered_by public.answered_by)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_uid     uuid := private.require_user();
  v_room    public.rooms%rowtype := private.lock_playing_room(p_room_id, v_uid);
  v_game    public.games%rowtype;
  v_q       public.room_questions%rowtype;
  v_value   integer;
  v_d1      integer := 0;
  v_d2      integer := 0;
  v_awarded public.team_side;
begin
  if v_uid <> v_room.owner_id then
    perform private.fail('forbidden');
  end if;
  if p_answered_by is null then
    perform private.fail('invalid_verdict');
  end if;

  select * into v_game from public.games g where g.id = v_room.game_id for update;
  select * into v_q from public.room_questions q
  where q.room_id = p_room_id and q.judged_at is null
  for update;
  if not found then
    perform private.fail('no_open_question');
  end if;
  if v_q.revealed_at is null then
    perform private.fail('not_revealed');
  end if;

  select gq.value into v_value from public.game_questions gq
  where gq.game_id = v_game.id and gq.slot = v_q.slot;

  if v_q.bounced_back then
    -- Only the bounced-to team can win; "nobody" makes it lose the points.
    if p_answered_by = 'nobody' then
      if v_q.answering_team = 'team1' then v_d1 := -v_value; else v_d2 := -v_value; end if;
    elsif p_answered_by::text = v_q.answering_team::text then
      v_awarded := v_q.answering_team;
    else
      perform private.fail('invalid_verdict');
    end if;
  elsif p_answered_by <> 'nobody' then
    v_awarded := p_answered_by::text::public.team_side;
  end if;

  if v_awarded = 'team1' then v_d1 := v_d1 + v_value; end if;
  if v_awarded = 'team2' then v_d2 := v_d2 + v_value; end if;

  -- Ambush: if the ambushing team gets the points, the other team loses them.
  if v_q.ambush_by is not null and v_awarded = v_q.ambush_by then
    if v_q.ambush_by = 'team1' then v_d2 := v_d2 - v_value; else v_d1 := v_d1 - v_value; end if;
  end if;

  perform private.room_add_scores(v_game.id, v_d1, v_d2);

  update public.room_questions q set answered_by = p_answered_by, judged_at = now()
  where q.room_id = p_room_id and q.slot = v_q.slot;
  update public.game_questions gq set answered_by = p_answered_by
  where gq.game_id = v_game.id and gq.slot = v_q.slot;
  update public.games g
  set turn = (case when g.turn = 'team1' then 'team2' else 'team1' end)::public.team_side
  where g.id = v_game.id;

  if not exists (select 1 from public.game_questions gq
                 where gq.game_id = v_game.id and gq.answered_by is null) then
    perform private.room_finish(p_room_id);
    perform private.room_notify(p_room_id, 'finished');
  else
    perform private.room_notify(p_room_id, 'judged');
  end if;
  return private.room_game_state(p_room_id, v_uid);
end;
$$;

-- -----------------------------------------------------------------------------
-- adjust_room_score: owner, steps * score_step (+/- buttons).
-- -----------------------------------------------------------------------------
create or replace function public.adjust_room_score(p_room_id uuid, p_team public.team_side, p_steps integer)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_uid   uuid := private.require_user();
  v_room  public.rooms%rowtype := private.lock_playing_room(p_room_id, v_uid);
  v_delta integer;
begin
  if v_uid <> v_room.owner_id then
    perform private.fail('forbidden');
  end if;
  if p_team is null or p_steps is null or p_steps = 0 or abs(p_steps) > 100 then
    perform private.fail('invalid_argument', 'p_team and a non-zero p_steps are required');
  end if;

  v_delta := p_steps * (private.setting('score_step'))::integer;
  perform private.room_add_scores(v_room.game_id,
    case when p_team = 'team1' then v_delta else 0 end,
    case when p_team = 'team2' then v_delta else 0 end);

  perform private.room_notify(p_room_id, 'score');
  return private.room_game_state(p_room_id, v_uid);
end;
$$;

-- -----------------------------------------------------------------------------
-- finish_room: the owner's "End" button.
-- -----------------------------------------------------------------------------
create or replace function public.finish_room(p_room_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_uid  uuid := private.require_user();
  v_room public.rooms%rowtype := private.lock_playing_room(p_room_id, v_uid);
begin
  if v_uid <> v_room.owner_id then
    perform private.fail('forbidden');
  end if;
  perform private.room_notify(p_room_id, 'finished');
  perform private.room_finish(p_room_id);
  return private.room_game_state(p_room_id, v_uid);
end;
$$;

-- -----------------------------------------------------------------------------
-- Media: room members may sign the media of their room's opened questions
-- (question media unless benched; answer media after the reveal).
-- -----------------------------------------------------------------------------
create or replace function private.can_read_question_media(p_object_name text)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select private.is_admin()
      or exists (
           -- preview questions: everyone
           select 1
           from public.questions q
           where q.kind = 'preview' and q.is_active
             and (q.question_media_path = p_object_name or q.answer_media_path = p_object_name))
      or exists (
           -- questions inside one of my games
           select 1
           from public.games g
           join public.game_questions gq on gq.game_id = g.id
           join public.questions q on q.id = gq.question_id
           where g.user_id = (select auth.uid())
             and not exists (select 1 from public.rooms r where r.game_id = g.id)
             and (q.question_media_path = p_object_name or q.answer_media_path = p_object_name))
      or exists (
           -- opened questions of a room I play in
           select 1
           from public.room_members m
           join public.rooms r on r.id = m.room_id
           join public.room_questions rq on rq.room_id = r.id
           join public.game_questions gq on gq.game_id = r.game_id and gq.slot = rq.slot
           join public.questions q on q.id = gq.question_id
           where m.user_id = (select auth.uid())
             and ((q.question_media_path = p_object_name
                   and rq.benched_user_id is distinct from m.user_id)
               or (q.answer_media_path = p_object_name and rq.revealed_at is not null)));
$$;

-- -----------------------------------------------------------------------------
-- Privileges
-- -----------------------------------------------------------------------------
revoke execute on function private.lock_playing_room(uuid, uuid)                    from public, anon, authenticated;
revoke execute on function private.room_waiting_for(uuid)                           from public, anon, authenticated;
revoke execute on function private.require_turn_captain(uuid, uuid, public.team_side) from public, anon, authenticated;
revoke execute on function private.room_maybe_reveal(uuid)                          from public, anon, authenticated;
revoke execute on function private.room_game_state(uuid, uuid)                      from public, anon, authenticated;
revoke execute on function private.room_finish(uuid)                                from public, anon, authenticated;
revoke execute on function private.room_add_scores(uuid, integer, integer)          from public, anon, authenticated;

revoke execute on function public.get_room_game(uuid)                               from public, anon;
revoke execute on function public.pick_cell(uuid, integer)                          from public, anon;
revoke execute on function public.use_room_helper(uuid, text, uuid)                 from public, anon;
revoke execute on function public.submit_answer(uuid, text[])                       from public, anon;
revoke execute on function public.reveal_if_due(uuid)                               from public, anon;
revoke execute on function public.judge(uuid, public.answered_by)                   from public, anon;
revoke execute on function public.adjust_room_score(uuid, public.team_side, integer) from public, anon;
revoke execute on function public.finish_room(uuid)                                 from public, anon;

grant execute on function public.get_room_game(uuid)                               to authenticated;
grant execute on function public.pick_cell(uuid, integer)                          to authenticated;
grant execute on function public.use_room_helper(uuid, text, uuid)                 to authenticated;
grant execute on function public.submit_answer(uuid, text[])                       to authenticated;
grant execute on function public.reveal_if_due(uuid)                               to authenticated;
grant execute on function public.judge(uuid, public.answered_by)                   to authenticated;
grant execute on function public.adjust_room_score(uuid, public.team_side, integer) to authenticated;
grant execute on function public.finish_room(uuid)                                 to authenticated;

-- =============================================================================
-- 0010 Spec v0.3 alignment (review of 2026-11-30):
--   * Helpers are stored in clear columns and validated by the server:
--     each team picks exactly `helpers_per_team` distinct helpers from
--     `available_helpers`; a team can only use helpers it picked, each once,
--     and a used helper stays used.
--   * The armed ambush is stored in `pending_ambush` (which team armed it).
--   * "Play again" (p_replay_of) is always a paid game.
--   * The first turn comes from app_settings.starting_team.
-- =============================================================================

alter table public.games
  add column team1_helpers      text[] not null default '{}',
  add column team2_helpers      text[] not null default '{}',
  add column team1_used_helpers text[] not null default '{}',
  add column team2_used_helpers text[] not null default '{}',
  -- Team that armed an ambush for its next question; null when none.
  add column pending_ambush     public.team_side;

alter table public.games
  add constraint games_team1_used_subset check (team1_used_helpers <@ team1_helpers),
  add constraint games_team2_used_subset check (team2_used_helpers <@ team2_helpers),
  add constraint games_pending_ambush_used check (
    pending_ambush is null
    or (pending_ambush = 'team1' and 'ambush' = any (team1_used_helpers))
    or (pending_ambush = 'team2' and 'ambush' = any (team2_used_helpers)));

comment on column public.games.team1_helpers is 'Helper ids team 1 picked before the game.';
comment on column public.games.team1_used_helpers is 'Helper ids team 1 has used (each once).';
comment on column public.games.pending_ambush is 'Team whose ambush is armed for its next question.';

-- -----------------------------------------------------------------------------
-- Validation helpers
-- -----------------------------------------------------------------------------
create or replace function private.validate_helper_picks(p_helpers text[])
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_needed integer := (private.setting('helpers_per_team'))::integer;
begin
  if p_helpers is null
     or cardinality(p_helpers) <> v_needed
     or (select count(distinct h) from unnest(p_helpers) h) <> v_needed
     or exists (
          select 1 from unnest(p_helpers) h
          where h is null
             or not (private.setting('available_helpers') ? h)) then
    perform private.fail('invalid_helpers');
  end if;
end;
$$;

create or replace function private.validate_helper_usage(
  p_used     text[],
  p_picked   text[],
  p_previous text[]
)
returns void
language plpgsql
set search_path = ''
as $$
begin
  if p_used is null
     or cardinality(p_used) <> (select count(distinct h) from unnest(p_used) h)  -- each once
     or not (p_used <@ p_picked)                                                 -- only own picks
     or not (p_previous <@ p_used) then                                          -- used stays used
    perform private.fail('invalid_helper_usage');
  end if;
end;
$$;

-- -----------------------------------------------------------------------------
-- start_game: now takes each team's helper picks.
-- -----------------------------------------------------------------------------
drop function public.start_game(uuid[], text, text, text, jsonb, uuid);

create function public.start_game(
  p_category_ids  uuid[],
  p_name          text,
  p_team1_name    text,
  p_team2_name    text,
  p_team1_helpers text[],
  p_team2_helpers text[],
  p_state         jsonb default '{}'::jsonb,
  p_replay_of     uuid  default null
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_uid            uuid := private.require_user();
  v_cats_per_game  integer := (private.setting('categories_per_game'))::integer;
  v_values         integer[] := private.int_array_setting('point_values');
  v_per_value      integer := (private.setting('questions_per_value'))::integer;
  v_free_allowed   integer := (private.setting('free_games_per_account'))::integer;
  v_policy         text := private.setting('exhausted_category_policy') #>> '{}';
  v_starting_team  public.team_side := (private.setting('starting_team') #>> '{}')::public.team_side;
  v_cells_per_cat  integer;
  v_is_free        boolean;
  v_game_id        uuid;
  v_cat            record;
  v_value          integer;
  v_ids            uuid[];
  v_missing        integer;
begin
  v_cells_per_cat := array_length(v_values, 1) * v_per_value;

  -- Serialize start_game per user (prevents double-spending one balance).
  perform pg_advisory_xact_lock(hashtextextended(v_uid::text, 0));

  -- ---- validate input -------------------------------------------------------
  if p_category_ids is null
     or coalesce(array_length(p_category_ids, 1), 0) <> v_cats_per_game
     or (select count(distinct x) from unnest(p_category_ids) x) <> v_cats_per_game
     or (select count(*) from public.categories c
         where c.id = any (p_category_ids) and c.is_active) <> v_cats_per_game then
    perform private.fail('invalid_categories');
  end if;

  -- Game name and team names are required.
  if char_length(btrim(coalesce(p_name, ''))) not between 1 and 60 then
    perform private.fail('invalid_game_name');
  end if;

  if char_length(btrim(coalesce(p_team1_name, ''))) not between 1 and 40
     or char_length(btrim(coalesce(p_team2_name, ''))) not between 1 and 40 then
    perform private.fail('invalid_team_name');
  end if;

  perform private.validate_helper_picks(p_team1_helpers);
  perform private.validate_helper_picks(p_team2_helpers);

  if p_state is null or jsonb_typeof(p_state) <> 'object' then
    perform private.fail('invalid_argument', 'p_state must be a JSON object');
  end if;

  if p_replay_of is not null and not exists (
       select 1 from public.games g
       where g.id = p_replay_of and g.user_id = v_uid and g.status = 'finished') then
    perform private.fail('invalid_replay');
  end if;

  -- ---- free game or balance -------------------------------------------------
  -- "Play again" is always a paid game.
  v_is_free := p_replay_of is null
               and private.free_claims_count(v_uid) < v_free_allowed;

  if not v_is_free and private.balance_of(v_uid) < 1 then
    perform private.fail('insufficient_balance');
  end if;

  -- ---- create the game ------------------------------------------------------
  insert into public.games (
    user_id, name, team1_name, team2_name, team1_helpers, team2_helpers,
    turn, is_free, state, replay_of
  )
  values (
    v_uid,
    btrim(p_name),
    btrim(p_team1_name),
    btrim(p_team2_name),
    p_team1_helpers,
    p_team2_helpers,
    v_starting_team,
    v_is_free,
    p_state,
    p_replay_of
  )
  returning id into v_game_id;

  insert into public.game_categories (game_id, position, category_id)
  select v_game_id, (t.ord - 1)::smallint, t.id
  from unnest(p_category_ids) with ordinality as t(id, ord);

  -- ---- pick the questions ---------------------------------------------------
  for v_cat in
    select gc.position, gc.category_id
    from public.game_categories gc
    where gc.game_id = v_game_id
    order by gc.position
  loop
    for v_value_idx in 1 .. array_length(v_values, 1) loop
      v_value := v_values[v_value_idx];

      if v_is_free then
        -- Fixed for everyone: oldest free questions of this tier.
        v_ids := array(
          select q.id from public.questions q
          where q.category_id = v_cat.category_id and q.kind = 'free'
            and q.value = v_value and q.is_active
          order by q.created_at, q.id
          limit v_per_value
        );
      else
        -- Never-played paid questions, random order.
        v_ids := array(
          select q.id from public.questions q
          where q.category_id = v_cat.category_id and q.kind = 'paid'
            and q.value = v_value and q.is_active
            and not exists (
              select 1 from public.user_question_history h
              where h.user_id = v_uid and h.question_id = q.id)
          order by random()
          limit v_per_value
        );

        v_missing := v_per_value - coalesce(array_length(v_ids, 1), 0);
        if v_missing > 0 then
          if v_policy = 'lock' then
            perform private.fail('category_exhausted', v_cat.category_id::text);
          end if;
          -- recycle_oldest: reuse the questions played longest ago.
          v_ids := coalesce(v_ids, '{}') || array(
            select q.id from public.questions q
            join public.user_question_history h
              on h.question_id = q.id and h.user_id = v_uid
            where q.category_id = v_cat.category_id and q.kind = 'paid'
              and q.value = v_value and q.is_active
            order by h.played_at, q.id
            limit v_missing
          );
        end if;
      end if;

      if coalesce(array_length(v_ids, 1), 0) < v_per_value then
        perform private.fail('not_enough_questions', v_cat.category_id::text);
      end if;

      insert into public.game_questions (game_id, slot, category_id, question_id, value)
      select v_game_id,
             (v_cat.position * v_cells_per_cat + (v_value_idx - 1) * v_per_value + t.ord - 1)::smallint,
             v_cat.category_id,
             t.id,
             v_value
      from unnest(v_ids) with ordinality as t(id, ord);
    end loop;
  end loop;

  -- ---- charge and record ----------------------------------------------------
  if v_is_free then
    insert into private.free_game_claims (email_hash, phone_hash, user_id, game_id)
    select private.identity_hash(u.email),
           private.identity_hash(p.country_code || p.phone),
           v_uid,
           v_game_id
    from auth.users u
    join public.profiles p on p.id = u.id
    where u.id = v_uid;
  else
    insert into public.balance_ledger (user_id, delta, reason, ref_id)
    values (v_uid, -1, 'game_start', v_game_id);

    -- Provisional rule: a question counts as played when the game starts.
    insert into public.user_question_history (user_id, question_id, game_id, played_at)
    select v_uid, gq.question_id, v_game_id, now()
    from public.game_questions gq
    where gq.game_id = v_game_id
    on conflict (user_id, question_id)
    do update set game_id = excluded.game_id, played_at = excluded.played_at;
  end if;

  return private.game_payload(v_game_id);
end;
$$;

-- -----------------------------------------------------------------------------
-- save_game_progress: now also syncs helper usage and the armed ambush.
-- -----------------------------------------------------------------------------
drop function public.save_game_progress(uuid, integer, integer, public.team_side, jsonb, jsonb, boolean);

create function public.save_game_progress(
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

-- -----------------------------------------------------------------------------
-- Privileges for the re-created RPCs.
-- -----------------------------------------------------------------------------
revoke execute on function public.start_game(uuid[], text, text, text, text[], text[], jsonb, uuid)
  from public, anon;
grant execute on function public.start_game(uuid[], text, text, text, text[], text[], jsonb, uuid)
  to authenticated;

revoke execute on function public.save_game_progress(uuid, integer, integer, public.team_side, text[], text[], public.team_side, jsonb, jsonb, boolean)
  from public, anon;
grant execute on function public.save_game_progress(uuid, integer, integer, public.team_side, text[], text[], public.team_side, jsonb, jsonb, boolean)
  to authenticated;

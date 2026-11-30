-- =============================================================================
-- 0007 RPCs (called from the app with supabase.rpc('<name>', {...})).
--
-- All are SECURITY DEFINER with an empty search_path, check the caller
-- themselves, and fail with stable error codes via private.fail():
--   not_authenticated, forbidden, invalid_categories, invalid_game_name,
--   invalid_team_name, insufficient_balance,
--   not_enough_questions, category_exhausted, invalid_replay, game_not_found,
--   game_finished, negative_score_not_allowed, invalid_answers,
--   preview_not_found, unknown_product, purchase_not_found, invalid_argument
-- =============================================================================

-- -----------------------------------------------------------------------------
-- Internal helpers
-- -----------------------------------------------------------------------------
create or replace function private.require_user()
returns uuid
language plpgsql
stable
set search_path = ''
as $$
declare
  v_uid uuid := (select auth.uid());
begin
  if v_uid is null then
    perform private.fail('not_authenticated');
  end if;
  return v_uid;
end;
$$;

create or replace function private.require_admin()
returns uuid
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_uid uuid := private.require_user();
begin
  if not private.is_admin() then
    perform private.fail('forbidden');
  end if;
  return v_uid;
end;
$$;

create or replace function private.int_array_setting(p_key text)
returns integer[]
language sql
stable
security definer
set search_path = ''
as $$
  select array(
    select (e.value)::integer
    from jsonb_array_elements_text(private.setting(p_key)) as e(value)
    order by 1
  );
$$;

-- Free-game claims that match this user's email or phone.
create or replace function private.free_claims_count(p_user_id uuid)
returns integer
language sql
stable
security definer
set search_path = ''
as $$
  select count(*)::integer
  from private.free_game_claims c
  where c.email_hash = (
          select private.identity_hash(u.email) from auth.users u where u.id = p_user_id
        )
     or c.phone_hash = (
          select private.identity_hash(p.country_code || p.phone)
          from public.profiles p where p.id = p_user_id
        );
$$;

-- Full game payload sent to the app: game, categories, 36 cells WITH answers.
create or replace function private.game_payload(p_game_id uuid)
returns jsonb
language sql
stable
security definer
set search_path = ''
as $$
  select jsonb_build_object(
    'game', to_jsonb(g) - 'user_id',
    'categories', coalesce((
      select jsonb_agg(jsonb_build_object(
               'position',    gc.position,
               'id',          c.id,
               'name_ar',     c.name_ar,
               'name_en',     c.name_en,
               'image_path',  c.image_path
             ) order by gc.position)
      from public.game_categories gc
      join public.categories c on c.id = gc.category_id
      where gc.game_id = g.id
    ), '[]'::jsonb),
    'cells', coalesce((
      select jsonb_agg(jsonb_build_object(
               'slot',                gq.slot,
               'category_id',         gq.category_id,
               'value',               gq.value,
               'question_id',         q.id,
               'question_text',       q.question_text,
               'question_media_type', q.question_media_type,
               'question_media_path', q.question_media_path,
               'answer_text',         a.answer_text,
               'answer_media_type',   a.answer_media_type,
               'answer_media_path',   a.answer_media_path,
               'answered_by',         gq.answered_by,
               'played_at',           gq.played_at
             ) order by gq.slot)
      from public.game_questions gq
      join public.questions q on q.id = gq.question_id
      left join public.question_answers a on a.question_id = q.id
      where gq.game_id = g.id
    ), '[]'::jsonb)
  )
  from public.games g
  where g.id = p_game_id;
$$;

-- -----------------------------------------------------------------------------
-- start_game: check free game / balance, charge, pick unplayed questions,
-- record history, and return the full game (answers included so the game
-- keeps working offline). One transaction.
-- -----------------------------------------------------------------------------
create or replace function public.start_game(
  p_category_ids uuid[],
  p_name         text,
  p_team1_name   text,
  p_team2_name   text,
  p_state        jsonb default '{}'::jsonb,
  p_replay_of    uuid  default null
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
  v_cells_per_cat  integer;
  v_is_free        boolean;
  v_game_id        uuid;
  v_cat            record;
  v_value          integer;
  v_value_idx      integer;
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

  -- Game name is required (the app makes the host type it).
  if char_length(btrim(coalesce(p_name, ''))) not between 1 and 60 then
    perform private.fail('invalid_game_name');
  end if;

  if char_length(btrim(coalesce(p_team1_name, ''))) not between 1 and 40
     or char_length(btrim(coalesce(p_team2_name, ''))) not between 1 and 40 then
    perform private.fail('invalid_team_name');
  end if;

  if p_state is null or jsonb_typeof(p_state) <> 'object' then
    perform private.fail('invalid_argument', 'p_state must be a JSON object');
  end if;

  if p_replay_of is not null and not exists (
       select 1 from public.games g
       where g.id = p_replay_of and g.user_id = v_uid and g.status = 'finished') then
    perform private.fail('invalid_replay');
  end if;

  -- ---- free game or balance -------------------------------------------------
  v_is_free := private.free_claims_count(v_uid) < v_free_allowed;

  if not v_is_free and private.balance_of(v_uid) < 1 then
    perform private.fail('insufficient_balance');
  end if;

  -- ---- create the game ------------------------------------------------------
  insert into public.games (user_id, name, team1_name, team2_name, is_free, state, replay_of)
  values (
    v_uid,
    btrim(p_name),
    btrim(p_team1_name),
    btrim(p_team2_name),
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
-- get_game: reload one of my games (e.g. "Continue" on a new device). Free.
-- -----------------------------------------------------------------------------
create or replace function public.get_game(p_game_id uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_uid uuid := private.require_user();
begin
  if not exists (select 1 from public.games g where g.id = p_game_id and g.user_id = v_uid) then
    perform private.fail('game_not_found');
  end if;
  return private.game_payload(p_game_id);
end;
$$;

-- -----------------------------------------------------------------------------
-- save_game_progress: sync the local game. Last write wins.
--   p_answers: [{"slot": 0, "answered_by": "team1" | "team2" | "nobody" | null}]
--   (null clears a slot, e.g. the host went back to the question)
-- -----------------------------------------------------------------------------
create or replace function public.save_game_progress(
  p_game_id     uuid,
  p_team1_score integer,
  p_team2_score integer,
  p_turn        public.team_side,
  p_state       jsonb default null,
  p_answers     jsonb default '[]'::jsonb,
  p_finish      boolean default false
)
returns timestamptz
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_uid        uuid := private.require_user();
  v_status     public.game_status;
  v_updated_at timestamptz;
begin
  select g.status into v_status
  from public.games g
  where g.id = p_game_id and g.user_id = v_uid
  for update;

  if not found then
    perform private.fail('game_not_found');
  end if;
  if v_status = 'finished' then
    perform private.fail('game_finished');
  end if;

  if not (private.setting('allow_negative_score'))::boolean
     and (p_team1_score < 0 or p_team2_score < 0) then
    perform private.fail('negative_score_not_allowed');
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
  set team1_score = p_team1_score,
      team2_score = p_team2_score,
      turn        = p_turn,
      state       = coalesce(p_state, g.state),
      status      = case when p_finish then 'finished'::public.game_status else g.status end,
      finished_at = case when p_finish then now() else g.finished_at end
  where g.id = p_game_id
  returning g.updated_at into v_updated_at;

  return v_updated_at;
end;
$$;

-- -----------------------------------------------------------------------------
-- remaining_plays: "N plays left" per active category for the caller.
-- N = min over tiers of floor(unplayed paid questions / questions_per_value).
-- Works signed out too (then nothing counts as played).
-- -----------------------------------------------------------------------------
create or replace function public.remaining_plays()
returns table (category_id uuid, remaining integer)
language sql
stable
security definer
set search_path = ''
as $$
  with tiers as (
    select c.id as category_id, v.value
    from public.categories c
    cross join unnest(private.int_array_setting('point_values')) as v(value)
    where c.is_active
  ),
  counts as (
    select t.category_id,
           t.value,
           count(q.id) filter (where h.question_id is null) as unplayed
    from tiers t
    left join public.questions q
      on q.category_id = t.category_id and q.value = t.value
     and q.kind = 'paid' and q.is_active
    left join public.user_question_history h
      on h.question_id = q.id and h.user_id = (select auth.uid())
    group by t.category_id, t.value
  )
  select c.category_id,
         min(c.unplayed / (private.setting('questions_per_value'))::integer)::integer
  from counts c
  group by c.category_id;
$$;

-- -----------------------------------------------------------------------------
-- get_preview: the fixed "try it" question of a category, with its answer.
-- -----------------------------------------------------------------------------
create or replace function public.get_preview(p_category_id uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_result jsonb;
begin
  select jsonb_build_object(
           'question_id',         q.id,
           'category_id',         q.category_id,
           'question_text',       q.question_text,
           'question_media_type', q.question_media_type,
           'question_media_path', q.question_media_path,
           'answer_text',         a.answer_text,
           'answer_media_type',   a.answer_media_type,
           'answer_media_path',   a.answer_media_path)
  into v_result
  from public.questions q
  join public.categories c on c.id = q.category_id and c.is_active
  left join public.question_answers a on a.question_id = q.id
  where q.category_id = p_category_id and q.kind = 'preview' and q.is_active;

  if v_result is null then
    perform private.fail('preview_not_found');
  end if;
  return v_result;
end;
$$;

-- -----------------------------------------------------------------------------
-- get_balance: paid games left + free games left, for the home screen.
-- -----------------------------------------------------------------------------
create or replace function public.get_balance()
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_uid uuid := private.require_user();
begin
  return jsonb_build_object(
    'paid_games', greatest(private.balance_of(v_uid), 0),
    'free_games', greatest(
                    (private.setting('free_games_per_account'))::integer
                    - private.free_claims_count(v_uid), 0)
  );
end;
$$;

-- -----------------------------------------------------------------------------
-- credit_purchase: SERVICE ROLE ONLY (called by the verify-purchase edge
-- function after the store confirmed the receipt). Idempotent per
-- store_transaction_id.
-- -----------------------------------------------------------------------------
create or replace function public.credit_purchase(
  p_user_id              uuid,
  p_platform             public.store_platform,
  p_product_id           text,
  p_store_transaction_id text,
  p_raw_receipt          jsonb default null
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_package     public.packages%rowtype;
  v_purchase_id uuid;
begin
  select * into v_package
  from public.packages pk
  where (p_platform = 'ios' and pk.ios_product_id = p_product_id)
     or (p_platform = 'android' and pk.android_product_id = p_product_id);

  if not found then
    perform private.fail('unknown_product', p_product_id);
  end if;

  insert into public.purchases (
    user_id, package_id, platform, product_id, store_transaction_id,
    games_count, price_amount, currency, raw_receipt
  ) values (
    p_user_id, v_package.id, p_platform, p_product_id, p_store_transaction_id,
    v_package.games_count, v_package.price_amount, v_package.currency, p_raw_receipt
  )
  on conflict (store_transaction_id) do nothing
  returning id into v_purchase_id;

  if v_purchase_id is null then
    -- Already credited before: return the current state, credit nothing.
    return jsonb_build_object(
      'credited', false,
      'balance',  private.balance_of(p_user_id));
  end if;

  insert into public.balance_ledger (user_id, delta, reason, ref_id)
  values (p_user_id, v_package.games_count, 'purchase', v_purchase_id);

  return jsonb_build_object(
    'credited',    true,
    'purchase_id', v_purchase_id,
    'games_added', v_package.games_count,
    'balance',     private.balance_of(p_user_id));
end;
$$;

-- -----------------------------------------------------------------------------
-- refund_purchase: SERVICE ROLE ONLY (store refund notification).
-- Takes the games back; the balance may go below zero.
-- -----------------------------------------------------------------------------
create or replace function public.refund_purchase(p_store_transaction_id text)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_purchase public.purchases%rowtype;
begin
  update public.purchases p
  set status = 'refunded'
  where p.store_transaction_id = p_store_transaction_id and p.status = 'verified'
  returning * into v_purchase;

  if not found then
    perform private.fail('purchase_not_found', p_store_transaction_id);
  end if;

  if v_purchase.user_id is not null then
    insert into public.balance_ledger (user_id, delta, reason, ref_id)
    values (v_purchase.user_id, -v_purchase.games_count, 'refund', v_purchase.id);
  end if;

  return jsonb_build_object('refunded', true, 'purchase_id', v_purchase.id);
end;
$$;

-- -----------------------------------------------------------------------------
-- Admin RPCs
-- -----------------------------------------------------------------------------
create or replace function public.admin_adjust_balance(
  p_user_id uuid,
  p_delta   integer,
  p_note    text default null
)
returns integer
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_admin uuid := private.require_admin();
begin
  if p_delta is null or p_delta = 0 then
    perform private.fail('invalid_argument', 'p_delta must be non-zero');
  end if;
  if not exists (select 1 from public.profiles p where p.id = p_user_id) then
    perform private.fail('invalid_argument', 'unknown user');
  end if;

  insert into public.balance_ledger (user_id, delta, reason, note, created_by)
  values (p_user_id, p_delta, 'admin', p_note, v_admin);

  return private.balance_of(p_user_id);
end;
$$;

create or replace function public.admin_set_role(p_user_id uuid, p_role public.user_role)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_admin uuid := private.require_admin();
begin
  if p_user_id = v_admin and p_role <> 'admin' then
    perform private.fail('invalid_argument', 'admins cannot demote themselves');
  end if;

  update public.profiles p set role = p_role where p.id = p_user_id;
  if not found then
    perform private.fail('invalid_argument', 'unknown user');
  end if;
end;
$$;

-- Dashboard numbers for [p_from, p_to). Nulls mean "all time" / "now".
create or replace function public.admin_dashboard(
  p_from timestamptz default null,
  p_to   timestamptz default null
)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_from timestamptz := coalesce(p_from, '-infinity'::timestamptz);
  v_to   timestamptz := coalesce(p_to, 'infinity'::timestamptz);
begin
  perform private.require_admin();

  return jsonb_build_object(
    'users_total', (select count(*) from public.profiles),
    'users_new',   (select count(*) from public.profiles p
                    where p.created_at >= v_from and p.created_at < v_to),
    'games_sold',  (select coalesce(sum(pu.games_count), 0) from public.purchases pu
                    where pu.status = 'verified'
                      and pu.created_at >= v_from and pu.created_at < v_to),
    'games_played_paid', (select count(*) from public.games g
                    where not g.is_free and g.created_at >= v_from and g.created_at < v_to),
    'games_played_free', (select count(*) from public.games g
                    where g.is_free and g.created_at >= v_from and g.created_at < v_to),
    'revenue', coalesce((
                    select jsonb_object_agg(r.currency, r.amount)
                    from (
                      select coalesce(pu.currency, 'EGP') as currency,
                             sum(pu.price_amount) as amount
                      from public.purchases pu
                      where pu.status = 'verified'
                        and pu.created_at >= v_from and pu.created_at < v_to
                      group by 1
                    ) r), '{}'::jsonb),
    'top_categories', coalesce((
                    select jsonb_agg(t order by t.games desc)
                    from (
                      select c.id, c.name_ar, count(*) as games
                      from public.game_categories gc
                      join public.games g on g.id = gc.game_id
                      join public.categories c on c.id = gc.category_id
                      where g.created_at >= v_from and g.created_at < v_to
                      group by c.id, c.name_ar
                      order by games desc
                      limit 10
                    ) t), '[]'::jsonb)
  );
end;
$$;

-- -----------------------------------------------------------------------------
-- Privileges: nothing is callable unless granted below.
-- -----------------------------------------------------------------------------
revoke execute on all functions in schema public from public, anon, authenticated;

grant execute on function public.is_phone_available(text, text)  to anon, authenticated;
grant execute on function public.remaining_plays()               to anon, authenticated;
grant execute on function public.get_preview(uuid)               to anon, authenticated;

grant execute on function public.start_game(uuid[], text, text, text, jsonb, uuid) to authenticated;
grant execute on function public.get_game(uuid)                                    to authenticated;
grant execute on function public.save_game_progress(uuid, integer, integer, public.team_side, jsonb, jsonb, boolean) to authenticated;
grant execute on function public.get_balance()                                     to authenticated;
grant execute on function public.admin_adjust_balance(uuid, integer, text)         to authenticated;
grant execute on function public.admin_set_role(uuid, public.user_role)            to authenticated;
grant execute on function public.admin_dashboard(timestamptz, timestamptz)         to authenticated;

grant execute on function public.credit_purchase(uuid, public.store_platform, text, text, jsonb) to service_role;
grant execute on function public.refund_purchase(text)                                         to service_role;

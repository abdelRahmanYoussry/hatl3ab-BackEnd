-- =============================================================================
-- Franco content (decided 2026-12-07).
-- The app speaks Arabic and Franco (Egyptian Arabic in Latin letters and
-- digits, e.g. "Yalla nel3ab"); English is gone from the content.
--   * sections / categories: name_en -> name_franco, description_en -> description_franco
--     (the English text already there is dropped: Franco is not a translation of it).
--   * questions: question_text_franco, answer_text_franco.
-- All Franco columns are optional: the app shows the Arabic text when one is empty,
-- so publishing never waits for the translation.
-- The sheet sends the new names; every payload that carries content returns them.
-- =============================================================================

alter table public.sections   rename column name_en        to name_franco;
alter table public.categories rename column name_en        to name_franco;
alter table public.categories rename column description_en to description_franco;

update public.sections   set name_franco = null where name_franco is not null;
update public.categories set name_franco = null, description_franco = null
where name_franco is not null or description_franco is not null;

alter table public.questions
  add column question_text_franco text,
  add column answer_text_franco   text;

comment on column public.sections.name_franco is 'Franco name (optional; the app falls back to name_ar).';
comment on column public.categories.name_franco is 'Franco name (optional; the app falls back to name_ar).';
comment on column public.categories.description_franco is 'Franco description (optional; falls back to description_ar).';
comment on column public.questions.question_text_franco is 'Franco question text (optional; falls back to question_text).';
comment on column public.questions.answer_text_franco is 'Franco answer text (optional; falls back to answer_text).';

-- -----------------------------------------------------------------------------
-- content_publish: same as 0015, with the Franco columns.
-- -----------------------------------------------------------------------------
create or replace function public.content_publish(p_payload jsonb)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_row        jsonb;
  v_errors     jsonb := '[]'::jsonb;
  v_changed    integer := 0;
  v_n          integer;
  v_values     integer[] := private.int_array_setting('point_values');
  v_section_id uuid;
  v_cat_id     uuid;
  v_media      record;
  v_answer     record;
  v_kind       public.question_kind;
  v_value      integer;
  v_existing   public.questions%rowtype;
  v_state      text;
  v_constraint text;
  v_column     text;
  v_msg        text;
begin
  -- ---- sections -------------------------------------------------------------
  for v_row in select * from jsonb_array_elements(coalesce(p_payload -> 'sections', '[]'::jsonb)) loop
    begin
      insert into public.sections as s (code, name_ar, name_franco, sort, is_active)
      values (
        v_row ->> 'code',
        nullif(btrim(v_row ->> 'name_ar'), ''),
        nullif(btrim(v_row ->> 'name_franco'), ''),
        coalesce((v_row ->> 'sort')::integer, 0),
        coalesce((v_row ->> 'is_active')::boolean, true))
      on conflict (code) do update
        set name_ar = excluded.name_ar, name_franco = excluded.name_franco,
            sort = excluded.sort, is_active = excluded.is_active
        where (s.name_ar, s.name_franco, s.sort, s.is_active)
              is distinct from (excluded.name_ar, excluded.name_franco, excluded.sort, excluded.is_active);
      get diagnostics v_n = row_count;
      v_changed := v_changed + v_n;
    exception when others then
      get stacked diagnostics v_state = returned_sqlstate, v_constraint = constraint_name,
                              v_column = column_name, v_msg = message_text;
      v_errors := v_errors || jsonb_build_object('tab', 'sections', 'row', v_row -> 'row', 'code', v_row ->> 'code',
        'message', private.publish_error_message(v_state, v_constraint, v_column, v_msg));
    end;
  end loop;

  -- ---- categories -----------------------------------------------------------
  for v_row in select * from jsonb_array_elements(coalesce(p_payload -> 'categories', '[]'::jsonb)) loop
    begin
      select s.id into v_section_id from public.sections s where s.code = v_row ->> 'section_code';
      if v_section_id is null then
        raise exception using errcode = 'P0001', message = 'القسم مش موجود: ' || coalesce(v_row ->> 'section_code', '(فاضي)');
      end if;

      select * into v_media from private.resolve_media(v_row -> 'image', 'category-images');

      insert into public.categories as c (
        code, section_id, name_ar, name_franco, description_ar, description_franco, image_path, sort, is_active, mode)
      values (
        v_row ->> 'code',
        v_section_id,
        nullif(btrim(v_row ->> 'name_ar'), ''),
        nullif(btrim(v_row ->> 'name_franco'), ''),
        nullif(btrim(v_row ->> 'description_ar'), ''),
        nullif(btrim(v_row ->> 'description_franco'), ''),
        v_media.o_path,
        coalesce((v_row ->> 'sort')::integer, 0),
        coalesce((v_row ->> 'is_active')::boolean, true),
        coalesce(nullif(btrim(v_row ->> 'mode'), ''), 'standard')::public.category_mode)
      on conflict (code) do update
        set section_id = excluded.section_id, name_ar = excluded.name_ar, name_franco = excluded.name_franco,
            description_ar = excluded.description_ar, description_franco = excluded.description_franco,
            image_path = excluded.image_path, sort = excluded.sort, is_active = excluded.is_active,
            mode = excluded.mode
        where (c.section_id, c.name_ar, c.name_franco, c.description_ar, c.description_franco,
               c.image_path, c.sort, c.is_active, c.mode)
              is distinct from
              (excluded.section_id, excluded.name_ar, excluded.name_franco, excluded.description_ar,
               excluded.description_franco, excluded.image_path, excluded.sort, excluded.is_active, excluded.mode);
      get diagnostics v_n = row_count;
      v_changed := v_changed + v_n;
    exception when others then
      get stacked diagnostics v_state = returned_sqlstate, v_constraint = constraint_name,
                              v_column = column_name, v_msg = message_text;
      v_errors := v_errors || jsonb_build_object('tab', 'categories', 'row', v_row -> 'row', 'code', v_row ->> 'code',
        'message', private.publish_error_message(v_state, v_constraint, v_column, v_msg));
    end;
  end loop;

  -- ---- questions (hidden ones first, so a preview can move in one publish) ---
  for v_row in
    select r from jsonb_array_elements(coalesce(p_payload -> 'questions', '[]'::jsonb)) r
    order by coalesce((r ->> 'is_active')::boolean, true)
  loop
    begin
      select c.id into v_cat_id from public.categories c where c.code = v_row ->> 'category_code';
      if v_cat_id is null then
        raise exception using errcode = 'P0001', message = 'الفئة مش موجودة: ' || coalesce(v_row ->> 'category_code', '(فاضي)');
      end if;

      v_kind  := (v_row ->> 'kind')::public.question_kind;
      v_value := (v_row ->> 'value')::integer;

      if v_kind <> 'preview' and (v_value is null or not (v_value = any (v_values))) then
        raise exception using errcode = 'P0001',
          message = 'النقط لازم تبقى واحدة من: ' || array_to_string(v_values, ' / ');
      end if;

      -- A played question keeps its category, kind and value.
      select * into v_existing from public.questions q where q.code = v_row ->> 'code';
      if found
         and (v_existing.category_id, v_existing.kind, v_existing.value)
             is distinct from (v_cat_id, v_kind, v_value)
         and (exists (select 1 from public.game_questions gq where gq.question_id = v_existing.id)
              or exists (select 1 from public.user_question_history h where h.question_id = v_existing.id)) then
        raise exception using errcode = 'P0001',
          message = 'السؤال ده اتلعب قبل كده: مينفعش تغيّر الفئة أو النوع أو النقط. اقفل «مفعّل» واعمل سؤال جديد';
      end if;

      select * into v_media  from private.resolve_media(v_row -> 'question_media', 'question-media');
      select * into v_answer from private.resolve_media(v_row -> 'answer_media', 'question-media');

      insert into public.questions as q (
        code, category_id, kind, value, question_text, question_text_franco, question_media_path, question_media_type,
        answer_text, answer_text_franco, answer_media_path, answer_media_type, is_active)
      values (
        v_row ->> 'code',
        v_cat_id,
        v_kind,
        v_value,
        nullif(btrim(v_row ->> 'question_text'), ''),
        nullif(btrim(v_row ->> 'question_text_franco'), ''),
        v_media.o_path,
        v_media.o_type,
        nullif(btrim(v_row ->> 'answer_text'), ''),
        nullif(btrim(v_row ->> 'answer_text_franco'), ''),
        v_answer.o_path,
        v_answer.o_type,
        coalesce((v_row ->> 'is_active')::boolean, true))
      on conflict (code) do update
        set category_id = excluded.category_id, kind = excluded.kind, value = excluded.value,
            question_text = excluded.question_text, question_text_franco = excluded.question_text_franco,
            question_media_path = excluded.question_media_path, question_media_type = excluded.question_media_type,
            answer_text = excluded.answer_text, answer_text_franco = excluded.answer_text_franco,
            answer_media_path = excluded.answer_media_path, answer_media_type = excluded.answer_media_type,
            is_active = excluded.is_active
        where (q.category_id, q.kind, q.value, q.question_text, q.question_text_franco,
               q.question_media_path, q.question_media_type, q.answer_text, q.answer_text_franco,
               q.answer_media_path, q.answer_media_type, q.is_active)
              is distinct from
              (excluded.category_id, excluded.kind, excluded.value, excluded.question_text,
               excluded.question_text_franco, excluded.question_media_path, excluded.question_media_type,
               excluded.answer_text, excluded.answer_text_franco, excluded.answer_media_path,
               excluded.answer_media_type, excluded.is_active);
      get diagnostics v_n = row_count;
      v_changed := v_changed + v_n;
    exception when others then
      get stacked diagnostics v_state = returned_sqlstate, v_constraint = constraint_name,
                              v_column = column_name, v_msg = message_text;
      v_errors := v_errors || jsonb_build_object('tab', 'questions', 'row', v_row -> 'row', 'code', v_row ->> 'code',
        'message', private.publish_error_message(v_state, v_constraint, v_column, v_msg));
    end;
  end loop;

  return jsonb_build_object('changed', v_changed, 'errors', v_errors);
end;
$$;

revoke execute on function public.content_publish(jsonb) from public, anon, authenticated;
grant  execute on function public.content_publish(jsonb) to service_role;

-- -----------------------------------------------------------------------------
-- game_payload: same as 0015, with the Franco texts.
-- -----------------------------------------------------------------------------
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
               'name_franco', c.name_franco,
               'image_path',  c.image_path,
               'mode',        c.mode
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
               'question_text_franco', q.question_text_franco,
               'question_media_type', q.question_media_type,
               'question_media_path', q.question_media_path,
               'answer_text',         q.answer_text,
               'answer_text_franco',  q.answer_text_franco,
               'answer_media_type',   q.answer_media_type,
               'answer_media_path',   q.answer_media_path,
               'answered_by',         gq.answered_by,
               'played_at',           gq.played_at
             ) order by gq.slot)
      from public.game_questions gq
      join public.questions q on q.id = gq.question_id
      where gq.game_id = g.id
    ), '[]'::jsonb)
  )
  from public.games g
  where g.id = p_game_id;
$$;

-- -----------------------------------------------------------------------------
-- get_preview: same as 0009, with the Franco texts.
-- -----------------------------------------------------------------------------
create or replace function public.get_preview(p_category_id uuid)
returns jsonb
language plpgsql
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
           'question_text_franco', q.question_text_franco,
           'question_media_type', q.question_media_type,
           'question_media_path', q.question_media_path,
           'answer_text',         q.answer_text,
           'answer_text_franco',  q.answer_text_franco,
           'answer_media_type',   q.answer_media_type,
           'answer_media_path',   q.answer_media_path)
  into v_result
  from public.questions q
  join public.categories c on c.id = q.category_id and c.is_active
  where q.category_id = p_category_id and q.kind = 'preview' and q.is_active;

  if v_result is null then
    perform private.fail('preview_not_found');
  end if;
  return v_result;
end;
$$;

-- -----------------------------------------------------------------------------
-- room_game_state: same as 0018, with the Franco texts.
-- -----------------------------------------------------------------------------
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
    select gq.category_id, gq.value, q.question_text, q.question_text_franco, q.question_media_type,
           q.question_media_path, q.answer_text, q.answer_text_franco, q.answer_media_type, q.answer_media_path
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
                    'question_text_franco', v_cell.question_text_franco,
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
                  'answer_text_franco', v_cell.answer_text_franco,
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
               'name_franco', c.name_franco,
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

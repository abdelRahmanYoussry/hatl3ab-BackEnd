-- =============================================================================
-- Acting categories («تمثيل»).
-- A category is either `standard` (normal questions) or `acting`: every
-- question in it is a word one player acts out. The app shows the word as a
-- QR code that only the actor scans (the word itself is question_text).
-- The sheet sends `mode` per category; the game payload carries it.
-- =============================================================================

create type public.category_mode as enum ('standard', 'acting');

alter table public.categories
  add column mode public.category_mode not null default 'standard';

comment on column public.categories.mode is
  'standard = normal questions; acting = every question is a word to act out (shown to the actor as a QR code).';

-- -----------------------------------------------------------------------------
-- content_publish: same as 0011, plus categories.mode
-- ("" or missing = standard).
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
      insert into public.sections as s (code, name_ar, name_en, sort, is_active)
      values (
        v_row ->> 'code',
        nullif(btrim(v_row ->> 'name_ar'), ''),
        nullif(btrim(v_row ->> 'name_en'), ''),
        coalesce((v_row ->> 'sort')::integer, 0),
        coalesce((v_row ->> 'is_active')::boolean, true))
      on conflict (code) do update
        set name_ar = excluded.name_ar, name_en = excluded.name_en,
            sort = excluded.sort, is_active = excluded.is_active
        where (s.name_ar, s.name_en, s.sort, s.is_active)
              is distinct from (excluded.name_ar, excluded.name_en, excluded.sort, excluded.is_active);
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
        code, section_id, name_ar, name_en, description_ar, description_en, image_path, sort, is_active, mode)
      values (
        v_row ->> 'code',
        v_section_id,
        nullif(btrim(v_row ->> 'name_ar'), ''),
        nullif(btrim(v_row ->> 'name_en'), ''),
        nullif(btrim(v_row ->> 'description_ar'), ''),
        nullif(btrim(v_row ->> 'description_en'), ''),
        v_media.o_path,
        coalesce((v_row ->> 'sort')::integer, 0),
        coalesce((v_row ->> 'is_active')::boolean, true),
        coalesce(nullif(btrim(v_row ->> 'mode'), ''), 'standard')::public.category_mode)
      on conflict (code) do update
        set section_id = excluded.section_id, name_ar = excluded.name_ar, name_en = excluded.name_en,
            description_ar = excluded.description_ar, description_en = excluded.description_en,
            image_path = excluded.image_path, sort = excluded.sort, is_active = excluded.is_active,
            mode = excluded.mode
        where (c.section_id, c.name_ar, c.name_en, c.description_ar, c.description_en,
               c.image_path, c.sort, c.is_active, c.mode)
              is distinct from
              (excluded.section_id, excluded.name_ar, excluded.name_en, excluded.description_ar,
               excluded.description_en, excluded.image_path, excluded.sort, excluded.is_active, excluded.mode);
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
        code, category_id, kind, value, question_text, question_media_path, question_media_type,
        answer_text, answer_media_path, answer_media_type, is_active)
      values (
        v_row ->> 'code',
        v_cat_id,
        v_kind,
        v_value,
        nullif(btrim(v_row ->> 'question_text'), ''),
        v_media.o_path,
        v_media.o_type,
        nullif(btrim(v_row ->> 'answer_text'), ''),
        v_answer.o_path,
        v_answer.o_type,
        coalesce((v_row ->> 'is_active')::boolean, true))
      on conflict (code) do update
        set category_id = excluded.category_id, kind = excluded.kind, value = excluded.value,
            question_text = excluded.question_text,
            question_media_path = excluded.question_media_path, question_media_type = excluded.question_media_type,
            answer_text = excluded.answer_text,
            answer_media_path = excluded.answer_media_path, answer_media_type = excluded.answer_media_type,
            is_active = excluded.is_active
        where (q.category_id, q.kind, q.value, q.question_text, q.question_media_path, q.question_media_type,
               q.answer_text, q.answer_media_path, q.answer_media_type, q.is_active)
              is distinct from
              (excluded.category_id, excluded.kind, excluded.value, excluded.question_text,
               excluded.question_media_path, excluded.question_media_type, excluded.answer_text,
               excluded.answer_media_path, excluded.answer_media_type, excluded.is_active);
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
-- game_payload: same as 0009, plus each category's mode.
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
               'name_en',     c.name_en,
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
               'question_media_type', q.question_media_type,
               'question_media_path', q.question_media_path,
               'answer_text',         q.answer_text,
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

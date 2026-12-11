-- =============================================================================
-- 0022 Home carousel (client decision, 2026-12-11).
-- The home screen shows a carousel of category cards with a «جديد» badge.
--   * categories.home_sort: set from the sheet («ترتيب في الرئيسية»). A number
--     puts the category in the carousel at that place; empty = not chosen.
--   * home_categories(): the carousel cards. The chosen categories come first
--     (by home_sort); if fewer than `home_categories_count`, the newest other
--     categories fill the rest. Works signed out.
--   * is_new: the category was added in the last `new_category_days` days.
-- =============================================================================

alter table public.categories
  add column home_sort integer check (home_sort > 0);

comment on column public.categories.home_sort is
  'Place in the home carousel (1 = first). Null = not chosen; the newest categories fill the empty places.';

insert into public.app_settings (key, value, description) values
  ('home_categories_count', '6', 'Category cards in the home carousel.'),
  ('new_category_days', '14', 'A category shows the «جديد» badge for this many days after it is added.')
on conflict (key) do update set value = excluded.value, description = excluded.description;

-- -----------------------------------------------------------------------------
-- content_publish: same as 0019, plus categories.home_sort ("" = not chosen).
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
        code, section_id, name_ar, name_franco, description_ar, description_franco, image_path, sort, is_active, mode,
        home_sort)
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
        coalesce(nullif(btrim(v_row ->> 'mode'), ''), 'standard')::public.category_mode,
        nullif(btrim(v_row ->> 'home_sort'), '')::integer)
      on conflict (code) do update
        set section_id = excluded.section_id, name_ar = excluded.name_ar, name_franco = excluded.name_franco,
            description_ar = excluded.description_ar, description_franco = excluded.description_franco,
            image_path = excluded.image_path, sort = excluded.sort, is_active = excluded.is_active,
            mode = excluded.mode, home_sort = excluded.home_sort
        where (c.section_id, c.name_ar, c.name_franco, c.description_ar, c.description_franco,
               c.image_path, c.sort, c.is_active, c.mode, c.home_sort)
              is distinct from
              (excluded.section_id, excluded.name_ar, excluded.name_franco, excluded.description_ar,
               excluded.description_franco, excluded.image_path, excluded.sort, excluded.is_active, excluded.mode,
               excluded.home_sort);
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
-- home_categories: the carousel cards, chosen first, then the newest.
-- Only active categories of active sections.
-- -----------------------------------------------------------------------------
create or replace function public.home_categories()
returns jsonb
language sql
stable
security definer
set search_path = ''
as $$
  with cfg as (
    select greatest(coalesce((private.setting('home_categories_count'))::integer, 6), 0) as n,
           greatest(coalesce((private.setting('new_category_days'))::integer, 14), 0) as days
  ),
  visible as (
    select c.*
    from public.categories c
    join public.sections s on s.id = c.section_id
    where c.is_active and s.is_active
  ),
  picked as (
    select v.*, row_number() over (
             order by (v.home_sort is null), v.home_sort, v.created_at desc, v.code) as place
    from visible v
  )
  select coalesce(jsonb_agg(jsonb_build_object(
           'id', p.id,
           'code', p.code,
           'section_id', p.section_id,
           'name_ar', p.name_ar,
           'name_franco', p.name_franco,
           'image_path', p.image_path,
           'mode', p.mode,
           'home_sort', p.home_sort,
           'is_new', p.created_at > now() - make_interval(days => cfg.days))
         order by p.place), '[]'::jsonb)
  from picked p, cfg
  where p.place <= cfg.n;
$$;

revoke execute on function public.home_categories() from public;
grant  execute on function public.home_categories() to anon, authenticated, service_role;

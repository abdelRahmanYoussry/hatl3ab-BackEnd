-- =============================================================================
-- 0011 Content publishing from the Google Sheet.
--
--   * Stable codes (SEC-0001, CAT-0001, Q-00001) on sections, categories and
--     questions: the sheet upserts by code.
--   * private.media_files remembers which Drive file / link (and version)
--     was copied to which Storage object, so files upload only once.
--   * public.content_media_plan / public.content_publish are called ONLY by
--     the content-publish edge function (service role). They never delete:
--     rows are hidden with is_active = false.
--   * A question that was already played keeps its category, kind and value;
--     its text and answer may still be corrected.
-- Messages returned per row are Arabic, because the client reads them in
-- the sheet.
-- =============================================================================

alter table public.sections   add column code text unique check (code ~ '^SEC-[0-9]{4,}$');
alter table public.categories add column code text unique check (code ~ '^CAT-[0-9]{4,}$');
alter table public.questions  add column code text unique check (code ~ '^Q-[0-9]{5,}$');

comment on column public.questions.code is 'Stable code from the content sheet (Q-00001).';

-- -----------------------------------------------------------------------------
create table private.media_files (
  -- 'drive:<fileId>' or 'url:<link>'
  source     text not null,
  -- Drive "last updated" time; '' for plain links (re-uploaded only if the link changes).
  version    text not null default '',
  bucket_id  text not null check (bucket_id in ('category-images', 'question-media')),
  path       text not null,
  media_type public.media_type not null check (media_type <> 'none'),
  created_at timestamptz not null default now(),
  primary key (source, version, bucket_id)
);

-- File extension -> media type allowed in a bucket (null = not allowed).
create or replace function private.media_type_for(p_bucket text, p_ext text)
returns public.media_type
language sql
immutable
set search_path = ''
as $$
  select case
    when lower(p_ext) in ('jpg', 'jpeg', 'png', 'webp') then 'image'::public.media_type
    when p_bucket = 'question-media' and lower(p_ext) = 'mp4' then 'video'::public.media_type
    when p_bucket = 'question-media' and lower(p_ext) in ('mp3', 'm4a', 'aac') then 'audio'::public.media_type
  end;
$$;

-- -----------------------------------------------------------------------------
-- content_media_plan: for each media reference, return its Storage path and
-- whether it still has to be uploaded.
--   in : [{"source","version","bucket","ext"}]
--   out: [{"source","version","bucket","path","media_type","needs_upload"} | {..., "error"}]
-- -----------------------------------------------------------------------------
create or replace function public.content_media_plan(p_items jsonb)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_item   jsonb;
  v_out    jsonb := '[]'::jsonb;
  v_bucket text;
  v_ext    text;
  v_type   public.media_type;
  v_path   text;
begin
  for v_item in select * from jsonb_array_elements(coalesce(p_items, '[]'::jsonb)) loop
    v_bucket := v_item ->> 'bucket';
    v_ext    := lower(coalesce(v_item ->> 'ext', ''));
    v_type   := private.media_type_for(v_bucket, v_ext);

    if v_bucket not in ('category-images', 'question-media') or v_type is null
       or coalesce(v_item ->> 'source', '') = '' then
      v_out := v_out || jsonb_build_object(
        'source', v_item ->> 'source', 'version', v_item ->> 'version', 'bucket', v_bucket,
        'error', case when v_bucket = 'category-images'
                      then 'صورة الفئة لازم تبقى jpg أو png أو webp'
                      else 'نوع الملف مش مدعوم (الصور jpg/png/webp، والفيديو mp4، والصوت mp3/m4a/aac)' end);
      continue;
    end if;

    insert into private.media_files (source, version, bucket_id, path, media_type)
    values (
      v_item ->> 'source',
      coalesce(v_item ->> 'version', ''),
      v_bucket,
      'sheet/' || encode(extensions.digest(
        (v_item ->> 'source') || '|' || coalesce(v_item ->> 'version', ''), 'sha256'), 'hex') || '.' || v_ext,
      v_type
    )
    on conflict (source, version, bucket_id) do nothing;

    select m.path into v_path
    from private.media_files m
    where m.source = v_item ->> 'source'
      and m.version = coalesce(v_item ->> 'version', '')
      and m.bucket_id = v_bucket;

    v_out := v_out || jsonb_build_object(
      'source',       v_item ->> 'source',
      'version',      coalesce(v_item ->> 'version', ''),
      'bucket',       v_bucket,
      'path',         v_path,
      'media_type',   v_type,
      'needs_upload', not exists (
                        select 1 from storage.objects o
                        where o.bucket_id = v_bucket and o.name = v_path));
  end loop;

  return v_out;
end;
$$;

-- Storage path of an uploaded media reference, or an Arabic error.
create or replace function private.resolve_media(p_ref jsonb, p_bucket text, out o_path text, out o_type public.media_type)
language plpgsql
stable
security definer
set search_path = ''
as $$
begin
  if p_ref is null or jsonb_typeof(p_ref) = 'null' then
    o_path := null;
    o_type := 'none';
    return;
  end if;

  select m.path, m.media_type into o_path, o_type
  from private.media_files m
  where m.source = p_ref ->> 'source'
    and m.version = coalesce(p_ref ->> 'version', '')
    and m.bucket_id = p_bucket
    and exists (select 1 from storage.objects o where o.bucket_id = m.bucket_id and o.name = m.path);

  if o_path is null then
    raise exception using errcode = 'P0001', message = 'الميديا مترفعتش، جرّب تنشر تاني';
  end if;
end;
$$;

-- SQL error -> short Arabic message for the sheet.
create or replace function private.publish_error_message(
  p_sqlstate   text,
  p_constraint text,
  p_column     text,
  p_message    text
)
returns text
language sql
immutable
set search_path = ''
as $$
  select case
    when p_sqlstate = 'P0001' then p_message
    when p_sqlstate = '23502' then 'ناقص: ' || case p_column
           when 'name_ar'       then 'الاسم عربي'
           when 'question_text' then 'السؤال'
           when 'answer_text'   then 'الإجابة'
           when 'kind'          then 'النوع'
           else p_column end
    when p_constraint = 'questions_answer_not_blank'         then 'الإجابة فاضية'
    when p_constraint = 'questions_question_text_check'      then 'السؤال فاضي'
    when p_constraint = 'questions_value_matches_kind'       then 'النقط لازم تبقى فاضية في السؤال التجريبي، وموجودة في غيره'
    when p_constraint = 'questions_one_preview_per_category' then 'الفئة دي فيها سؤال تجريبي تاني مفعّل (مسموح بواحد بس)'
    when p_constraint like '%_code_check'                    then 'الكود شكله غلط'
    when p_constraint like '%name_ar_check'                  then 'الاسم عربي فاضي'
    when p_sqlstate = '22P02' then 'قيمة غلط في الصف'
    else 'خطأ: ' || p_message
  end;
$$;

-- -----------------------------------------------------------------------------
-- content_publish: upsert sections, categories and questions by code.
--   in : {"sections":[...], "categories":[...], "questions":[...]}
--        every row carries "row" (sheet row number) for error reporting
--   out: {"changed": n, "errors": [{"tab","row","code","message"}]}
-- Each row is applied on its own: a bad row is reported and skipped.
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
        code, section_id, name_ar, name_en, description_ar, description_en, image_path, sort, is_active)
      values (
        v_row ->> 'code',
        v_section_id,
        nullif(btrim(v_row ->> 'name_ar'), ''),
        nullif(btrim(v_row ->> 'name_en'), ''),
        nullif(btrim(v_row ->> 'description_ar'), ''),
        nullif(btrim(v_row ->> 'description_en'), ''),
        v_media.o_path,
        coalesce((v_row ->> 'sort')::integer, 0),
        coalesce((v_row ->> 'is_active')::boolean, true))
      on conflict (code) do update
        set section_id = excluded.section_id, name_ar = excluded.name_ar, name_en = excluded.name_en,
            description_ar = excluded.description_ar, description_en = excluded.description_en,
            image_path = excluded.image_path, sort = excluded.sort, is_active = excluded.is_active
        where (c.section_id, c.name_ar, c.name_en, c.description_ar, c.description_en,
               c.image_path, c.sort, c.is_active)
              is distinct from
              (excluded.section_id, excluded.name_ar, excluded.name_en, excluded.description_ar,
               excluded.description_en, excluded.image_path, excluded.sort, excluded.is_active);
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

revoke execute on function public.content_media_plan(jsonb) from public, anon, authenticated;
revoke execute on function public.content_publish(jsonb)    from public, anon, authenticated;
grant  execute on function public.content_media_plan(jsonb) to service_role;
grant  execute on function public.content_publish(jsonb)    to service_role;

-- =============================================================================
-- 0009 Move the answer into `questions` and make it required.
--
-- Why: a separate question_answers table let a question exist without an
-- answer (easy to forget). It added no security, because `questions` is
-- already admin-only; app users get answers only through RPCs.
-- Now a question cannot be saved without answer_text.
-- =============================================================================

-- Stop if any existing question has no answer: fix the data first.
do $$
declare
  v_missing integer;
begin
  select count(*) into v_missing
  from public.questions q
  where not exists (select 1 from public.question_answers a where a.question_id = q.id);

  if v_missing > 0 then
    raise exception '% question(s) have no answer. Add their answers, then run this migration again.', v_missing;
  end if;
end;
$$;

alter table public.questions
  add column answer_text       text,
  add column answer_media_path text,
  add column answer_media_type public.media_type not null default 'none';

update public.questions q
set answer_text       = a.answer_text,
    answer_media_path = a.answer_media_path,
    answer_media_type = a.answer_media_type
from public.question_answers a
where a.question_id = q.id;

alter table public.questions
  alter column answer_text set not null,
  add constraint questions_answer_not_blank
    check (char_length(btrim(answer_text)) > 0),
  add constraint questions_answer_media_consistent
    check ((answer_media_type = 'none') = (answer_media_path is null));

comment on table public.questions is
  'Question bank with its answer. Admin-only; app users get questions via start_game / get_game / get_preview.';

-- -----------------------------------------------------------------------------
-- Functions that read answers: now from `questions` directly.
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
           'question_media_type', q.question_media_type,
           'question_media_path', q.question_media_path,
           'answer_text',         q.answer_text,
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
             and (q.question_media_path = p_object_name or q.answer_media_path = p_object_name));
$$;

-- -----------------------------------------------------------------------------
drop table public.question_answers;

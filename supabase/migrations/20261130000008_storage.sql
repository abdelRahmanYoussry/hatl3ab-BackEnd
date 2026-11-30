-- =============================================================================
-- 0008 Storage buckets and policies.
--
--   category-images : public (anyone can load category tiles by URL).
--   question-media  : private. The app asks for signed URLs; a user can sign
--                     only media of questions in their own games, or of
--                     preview questions. Admins manage both buckets.
-- Paths stored in the DB (image_path, *_media_path) are object names inside
-- the bucket, e.g. 'egypt_history/q_001.png'.
-- =============================================================================

insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values
  ('category-images', 'category-images', true,  5242880,
     array['image/png', 'image/jpeg', 'image/webp']),
  ('question-media',  'question-media',  false, 52428800,
     array['image/png', 'image/jpeg', 'image/webp',
           'video/mp4', 'audio/mpeg', 'audio/mp4', 'audio/aac'])
on conflict (id) do nothing;

-- Can the caller read this question-media object?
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
           left join public.question_answers a on a.question_id = q.id
           where q.kind = 'preview' and q.is_active
             and (q.question_media_path = p_object_name or a.answer_media_path = p_object_name))
      or exists (
           -- questions inside one of my games
           select 1
           from public.games g
           join public.game_questions gq on gq.game_id = g.id
           join public.questions q on q.id = gq.question_id
           left join public.question_answers a on a.question_id = q.id
           where g.user_id = (select auth.uid())
             and (q.question_media_path = p_object_name or a.answer_media_path = p_object_name));
$$;

grant execute on function private.can_read_question_media(text) to anon, authenticated;

create policy "question-media: read own game or preview media"
  on storage.objects for select
  to anon, authenticated
  using (bucket_id = 'question-media' and private.can_read_question_media(name));

create policy "content buckets: admin reads"
  on storage.objects for select
  to authenticated
  using (bucket_id in ('category-images', 'question-media') and (select private.is_admin()));

create policy "content buckets: admin uploads"
  on storage.objects for insert
  to authenticated
  with check (bucket_id in ('category-images', 'question-media') and (select private.is_admin()));

create policy "content buckets: admin updates"
  on storage.objects for update
  to authenticated
  using (bucket_id in ('category-images', 'question-media') and (select private.is_admin()))
  with check (bucket_id in ('category-images', 'question-media') and (select private.is_admin()));

create policy "content buckets: admin deletes"
  on storage.objects for delete
  to authenticated
  using (bucket_id in ('category-images', 'question-media') and (select private.is_admin()));

-- Content publishing from the Google Sheet (content_media_plan / content_publish).
begin;
create extension if not exists pgtap with schema extensions;
select no_plan();

create schema tests;
grant usage on schema tests to service_role;
create table tests.t (key text primary key, val jsonb);
grant all on tests.t to service_role;
set local search_path = tests, public, extensions;

create function tests.err(p_key text, p_code text) returns text language sql as $$
  select e ->> 'message' from tests.t, jsonb_array_elements(val -> 'errors') e
  where key = p_key and e ->> 'code' = p_code
$$;
grant execute on function tests.err(text, text) to service_role;

-- ---------------------------------------------------------------------------
-- Only the service role (edge function) may publish
-- ---------------------------------------------------------------------------
set local role authenticated;
set local request.jwt.claims = '{"sub":"11111111-1111-4111-8111-111111111111","role":"authenticated"}';
select throws_ok($$select public.content_publish('{}')$$, '42501', null, 'app users cannot publish content');
select throws_ok($$select public.content_media_plan('[]')$$, '42501', null, 'app users cannot plan media');
reset role;
set local role service_role;

-- ---------------------------------------------------------------------------
-- First publish: good rows are saved, bad rows are reported and skipped
-- ---------------------------------------------------------------------------
insert into t values ('r1', public.content_publish($json${
  "sections":   [{"row": 2, "code": "SEC-0001", "name_ar": "عام", "sort": 1, "is_active": true},
                 {"row": 3, "code": "SEC-0002", "name_ar": "", "is_active": true}],
  "categories": [{"row": 2, "code": "CAT-0001", "section_code": "SEC-0001", "name_ar": "جغرافيا", "is_active": true},
                 {"row": 3, "code": "CAT-0002", "section_code": "SEC-9999", "name_ar": "يتيمة", "is_active": true}],
  "questions":  [
    {"row": 2, "code": "Q-00001", "category_code": "CAT-0001", "kind": "paid", "value": 200,
     "question_text": "أطول نهر في العالم؟", "answer_text": "النيل", "is_active": true},
    {"row": 3, "code": "Q-00002", "category_code": "CAT-0001", "kind": "paid", "value": 400,
     "question_text": "سؤال من غير إجابة", "answer_text": "  ", "is_active": true},
    {"row": 4, "code": "Q-00003", "category_code": "CAT-0001", "kind": "paid", "value": 500,
     "question_text": "نقط غلط", "answer_text": "x", "is_active": true},
    {"row": 5, "code": "Q-00004", "category_code": "CAT-0001", "kind": "preview",
     "question_text": "تجريبي 1", "answer_text": "x", "is_active": true},
    {"row": 6, "code": "Q-00005", "category_code": "CAT-0001", "kind": "paid", "value": 600,
     "question_text": "بميديا مش مترفعة", "answer_text": "x", "is_active": true,
     "question_media": {"source": "drive:abc", "version": "v1"}},
    {"row": 7, "code": "Q-00006", "category_code": "CAT-0002", "kind": "paid", "value": 200,
     "question_text": "فئة مش موجودة", "answer_text": "x", "is_active": true}
  ]}$json$));

select is((select (val ->> 'changed')::int from t where key = 'r1'), 4,
  'good rows are saved (1 section, 1 category, 2 questions)');
select is((select jsonb_array_length(val -> 'errors') from t where key = 'r1'), 6,
  'every bad row is reported');
select is(tests.err('r1', 'SEC-0002'), 'ناقص: الاسم عربي', 'missing section name');
select is(tests.err('r1', 'CAT-0002'), 'القسم مش موجود: SEC-9999', 'unknown section');
select is(tests.err('r1', 'Q-00002'), 'ناقص: الإجابة', 'question without an answer is rejected');
select is(tests.err('r1', 'Q-00003'), 'النقط لازم تبقى واحدة من: 200 / 400 / 600', 'invalid points');
select is(tests.err('r1', 'Q-00005'), 'الميديا مترفعتش، جرّب تنشر تاني', 'media that was not uploaded');
select is(tests.err('r1', 'Q-00006'), 'الفئة مش موجودة: CAT-0002', 'unknown category');
select is((select answer_text from public.questions where code = 'Q-00001'), 'النيل', 'question saved with its answer');

-- ---------------------------------------------------------------------------
-- Publishing the same rows again changes nothing
-- ---------------------------------------------------------------------------
insert into t values ('r2', public.content_publish($json${
  "sections":   [{"row": 2, "code": "SEC-0001", "name_ar": "عام", "sort": 1, "is_active": true}],
  "categories": [{"row": 2, "code": "CAT-0001", "section_code": "SEC-0001", "name_ar": "جغرافيا", "is_active": true}],
  "questions":  [{"row": 2, "code": "Q-00001", "category_code": "CAT-0001", "kind": "paid", "value": 200,
                  "question_text": "أطول نهر في العالم؟", "answer_text": "النيل", "is_active": true}]
  }$json$));
select is((select (val ->> 'changed')::int from t where key = 'r2'), 0, 're-publishing unchanged rows counts 0');

-- ---------------------------------------------------------------------------
-- Moving the preview to another question in one publish works
-- ---------------------------------------------------------------------------
insert into t values ('r3', public.content_publish($json${"questions": [
  {"row": 8, "code": "Q-00007", "category_code": "CAT-0001", "kind": "preview",
   "question_text": "تجريبي 2", "answer_text": "x", "is_active": true},
  {"row": 5, "code": "Q-00004", "category_code": "CAT-0001", "kind": "preview",
   "question_text": "تجريبي 1", "answer_text": "x", "is_active": false}
  ]}$json$));
select is((select jsonb_array_length(val -> 'errors') from t where key = 'r3'), 0,
  'the old preview is hidden first, then the new one is added');

insert into t values ('r4', public.content_publish($json${"questions": [
  {"row": 9, "code": "Q-00008", "category_code": "CAT-0001", "kind": "preview",
   "question_text": "تجريبي 3", "answer_text": "x", "is_active": true}]}$json$));
select is(tests.err('r4', 'Q-00008'), 'الفئة دي فيها سؤال تجريبي تاني مفعّل (مسموح بواحد بس)',
  'two active previews in one category are rejected');

-- ---------------------------------------------------------------------------
-- Played questions: text may change, category / kind / value may not
-- ---------------------------------------------------------------------------
reset role;
insert into auth.users (id, email, raw_user_meta_data) values
  ('eeeeeeee-eeee-4eee-8eee-eeeeeeeeeeee', 'played@test.local',
   '{"first_name":"P","last_name":"L","country_code":"+20","phone":"1004440000",
     "birth_date":"1990-01-01","terms_accepted":true}');
insert into public.user_question_history (user_id, question_id)
select 'eeeeeeee-eeee-4eee-8eee-eeeeeeeeeeee', id from public.questions where code = 'Q-00001';
set local role service_role;

insert into t values ('r5', public.content_publish($json${"questions": [
  {"row": 2, "code": "Q-00001", "category_code": "CAT-0001", "kind": "paid", "value": 200,
   "question_text": "ما هو أطول نهر في العالم؟", "answer_text": "نهر النيل", "is_active": true}]}$json$));
select is((select (val ->> 'changed')::int from t where key = 'r5'), 1, 'a played question''s text can be corrected');
select is((select answer_text from public.questions where code = 'Q-00001'), 'نهر النيل', 'the corrected answer is saved');

insert into t values ('r6', public.content_publish($json${"questions": [
  {"row": 2, "code": "Q-00001", "category_code": "CAT-0001", "kind": "paid", "value": 400,
   "question_text": "ما هو أطول نهر في العالم؟", "answer_text": "نهر النيل", "is_active": true}]}$json$));
select is(tests.err('r6', 'Q-00001'),
  'السؤال ده اتلعب قبل كده: مينفعش تغيّر الفئة أو النوع أو النقط. اقفل «مفعّل» واعمل سؤال جديد',
  'a played question''s points cannot change');
select is((select value from public.questions where code = 'Q-00001'), 200, 'the points stay as they were');

-- ---------------------------------------------------------------------------
-- Media: plan once, upload, then publish with the stored path
-- ---------------------------------------------------------------------------
insert into t values ('m1', public.content_media_plan($json$[
  {"source": "drive:img1", "version": "2026-11-30T10:00:00Z", "bucket": "question-media", "ext": "png"},
  {"source": "drive:vid1", "version": "2026-11-30T10:00:00Z", "bucket": "category-images", "ext": "mp4"}
  ]$json$));
select is((select val -> 0 ->> 'needs_upload' from t where key = 'm1'), 'true', 'a new file needs an upload');
select is((select val -> 0 ->> 'media_type' from t where key = 'm1'), 'image', 'the media type comes from the extension');
select ok((select val -> 1 ? 'error' from t where key = 'm1'), 'a video cannot be a category image');

-- Simulate the upload that the Apps Script does with the signed URL.
reset role;
insert into storage.objects (bucket_id, name)
select 'question-media', val -> 0 ->> 'path' from t where key = 'm1';
set local role service_role;

select is((public.content_media_plan($json$[
  {"source": "drive:img1", "version": "2026-11-30T10:00:00Z", "bucket": "question-media", "ext": "png"}]$json$)
  -> 0 ->> 'needs_upload'), 'false', 'an uploaded file is not uploaded again');

insert into t values ('r7', public.content_publish($json${"questions": [
  {"row": 10, "code": "Q-00009", "category_code": "CAT-0001", "kind": "paid", "value": 400,
   "question_text": "بصورة", "answer_text": "x", "is_active": true,
   "question_media": {"source": "drive:img1", "version": "2026-11-30T10:00:00Z"}}]}$json$));
select is((select question_media_type::text || ' ' || (question_media_path = (select val -> 0 ->> 'path' from t where key = 'm1'))::text
           from public.questions where code = 'Q-00009'),
  'image true', 'the question points at the uploaded file');

-- ---------------------------------------------------------------------------
-- Nothing is ever deleted: hiding = is_active false
-- ---------------------------------------------------------------------------
insert into t values ('r8', public.content_publish($json${"categories": [
  {"row": 2, "code": "CAT-0001", "section_code": "SEC-0001", "name_ar": "جغرافيا", "is_active": false}]}$json$));
select is((select is_active from public.categories where code = 'CAT-0001'), false, 'a category can be hidden');
select is((select count(*) from public.questions q join public.categories c on c.id = q.category_id
           where c.code = 'CAT-0001'), 4::bigint, 'its questions are kept');

select * from finish();
rollback;

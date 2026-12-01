-- Media size limits (0012): settings, buckets, content_media_plan and publish.
begin;
create extension if not exists pgtap with schema extensions;
select no_plan();

create schema tests;
grant usage on schema tests to service_role;
create table tests.t (key text primary key, val jsonb);
grant all on tests.t to service_role;
set local search_path = tests, public, extensions;

-- ---------------------------------------------------------------------------
-- The numbers
-- ---------------------------------------------------------------------------
select is(private.media_max_bytes('category-images', 'image'), 512000::bigint, 'category image: 500 KB');
select is(private.media_max_bytes('question-media', 'image'), 2097152::bigint, 'question image: 2 MB');
select is(private.media_max_bytes('question-media', 'audio'), 5242880::bigint, 'audio: 5 MB');
select is(private.media_max_bytes('question-media', 'video'), 15728640::bigint, 'video: 15 MB');

select is((select file_size_limit from storage.buckets where id = 'category-images'), 512000::bigint,
  'category-images bucket rejects files over 500 KB');
select is((select file_size_limit from storage.buckets where id = 'question-media'), 15728640::bigint,
  'question-media bucket rejects files over 15 MB');

select is(private.format_size(33554432), '32 ميجا', 'whole megabytes');
select is(private.format_size(1572864), '1.5 ميجا', 'one decimal');
select is(private.format_size(800000), '782 كيلو', 'under 1 MB in KB');

select is(private.media_size_error('question-media', 'video', 15728640), null, 'exactly at the limit is fine');
select is(private.media_size_error('question-media', 'video', null), null, 'unknown size is not rejected here');
select is(private.media_size_error('question-media', 'video', 33554432),
  'حجم الفيديو 32 ميجا، والحد الأقصى 15 ميجا. صغّره وانشر تاني (الطريقة في دليل الشيت)',
  'Arabic message names the type, the size and the limit');

-- ---------------------------------------------------------------------------
-- content_media_plan
-- ---------------------------------------------------------------------------
set local role service_role;

insert into t select 'plan', public.content_media_plan($json$[
  {"source": "drive:big-video",  "version": "v1", "bucket": "question-media",  "ext": "mp4", "size": 20971520},
  {"source": "drive:ok-video",   "version": "v1", "bucket": "question-media",  "ext": "mp4", "size": 10485760},
  {"source": "drive:big-cat",    "version": "v1", "bucket": "category-images", "ext": "png", "size": 600000},
  {"source": "drive:big-audio",  "version": "v1", "bucket": "question-media",  "ext": "mp3", "size": 6000000},
  {"source": "url:https://x.test/a.png", "version": "", "bucket": "question-media", "ext": "png"}
]$json$);

select is((select val -> 0 ->> 'error' from t where key = 'plan'),
  'حجم الفيديو 20 ميجا، والحد الأقصى 15 ميجا. صغّره وانشر تاني (الطريقة في دليل الشيت)',
  'a 20 MB video is rejected before upload');
select is((select val -> 0 ->> 'path' from t where key = 'plan'), null, 'a rejected file gets no storage path');
select is((select val -> 1 ->> 'error' from t where key = 'plan'), null, 'a 10 MB video is accepted');
select is((select val -> 1 ->> 'max_bytes' from t where key = 'plan'), '15728640', 'the plan tells the sheet the limit');
select is((select val -> 2 ->> 'error' from t where key = 'plan'),
  'حجم صورة الفئة 586 كيلو، والحد الأقصى 500 كيلو. صغّره وانشر تاني (الطريقة في دليل الشيت)',
  'a 600 KB category image is rejected');
select ok((select val -> 3 ->> 'error' from t where key = 'plan') like 'حجم الصوت 5.7 ميجا%', 'a 5.7 MB audio is rejected');
select is((select val -> 4 ->> 'needs_upload' from t where key = 'plan'), 'true',
  'a link with unknown size is planned (the sheet checks it after download)');
select is((select val -> 4 ->> 'max_bytes' from t where key = 'plan'), '2097152', 'question image limit returned');

-- ---------------------------------------------------------------------------
-- content_publish rejects an uploaded object that is too big
-- ---------------------------------------------------------------------------
reset role;
select is((select count(*) from private.media_files where source in ('drive:big-video', 'drive:big-cat')), 0::bigint,
  'rejected files are not recorded');

insert into storage.objects (bucket_id, name, metadata)
select 'question-media', val -> 1 ->> 'path', '{"size": 10485760}'::jsonb from t where key = 'plan';
-- Simulate a 3 MB image that reached Storage without the sheet's check.
insert into storage.objects (bucket_id, name, metadata)
select 'question-media', val -> 4 ->> 'path', '{"size": 3145728}'::jsonb from t where key = 'plan';
set local role service_role;

insert into t select 'publish', public.content_publish($json$
{
  "sections":   [{"code": "SEC-9101", "name_ar": "قسم الحجم", "is_active": true}],
  "categories": [{"code": "CAT-9101", "section_code": "SEC-9101", "name_ar": "فئة الحجم", "is_active": true}],
  "questions": [
    {"code": "Q-91001", "category_code": "CAT-9101", "kind": "paid", "value": 200, "question_text": "فيديو مسموح؟",
     "answer_text": "أيوه", "is_active": true, "question_media": {"source": "drive:ok-video", "version": "v1"}},
    {"code": "Q-91002", "category_code": "CAT-9101", "kind": "paid", "value": 200, "question_text": "صورة كبيرة؟",
     "answer_text": "لأ", "is_active": true, "question_media": {"source": "url:https://x.test/a.png", "version": ""}}
  ]
}$json$);

select is((select question_media_type::text from public.questions where code = 'Q-91001'), 'video',
  'a video within the limit is published');
select is((select count(*) from public.questions where code = 'Q-91002'), 0::bigint,
  'a question whose uploaded image is too big is not saved');
select ok(exists (select 1 from t, jsonb_array_elements(val -> 'errors') e
                  where key = 'publish' and e ->> 'code' = 'Q-91002'
                    and e ->> 'message' like 'حجم الصورة 3 ميجا، والحد الأقصى 2 ميجا%'),
  'the sheet gets the Arabic size message for that row');

select * from finish();
rollback;

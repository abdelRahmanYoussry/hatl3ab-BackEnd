-- Acting categories: categories.mode from the sheet, and in the game payload.
begin;
create extension if not exists pgtap with schema extensions;
select no_plan();

create schema tests;
grant usage on schema tests to authenticated, service_role;
create table tests.t (key text primary key, val jsonb);
grant all on tests.t to authenticated, service_role;
set local search_path = tests, public, extensions;

create function tests.err(p_key text, p_code text) returns text language sql as $$
  select e ->> 'message' from tests.t, jsonb_array_elements(val -> 'errors') e
  where key = p_key and e ->> 'code' = p_code
$$;
grant execute on function tests.err(text, text) to service_role;

select has_column('public', 'categories', 'mode', 'categories have a mode');
select col_default_is('public', 'categories', 'mode', 'standard', 'a category is standard by default');

-- ---------------------------------------------------------------------------
-- Publishing from the sheet
-- ---------------------------------------------------------------------------
set local role service_role;

insert into t values ('p1', public.content_publish($json${
  "sections":   [{"row": 2, "code": "SEC-8001", "name_ar": "تمثيل", "is_active": true}],
  "categories": [
    {"row": 2, "code": "CAT-8001", "section_code": "SEC-8001", "name_ar": "أفلام تمثيل", "mode": "acting", "is_active": true},
    {"row": 3, "code": "CAT-8002", "section_code": "SEC-8001", "name_ar": "عادية", "mode": "", "is_active": true},
    {"row": 4, "code": "CAT-8003", "section_code": "SEC-8001", "name_ar": "من غير نوع", "is_active": true},
    {"row": 5, "code": "CAT-8004", "section_code": "SEC-8001", "name_ar": "نوع غلط", "mode": "dance", "is_active": true}
  ]}$json$));

select is((select mode::text from public.categories where code = 'CAT-8001'), 'acting', 'an acting category is saved as acting');
select is((select mode::text from public.categories where code = 'CAT-8002'), 'standard', 'an empty mode means standard');
select is((select mode::text from public.categories where code = 'CAT-8003'), 'standard', 'a missing mode means standard');
select is(tests.err('p1', 'CAT-8004'), 'قيمة غلط في الصف', 'an unknown mode is reported');

-- Same rows again: nothing changes.
insert into t values ('p2', public.content_publish($json${"categories": [
  {"row": 2, "code": "CAT-8001", "section_code": "SEC-8001", "name_ar": "أفلام تمثيل", "mode": "acting", "is_active": true}
  ]}$json$));
select is((select (val ->> 'changed')::int from t where key = 'p2'), 0, 're-publishing the same mode counts 0');

-- Changing only the mode is saved.
insert into t values ('p3', public.content_publish($json${"categories": [
  {"row": 3, "code": "CAT-8002", "section_code": "SEC-8001", "name_ar": "عادية", "mode": "acting", "is_active": true}
  ]}$json$));
select is((select (val ->> 'changed')::int from t where key = 'p3'), 1, 'changing only the mode counts as a change');
select is((select mode::text from public.categories where code = 'CAT-8002'), 'acting', 'the new mode is saved');

reset role;

-- ---------------------------------------------------------------------------
-- The game payload carries each category's mode
-- ---------------------------------------------------------------------------
insert into public.sections (id, name_ar) values ('5ec00000-0000-4000-8000-000000000008', 'Acting test');
insert into public.categories (id, section_id, name_ar, mode)
select ('ca800000-0000-4000-8000-00000000000' || n)::uuid, '5ec00000-0000-4000-8000-000000000008', 'Cat ' || n,
       (case when n = 1 then 'acting' else 'standard' end)::public.category_mode
from generate_series(1, 6) n;

insert into public.questions (category_id, kind, value, question_text, answer_text)
select c.id, 'free', v.value, 'Word ' || v.value || ' #' || i, 'Word ' || v.value || ' #' || i
from public.categories c
cross join (values (200), (400), (600)) v(value)
cross join generate_series(1, 2) i
where c.section_id = '5ec00000-0000-4000-8000-000000000008';

insert into t values ('cats', (
  select to_jsonb(array_agg(id order by name_ar)) from public.categories
  where section_id = '5ec00000-0000-4000-8000-000000000008'));

insert into auth.users (id, email, raw_user_meta_data) values
  ('88888888-8888-4888-8888-888888888888', 'actor@test.local',
   '{"first_name":"Mona","last_name":"Adel","country_code":"+20","phone":"1008880000",
     "birth_date":"1990-01-01","terms_accepted":true}');

set local role authenticated;
set local request.jwt.claims = '{"sub":"88888888-8888-4888-8888-888888888888","role":"authenticated"}';

insert into t values ('game', public.start_game(
  (select array(select jsonb_array_elements_text(val)::uuid from t where key = 'cats')),
  'Acting night', 'Team 1', 'Team 2',
  array['callFriend', 'ambush', 'twoAnswers'], array['benchPlayer', 'bounceBack', 'callFriend']));

select is(
  (select c ->> 'mode' from t, jsonb_array_elements(val -> 'categories') c
   where key = 'game' and c ->> 'id' = 'ca800000-0000-4000-8000-000000000001'),
  'acting', 'the acting category is marked acting in the game');
select is(
  (select count(*)::int from t, jsonb_array_elements(val -> 'categories') c
   where key = 'game' and c ->> 'mode' = 'standard'),
  5, 'the other categories are standard');

select * from finish();
rollback;

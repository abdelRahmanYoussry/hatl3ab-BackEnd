-- Franco content (0019): English columns became Franco, questions got Franco
-- texts, and the sheet, the preview, the game payload and the room game carry them.
begin;
create extension if not exists pgtap with schema extensions;
select no_plan();

create schema tests;
grant usage on schema tests to authenticated, service_role;
create table tests.t (key text primary key, val jsonb);
grant all on tests.t to authenticated, service_role;
set local search_path = tests, public, extensions;

create function tests.u(n integer) returns uuid language sql as $$
  select ('00000000-0000-4000-8000-0000000003' || lpad(n::text, 2, '0'))::uuid
$$;
create function tests.login(n integer) returns void language plpgsql as $$
begin
  perform set_config('request.jwt.claims',
    jsonb_build_object('sub', tests.u(n), 'role', 'authenticated')::text, true);
end;
$$;
create function tests.cats() returns uuid[] language sql as $$
  select array(select id from public.categories where code like 'CAT-70%' order by code)
$$;
create function tests.v(p_key text) returns jsonb language sql as $$ select val from tests.t where key = p_key $$;
grant execute on all functions in schema tests to authenticated, service_role;

-- ---------------------------------------------------------------------------
-- Columns
-- ---------------------------------------------------------------------------
select hasnt_column('public', 'sections', 'name_en', 'sections have no English name');
select hasnt_column('public', 'categories', 'name_en', 'categories have no English name');
select hasnt_column('public', 'categories', 'description_en', 'categories have no English description');
select has_column('public', 'sections', 'name_franco', 'sections have a Franco name');
select has_column('public', 'categories', 'name_franco', 'categories have a Franco name');
select has_column('public', 'categories', 'description_franco', 'categories have a Franco description');
select has_column('public', 'questions', 'question_text_franco', 'questions have a Franco text');
select has_column('public', 'questions', 'answer_text_franco', 'questions have a Franco answer');
select col_is_null('public', 'questions', 'question_text_franco', 'the Franco question is optional');
select col_is_null('public', 'questions', 'answer_text_franco', 'the Franco answer is optional');

-- ---------------------------------------------------------------------------
-- Publishing from the sheet. 6 categories, 2 paid questions per value plus a
-- preview each. Even question numbers have Franco texts, odd ones do not.
-- ---------------------------------------------------------------------------
insert into t
select 'payload', jsonb_build_object(
  'sections', jsonb_build_array(jsonb_build_object(
    'row', 2, 'code', 'SEC-7001', 'name_ar', 'رياضة', 'name_franco', 'Reyada', 'is_active', true)),
  'categories', (select jsonb_agg(jsonb_build_object(
      'row', n + 1, 'code', 'CAT-700' || n, 'section_code', 'SEC-7001',
      'name_ar', 'فئة ' || n, 'name_franco', 'Fe2a ' || n,
      'description_ar', 'وصف', 'description_franco', case when n = 1 then 'Wasf' end,
      'is_active', true) order by n)
    from generate_series(1, 6) n),
  'questions', (select jsonb_agg(q order by q ->> 'code') from (
      select jsonb_build_object(
        'row', row_number() over (), 'code', 'Q-7' || lpad((c * 100 + v.value / 100 + i * 10)::text, 4, '0'),
        'category_code', 'CAT-700' || c, 'kind', 'paid', 'value', v.value,
        'question_text', 'سؤال ' || c || '-' || v.value || '-' || i,
        'question_text_franco', case when i = 2 then 'So2al ' || c || '-' || v.value end,
        'answer_text', 'إجابة',
        'answer_text_franco', case when i = 2 then 'Egaba' end,
        'is_active', true) q
      from generate_series(1, 6) c
      cross join (values (200), (400), (600)) v(value)
      cross join generate_series(1, 2) i
      union all
      select jsonb_build_object(
        'row', 100 + c, 'code', 'Q-79' || lpad(c::text, 3, '0'), 'category_code', 'CAT-700' || c,
        'kind', 'preview', 'question_text', 'تجريبي', 'question_text_franco', 'Tagreeby',
        'answer_text', 'إجابة تجريبي', 'answer_text_franco', 'Egabet tagreeby', 'is_active', true)
      from generate_series(1, 6) c) x));

set local role service_role;
insert into t values ('p1', public.content_publish(tests.v('payload')));
select is(tests.v('p1') -> 'errors', '[]'::jsonb, 'every row publishes');
select is((tests.v('p1') ->> 'changed')::int, 1 + 6 + 36 + 6, 'section, categories and questions are saved');
reset role;

select is((select name_franco from public.sections where code = 'SEC-7001'), 'Reyada', 'section Franco name');
select is((select name_franco || ' / ' || description_franco from public.categories where code = 'CAT-7001'),
  'Fe2a 1 / Wasf', 'category Franco name and description');
select is((select description_franco from public.categories where code = 'CAT-7002'), null,
  'an empty Franco description stays empty');
select is((select count(*) from public.questions q join public.categories c on c.id = q.category_id
           where c.code like 'CAT-70%' and q.question_text_franco is not null), 24::bigint,
  'Franco question texts are saved (18 paid + 6 previews)');

set local role service_role;
select is((public.content_publish(tests.v('payload')) ->> 'changed')::int, 0, 'the same rows again change nothing');
select is((public.content_publish(jsonb_build_object('questions', jsonb_build_array(
    (select q || '{"question_text_franco": "Gdeed"}' from jsonb_array_elements(tests.v('payload') -> 'questions') q
     where q ->> 'code' = 'Q-70112')))) ->> 'changed')::int, 1, 'adding only a Franco text is a change');
reset role;
select is((select question_text_franco from public.questions where code = 'Q-70112'), 'Gdeed', 'the new Franco text is saved');

-- ---------------------------------------------------------------------------
-- The "try it" question
-- ---------------------------------------------------------------------------
insert into auth.users (id, email, raw_user_meta_data)
select tests.u(n), 'franco' || n || '@test.local',
       jsonb_build_object('first_name', 'F' || n, 'last_name', 'Test', 'country_code', '+20',
                          'phone', '10093000' || lpad(n::text, 2, '0'), 'birth_date', '1990-01-01',
                          'terms_accepted', true)
from generate_series(1, 2) n;
update public.app_settings set value = '0' where key = 'free_games_per_account';
insert into public.balance_ledger (user_id, delta, reason) values (tests.u(1), 1, 'admin'), (tests.u(2), 1, 'admin');

set local role authenticated;
select tests.login(1);
insert into t values ('preview', public.get_preview((tests.cats())[1]));
select is(tests.v('preview') ->> 'question_text_franco', 'Tagreeby', 'the preview has its Franco question');
select is(tests.v('preview') ->> 'answer_text_franco', 'Egabet tagreeby', 'the preview has its Franco answer');

-- ---------------------------------------------------------------------------
-- An ordinary game
-- ---------------------------------------------------------------------------
insert into t values ('game', public.start_game(tests.cats(), 'Franco night', 'A', 'B',
  array['callFriend','ambush','twoAnswers'], array['benchPlayer','bounceBack','callFriend']));
select is(tests.v('game') #>> '{categories,0,name_franco}', 'Fe2a 1', 'game categories carry the Franco name');
select ok(not (tests.v('game') #> '{categories,0}') ? 'name_en', 'and no English name');
select is((select count(*) from jsonb_array_elements(tests.v('game') -> 'cells') c
           where c ? 'question_text_franco' and c ? 'answer_text_franco'), 36::bigint,
  'every cell carries the Franco fields');
select is((select count(*) from jsonb_array_elements(tests.v('game') -> 'cells') c
           where c ->> 'question_text_franco' like 'So2al %' and c ->> 'answer_text_franco' = 'Egaba'), 18::bigint,
  'the questions with Franco texts have them; the others are null');

-- ---------------------------------------------------------------------------
-- A room game (u2 owns it, so its questions do not clash with u1's game)
-- ---------------------------------------------------------------------------
select tests.login(2);
insert into t values ('room', public.create_room(tests.cats(), 'Franco room'));
select tests.login(1);
select public.join_room(tests.v('room') ->> 'code');
select public.pick_team((tests.v('room') ->> 'id')::uuid, 'team2');
select tests.login(2);
select public.update_room((tests.v('room') ->> 'id')::uuid, 'A', 'B',
  array['callFriend','ambush','twoAnswers'], array['benchPlayer','bounceBack','callFriend']);
select public.start_room((tests.v('room') ->> 'id')::uuid);

-- Open a cell whose question has a Franco text.
reset role;
insert into t
select 'slot', to_jsonb(gq.slot)
from public.rooms r
join public.game_questions gq on gq.game_id = r.game_id
join public.questions q on q.id = gq.question_id
where r.id = (tests.v('room') ->> 'id')::uuid and q.question_text_franco like 'So2al %'
order by gq.slot limit 1;
set local role authenticated;

select tests.login(2);
insert into t values ('opened', public.pick_cell((tests.v('room') ->> 'id')::uuid, (tests.v('slot'))::int));
select ok(tests.v('opened') #>> '{active,question,question_text_franco}' like 'So2al %',
  'the open room question carries its Franco text');
select is(tests.v('opened') #>> '{categories,0,name_franco}', 'Fe2a 1', 'room categories carry the Franco name');

insert into t values ('revealed', public.reveal_answer((tests.v('room') ->> 'id')::uuid));
select is(tests.v('revealed') #>> '{active,reveal,answer_text_franco}', 'Egaba',
  'after the reveal the Franco answer shows');

select * from finish();
rollback;

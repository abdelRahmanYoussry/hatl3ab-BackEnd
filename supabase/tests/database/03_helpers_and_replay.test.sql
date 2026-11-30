-- Helper picks & usage, armed ambush, starting team, "play again" always paid,
-- "continue" and preview never charge. Self-contained test content.
begin;
create extension if not exists pgtap with schema extensions;
select no_plan();

create schema tests;
grant usage on schema tests to authenticated;
create table tests.t (key text primary key, val jsonb);
grant all on tests.t to authenticated;
set local search_path = tests, public, extensions;

insert into public.sections (id, name_ar) values ('5ec00000-0000-4000-8000-000000000001', 'Test section');
insert into public.categories (id, section_id, name_ar)
select ('ca710000-0000-4000-8000-00000000000' || n)::uuid, '5ec00000-0000-4000-8000-000000000001', 'Cat ' || n
from generate_series(1, 6) n;
insert into public.questions (category_id, kind, value, question_text, answer_text)
select c.id, k.kind::public.question_kind, v.value, 'Q', 'A'
from public.categories c
cross join (values (200), (400), (600)) v(value)
cross join (values ('paid', 6), ('free', 2)) k(kind, cnt)
cross join lateral generate_series(1, k.cnt)
where c.section_id = '5ec00000-0000-4000-8000-000000000001';
insert into public.questions (category_id, kind, value, question_text, answer_text)
select c.id, 'preview', null, 'Preview', 'A'
from public.categories c where c.section_id = '5ec00000-0000-4000-8000-000000000001';

create function tests.cats() returns uuid[] language sql as $$
  select array(select id from public.categories
               where section_id = '5ec00000-0000-4000-8000-000000000001' order by name_ar)
$$;
create function tests.gid(p_key text) returns uuid language sql as $$
  select (val #>> '{game,id}')::uuid from tests.t where key = p_key
$$;
grant execute on function tests.cats(), tests.gid(text) to authenticated;

insert into auth.users (id, email, raw_user_meta_data) values
  ('dddddddd-dddd-4ddd-8ddd-dddddddddddd', 'helpers@test.local',
   '{"first_name":"Hala","last_name":"Fathy","country_code":"+20","phone":"1003330000",
     "birth_date":"1990-01-01","terms_accepted":true}');
-- Use the free game up front and give 5 paid games.
insert into private.free_game_claims (email_hash, phone_hash, user_id)
values (private.identity_hash('helpers@test.local'), private.identity_hash('+201003330000'),
        'dddddddd-dddd-4ddd-8ddd-dddddddddddd');
insert into public.balance_ledger (user_id, delta, reason)
values ('dddddddd-dddd-4ddd-8ddd-dddddddddddd', 5, 'admin');

set local role authenticated;
set local request.jwt.claims = '{"sub":"dddddddd-dddd-4ddd-8ddd-dddddddddddd","role":"authenticated"}';

-- ---------------------------------------------------------------------------
-- Helper picks at start
-- ---------------------------------------------------------------------------
select throws_ok(
  $$select public.start_game(tests.cats(), 'G', 'A', 'B',
      array['callFriend', 'ambush'], array['benchPlayer', 'bounceBack', 'callFriend'])$$,
  'P0001', 'invalid_helpers', 'a team must pick exactly 3 helpers');
select throws_ok(
  $$select public.start_game(tests.cats(), 'G', 'A', 'B',
      array['callFriend', 'callFriend', 'ambush'], array['benchPlayer', 'bounceBack', 'callFriend'])$$,
  'P0001', 'invalid_helpers', 'a team cannot pick the same helper twice');
select throws_ok(
  $$select public.start_game(tests.cats(), 'G', 'A', 'B',
      array['callFriend', 'ambush', 'superPower'], array['benchPlayer', 'bounceBack', 'callFriend'])$$,
  'P0001', 'invalid_helpers', 'unknown helpers are rejected');
select throws_ok(
  $$select public.start_game(tests.cats(), 'G', 'A', 'B', null, array['benchPlayer', 'bounceBack', 'callFriend'])$$,
  'P0001', 'invalid_helpers', 'helper picks are required');
select is((public.get_balance() ->> 'paid_games')::int, 5, 'rejected starts do not charge');

insert into t values ('g1', public.start_game(tests.cats(), 'G1', 'A', 'B',
  array['callFriend', 'ambush', 'twoAnswers'], array['benchPlayer', 'bounceBack', 'ambush']));

select is((select val #> '{game,team1_helpers}' from t where key = 'g1'),
  '["callFriend", "ambush", "twoAnswers"]'::jsonb, 'team 1 picks are stored and returned');
select is((select val #> '{game,team2_used_helpers}' from t where key = 'g1'),
  '[]'::jsonb, 'no helper is used at the start');
select is((select val #>> '{game,turn}' from t where key = 'g1'), 'team1',
  'team 1 starts by default (app_settings.starting_team)');

-- ---------------------------------------------------------------------------
-- Helper usage while saving
-- ---------------------------------------------------------------------------
select throws_ok(
  $$select public.save_game_progress(tests.gid('g1'), 0, 0, 'team2',
      array['benchPlayer'], '{}', null)$$,
  'P0001', 'invalid_helper_usage', 'a team cannot use a helper it did not pick');
select throws_ok(
  $$select public.save_game_progress(tests.gid('g1'), 0, 0, 'team2',
      array['ambush', 'ambush'], '{}', null)$$,
  'P0001', 'invalid_helper_usage', 'a helper cannot be used twice');
select throws_ok(
  $$select public.save_game_progress(tests.gid('g1'), 0, 0, 'team2',
      array['callFriend'], '{}', 'team1')$$,
  'P0001', 'invalid_helper_usage', 'an ambush cannot be armed without using the ambush helper');

select lives_ok(
  $$select public.save_game_progress(tests.gid('g1'), 0, 0, 'team1',
      array['ambush'], '{}', 'team1')$$,
  'team 1 arms its ambush');
select is((select pending_ambush::text from public.games where id = tests.gid('g1')), 'team1',
  'the armed ambush is stored');

select lives_ok(
  $$select public.save_game_progress(tests.gid('g1'), 400, -400, 'team2',
      array['ambush'], array['bounceBack'], null,
      null, '[{"slot":0,"answered_by":"team1"}]')$$,
  'the ambush resolves and team 2 uses bounce back');
select is(
  (select team1_used_helpers::text || ' ' || team2_used_helpers::text || ' ' || coalesce(pending_ambush::text, '-')
   from public.games where id = tests.gid('g1')),
  '{ambush} {bounceBack} -', 'used helpers and cleared ambush are stored');

select throws_ok(
  $$select public.save_game_progress(tests.gid('g1'), 400, -400, 'team1',
      '{}', array['bounceBack'], null)$$,
  'P0001', 'invalid_helper_usage', 'a used helper stays used');

-- ---------------------------------------------------------------------------
-- Continue (get_game) and preview never charge
-- ---------------------------------------------------------------------------
select is((public.get_balance() ->> 'paid_games')::int, 4, 'one paid game was charged so far');
select is((public.get_game(tests.gid('g1')) #>> '{game,id}')::uuid, tests.gid('g1'),
  'continue returns the same game');
select ok(public.get_preview((tests.cats())[1]) ? 'answer_text', 'preview works');
select is((public.get_balance() ->> 'paid_games')::int, 4, 'continue and preview do not charge');
select is(
  (select count(*) from public.user_question_history h
   join public.questions q on q.id = h.question_id where q.kind = 'preview'),
  0::bigint, 'preview is not recorded as played');

-- ---------------------------------------------------------------------------
-- Play again is always paid, even with a free game left
-- ---------------------------------------------------------------------------
select lives_ok(
  $$select public.save_game_progress(tests.gid('g1'), 400, -400, 'team1',
      array['ambush'], array['bounceBack'], null, null, '[]', true)$$,
  'game 1 is finished');

reset role;
update public.app_settings set value = '2' where key = 'free_games_per_account';
update public.app_settings set value = '"team2"' where key = 'starting_team';
set local role authenticated;
set local request.jwt.claims = '{"sub":"dddddddd-dddd-4ddd-8ddd-dddddddddddd","role":"authenticated"}';

select is((public.get_balance() ->> 'free_games')::int, 1, 'setup: a free game is available');

insert into t values ('replay', public.start_game(tests.cats(), 'G1 again', 'A', 'B',
  array['callFriend', 'ambush', 'twoAnswers'], array['benchPlayer', 'bounceBack', 'ambush'],
  '{}', tests.gid('g1')));

select is((select (val #>> '{game,is_free}')::boolean from t where key = 'replay'), false,
  'play again is a paid game even when a free game is left');
select is((public.get_balance() ->> 'paid_games')::int, 3, 'play again costs 1 game');
select is((public.get_balance() ->> 'free_games')::int, 1, 'play again does not use the free game');
select is((select val #>> '{game,turn}' from t where key = 'replay'), 'team2',
  'the first turn follows app_settings.starting_team');
select is((select val #>> '{game,replay_of}' from t where key = 'replay'), tests.gid('g1')::text,
  'the new game links to the original');

select * from finish();
rollback;

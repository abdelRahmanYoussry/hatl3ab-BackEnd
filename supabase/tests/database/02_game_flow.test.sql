-- Free game, balance, purchases, no-repeat picking, saving, and account deletion.
-- Self-contained: builds its own 6 categories, each with 4 paid questions per
-- tier (= 2 plays), 2 free questions per tier and 1 preview. Needs only the
-- packages from the seed.
begin;
create extension if not exists pgtap with schema extensions;
select no_plan();

-- Shared scratch space for values passed between roles (rolled back at the end).
create schema tests;
grant usage on schema tests to anon, authenticated, service_role;
create table tests.t (key text primary key, val jsonb);
grant all on tests.t to anon, authenticated, service_role;
set local search_path = tests, public, extensions;

-- Test content: one section, 6 categories with a known number of questions.
insert into public.sections (id, name_ar) values ('5ec00000-0000-4000-8000-000000000000', 'Test section');
insert into public.categories (id, section_id, name_ar)
select ('ca700000-0000-4000-8000-00000000000' || n)::uuid, '5ec00000-0000-4000-8000-000000000000', 'Test cat ' || n
from generate_series(1, 6) n;

insert into public.questions (category_id, kind, value, question_text, answer_text)
select c.id, k.kind::public.question_kind, v.value, 'Q ' || k.kind || ' ' || v.value || ' #' || i, 'A' || i
from public.categories c
cross join (values (200), (400), (600)) v(value)
cross join (values ('paid', 4), ('free', 2)) k(kind, cnt)
cross join lateral generate_series(1, k.cnt) i
where c.section_id = '5ec00000-0000-4000-8000-000000000000';

insert into public.questions (category_id, kind, value, question_text, answer_text)
select c.id, 'preview', null, 'Preview Q', 'Preview A'
from public.categories c
where c.section_id = '5ec00000-0000-4000-8000-000000000000';

insert into t values ('cats', (
  select to_jsonb(array_agg(id order by name_ar)) from public.categories
  where section_id = '5ec00000-0000-4000-8000-000000000000'));

create function tests.cats() returns uuid[] language sql as $$
  select array(select jsonb_array_elements_text(val)::uuid from tests.t where key = 'cats')
$$;
grant execute on function tests.cats() to anon, authenticated, service_role;

-- Helper picks used by every game in this file.
create function tests.h1() returns text[] language sql as $$ select array['callFriend', 'ambush', 'twoAnswers'] $$;
create function tests.h2() returns text[] language sql as $$ select array['benchPlayer', 'bounceBack', 'callFriend'] $$;
grant execute on function tests.h1(), tests.h2() to anon, authenticated, service_role;

insert into auth.users (id, email, raw_user_meta_data) values
  ('aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa', 'player@test.local',
   '{"first_name":"Omar","last_name":"Samy","country_code":"+20","phone":"1001110000",
     "birth_date":"1990-01-01","terms_accepted":true}'),
  ('bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb', 'other@test.local',
   '{"first_name":"Nour","last_name":"Ali","country_code":"+20","phone":"1002220000",
     "birth_date":"1990-01-01","terms_accepted":true}');

-- ===========================================================================
-- Player A
-- ===========================================================================
set local role authenticated;
set local request.jwt.claims = '{"sub":"aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa","role":"authenticated"}';

select is(public.get_balance(), '{"paid_games": 0, "free_games": 1}'::jsonb,
  'a new account has one free game and no paid games');

select ok(
  (select bool_and(r.remaining = 2) from public.remaining_plays() r
   where r.category_id = any (tests.cats())),
  'every test category starts with 2 plays left');

select ok(public.get_preview((tests.cats())[1]) ? 'answer_text', 'preview returns question and answer');

-- ---- free game -----------------------------------------------------------
insert into t values ('free', public.start_game(tests.cats(), 'Game night', 'Team 1', 'Team 2', tests.h1(), tests.h2()));

select is((select (val #>> '{game,is_free}')::boolean from t where key = 'free'), true,
  'the first game is free');
select is((select jsonb_array_length(val -> 'cells') from t where key = 'free'), 36,
  'a game has 36 cells');
select ok((select bool_and(c ? 'answer_text' and c ->> 'answer_text' is not null)
           from t, jsonb_array_elements(val -> 'cells') c where key = 'free'),
  'answers are sent with the game');
select is(public.get_balance(), '{"paid_games": 0, "free_games": 0}'::jsonb,
  'the free game is used up');
select ok((select bool_and(r.remaining = 2) from public.remaining_plays() r
           where r.category_id = any (tests.cats())),
  'the free game does not consume paid questions');

select throws_ok(
  $$select public.start_game(tests.cats(), 'Game night', 'Team 1', 'Team 2', tests.h1(), tests.h2())$$,
  'P0001', 'insufficient_balance',
  'no free game and no balance -> insufficient_balance');

select throws_ok(
  $$select public.start_game((tests.cats())[1:5], 'Game night', 'Team 1', 'Team 2', tests.h1(), tests.h2())$$,
  'P0001', 'invalid_categories',
  'fewer than 6 categories is rejected');

select throws_ok(
  $$select public.start_game(tests.cats(), '   ', 'Team 1', 'Team 2', tests.h1(), tests.h2())$$,
  'P0001', 'invalid_game_name',
  'the game name is required');

select throws_ok(
  $$select public.start_game(tests.cats(), 'Game night', '', 'Team 2', tests.h1(), tests.h2())$$,
  'P0001', 'invalid_team_name',
  'team names are required');

-- ---- purchase (edge function = service role) ------------------------------
reset role;
set local role service_role;

select is(
  (public.credit_purchase('aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa', 'ios', 'hatl3ab_games_3', 'tx-1') ->> 'balance')::int,
  3, 'a verified 3-games purchase adds 3 games');
select is(
  (public.credit_purchase('aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa', 'ios', 'hatl3ab_games_3', 'tx-1') ->> 'credited')::boolean,
  false, 'the same store transaction is never credited twice');
select throws_ok(
  $$select public.credit_purchase('aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa', 'ios', 'nope', 'tx-2')$$,
  'P0001', 'unknown_product', 'unknown products are rejected');

-- ---- paid games, no repeats ------------------------------------------------
reset role;
set local role authenticated;
set local request.jwt.claims = '{"sub":"aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa","role":"authenticated"}';

insert into t values ('paid1', public.start_game(tests.cats(), 'Friday night', 'Team 1', 'Team 2', tests.h1(), tests.h2()));

select is((select (val #>> '{game,is_free}')::boolean from t where key = 'paid1'), false,
  'the second game is paid');
select is((select val #>> '{game,name}' from t where key = 'paid1'), 'Friday night',
  'the game keeps its name');
select is((public.get_balance() ->> 'paid_games')::int, 2, 'starting a paid game costs 1');
select is((select count(*) from public.user_question_history), 0::bigint,
  'starting a game records nothing as played (a question counts when opened)');
select ok((select bool_and(r.remaining = 1) from public.remaining_plays() r
           where r.category_id = any (tests.cats())),
  'questions held by an unfinished game are not counted as available');

insert into t values ('paid2', public.start_game(tests.cats(), 'Game night', 'Team 1', 'Team 2', tests.h1(), tests.h2()));

select is(
  (select count(*) from
     (select c ->> 'question_id' from t, jsonb_array_elements(val -> 'cells') c where key = 'paid1'
      intersect
      select c ->> 'question_id' from t, jsonb_array_elements(val -> 'cells') c where key = 'paid2') x),
  0::bigint, 'the next game does not take the unopened questions of an unfinished game');
select ok((select bool_and(r.remaining = 0) from public.remaining_plays() r
           where r.category_id = any (tests.cats())),
  'categories now show 0 plays left');

-- Open every question of game 2.
select lives_ok(
  $$select public.save_game_progress(
      (select (val #>> '{game,id}')::uuid from t where key = 'paid2'),
      0, 0, 'team1', '{}', '{}', null, null,
      (select jsonb_agg(jsonb_build_object('slot', s, 'answered_by', 'nobody')) from generate_series(0, 35) s))$$,
  'game 2 opens all its questions');
select is((select count(*) from public.user_question_history
           where game_id = (select (val #>> '{game,id}')::uuid from t where key = 'paid2')),
  36::bigint, 'opened questions are recorded as played');

-- ---- exhausted categories ----------------------------------------------------
select lives_ok(
  $$insert into t values ('paid3', public.start_game(tests.cats(), 'Game night', 'Team 1', 'Team 2', tests.h1(), tests.h2()))$$,
  'recycle_oldest policy: an exhausted category still starts');
select is(
  (select count(*) from
     (select c ->> 'question_id' from t, jsonb_array_elements(val -> 'cells') c where key = 'paid2'
      intersect
      select c ->> 'question_id' from t, jsonb_array_elements(val -> 'cells') c where key = 'paid3') x),
  36::bigint, 'recycling reuses played questions before the ones another game holds');

reset role;
update public.app_settings set value = '"lock"' where key = 'exhausted_category_policy';
insert into public.balance_ledger (user_id, delta, reason)
values ('aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa', 1, 'admin');
set local role authenticated;
set local request.jwt.claims = '{"sub":"aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa","role":"authenticated"}';

select throws_ok(
  $$select public.start_game(tests.cats(), 'Game night', 'Team 1', 'Team 2', tests.h1(), tests.h2())$$,
  'P0001', 'category_exhausted',
  'lock policy: an exhausted category cannot start');
select is((public.get_balance() ->> 'paid_games')::int, 1,
  'a failed start does not charge the balance');

-- ---- the hold expires ---------------------------------------------------------
-- Game 1 untouched for 8 days: its unopened questions are available again.
reset role;
alter table public.games disable trigger games_set_updated_at;
update public.games set updated_at = now() - interval '8 days'
where id = (select (val #>> '{game,id}')::uuid from t where key = 'paid1');
alter table public.games enable trigger games_set_updated_at;
set local role authenticated;
set local request.jwt.claims = '{"sub":"aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa","role":"authenticated"}';

select ok((select bool_and(r.remaining = 1) from public.remaining_plays() r
           where r.category_id = any (tests.cats())),
  'after question_hold_days without a save, held questions are available again');

-- ---- saving progress -------------------------------------------------------------
insert into t values ('gid', (select val #> '{game,id}' from t where key = 'paid1'));

select lives_ok(
  $$select public.save_game_progress(
      (select (val #>> '{}')::uuid from t where key = 'gid'),
      600, -200, 'team2', '{}', '{}', null, '{"phase":"board"}',
      '[{"slot":0,"answered_by":"team1"},{"slot":1,"answered_by":"nobody"}]')$$,
  'progress is saved');
select is(
  (select team1_score || '/' || team2_score || '/' || turn from public.games
   where id = (select (val #>> '{}')::uuid from t where key = 'gid')),
  '600/-200/team2', 'scores (negative allowed) and turn are stored');
select is(
  (select count(*) from public.game_questions
   where game_id = (select (val #>> '{}')::uuid from t where key = 'gid') and answered_by is not null),
  2::bigint, 'answered slots are stored');
select is((select count(*) from public.user_question_history
           where game_id = (select (val #>> '{}')::uuid from t where key = 'gid')),
  2::bigint, 'only the opened questions of game 1 are recorded as played');
select ok((select bool_and(r.remaining = 0) from public.remaining_plays() r
           where r.category_id = any (tests.cats())),
  'saving refreshes the hold on game 1');

select lives_ok(
  $$select public.save_game_progress(
      (select (val #>> '{}')::uuid from t where key = 'gid'),
      600, -200, 'team2', '{}', '{}', null, null, '[{"slot":0,"answered_by":null}]')$$,
  'a slot can be cleared');
select is((select count(*) from public.user_question_history
           where game_id = (select (val #>> '{}')::uuid from t where key = 'gid')),
  2::bigint, 'clearing a slot does not un-play its question');

select throws_ok(
  $$select public.save_game_progress(
      (select (val #>> '{}')::uuid from t where key = 'gid'), 0, 0, 'team1', '{}', '{}', null, null,
      '[{"slot":0,"answered_by":"everyone"}]')$$,
  'P0001', 'invalid_answers', 'unknown answered_by values are rejected');

select lives_ok(
  $$select public.save_game_progress(
      (select (val #>> '{}')::uuid from t where key = 'gid'), 600, -200, 'team2', '{}', '{}', null, null, '[]', true)$$,
  'the game can be finished');
select is((select count(*)::int from public.remaining_plays() r
           where r.category_id = any (tests.cats()) and r.remaining = 1),
  5, 'finishing a game frees its unopened questions (the opened tier stays played)');
select throws_ok(
  $$select public.save_game_progress(
      (select (val #>> '{}')::uuid from t where key = 'gid'), 0, 0, 'team1', '{}', '{}', null)$$,
  'P0001', 'game_finished', 'a finished game cannot be changed');

-- ===========================================================================
-- Player B cannot touch A's games
-- ===========================================================================
set local request.jwt.claims = '{"sub":"bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb","role":"authenticated"}';

select is((select count(*) from public.games), 0::bigint, 'users do not see other users'' games');
select throws_ok(
  $$select public.get_game((select (val #>> '{}')::uuid from t where key = 'gid'))$$,
  'P0001', 'game_not_found', 'users cannot load other users'' games');

-- ===========================================================================
-- Account deletion (what the delete-account edge function triggers)
-- ===========================================================================
reset role;
delete from auth.users where id = 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa';

select is((select count(*) from public.games where user_id = 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa'),
  0::bigint, 'deleting the account deletes its games');
select is((select count(*) from public.purchases where store_transaction_id = 'tx-1' and user_id is null),
  1::bigint, 'purchases are kept without the user');
select is((select count(*) from private.free_game_claims
           where email_hash = private.identity_hash('player@test.local') and user_id is null),
  1::bigint, 'the free-game claim survives the deletion');

-- Same email signs up again -> no second free game.
insert into auth.users (id, email, raw_user_meta_data) values
  ('cccccccc-cccc-4ccc-8ccc-cccccccccccc', 'player@test.local',
   '{"first_name":"Omar","last_name":"Samy","country_code":"+20","phone":"1009990000",
     "birth_date":"1990-01-01","terms_accepted":true}');
set local role authenticated;
set local request.jwt.claims = '{"sub":"cccccccc-cccc-4ccc-8ccc-cccccccccccc","role":"authenticated"}';

select is(public.get_balance(), '{"paid_games": 0, "free_games": 0}'::jsonb,
  'a re-created account gets no second free game');

select * from finish();
rollback;
